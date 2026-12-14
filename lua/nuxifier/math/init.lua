---Lifecycle coordinator, debouncer, and public API for live inline math formula previews.

local config = require("nuxifier.config")
local renderer = require("nuxifier.math.renderer")
local root = require("nuxifier.root")
local sanitize = require("nuxifier.math.sanitize")
local scanner = require("nuxifier.math.scanner")
local shadow = require("nuxifier.shadow")
local terminal = require("nuxifier.math.terminal")
local ui = require("nuxifier.math.ui")

local M = {}

---@type table<string, boolean>
local TEX_FILETYPES = {
  tex = true,
  plaintex = true,
  latex = true,
}

---@type boolean | nil
local runtime_override = nil

local math_augroup = nil
local debounce_timer = nil
local req_seq = 0

---@type table | nil
local installed_cmp_ref = nil

---@type table<string, function>
local installed_cmp_preds = {}

---@type { bufnr: integer | nil, tick: integer | nil, lines: string[] | nil, doc_structure: table | nil }
local buf_cache = {
  bufnr = nil,
  tick = nil,
  lines = nil,
  doc_structure = nil,
}

---@type { bufnr: integer | nil, tick: integer | nil, row: integer | nil, col: integer | nil, mode: string | nil, span: NuxifierMathSpan | nil }
local span_cache = {
  bufnr = nil,
  tick = nil,
  row = nil,
  col = nil,
  mode = nil,
  span = nil,
}

---@type { bufnr: integer | nil, buf_name: string | nil, engine_cfg: string | nil, header_sig: string | nil, project: NuxifierProject | nil }
local project_cache = {
  bufnr = nil,
  buf_name = nil,
  engine_cfg = nil,
  header_sig = nil,
  project = nil,
}

local function reset_caches()
  buf_cache.bufnr = nil
  buf_cache.tick = nil
  buf_cache.lines = nil
  buf_cache.doc_structure = nil
  span_cache.bufnr = nil
  span_cache.tick = nil
  span_cache.row = nil
  span_cache.col = nil
  span_cache.mode = nil
  span_cache.span = nil
  project_cache.bufnr = nil
  project_cache.buf_name = nil
  project_cache.engine_cfg = nil
  project_cache.header_sig = nil
  project_cache.project = nil
end

---Fetch cached buffer lines and document structure for `bufnr`, refreshing only on changedtick change.
---@param bufnr integer
---@return string[] lines
---@return table doc_structure
---@return integer tick
local function get_buf_snapshot(bufnr)
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  if buf_cache.bufnr == bufnr and buf_cache.tick == tick and buf_cache.lines and buf_cache.doc_structure then
    return buf_cache.lines, buf_cache.doc_structure, tick
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local doc_structure = scanner.analyze_document_structure(lines)
  buf_cache.bufnr = bufnr
  buf_cache.tick = tick
  buf_cache.lines = lines
  buf_cache.doc_structure = doc_structure
  return lines, doc_structure, tick
end

---Scan the math span enclosing the cursor in `bufnr`, deduplicating repeated calls on the same tick and cursor.
---@param bufnr integer
---@param mode_override "i" | "n" | nil
---@return NuxifierMathSpan | nil span
---@return integer | nil cursor_row
---@return integer | nil cursor_col
---@return string[] | nil lines
local function scan_cursor_cached(bufnr, mode_override)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil, nil, nil, nil
  end
  local win = vim.api.nvim_get_current_win()
  if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= bufnr then
    return nil, nil, nil, nil
  end
  local pos = vim.api.nvim_win_get_cursor(win)
  local row, col = pos[1], pos[2]
  local scan_mode = mode_override
  if not scan_mode then
    local m = vim.api.nvim_get_mode().mode or "n"
    scan_mode = (vim.startswith(m, "i") or vim.startswith(m, "R")) and "i" or "n"
  end

  local lines, doc_structure, tick = get_buf_snapshot(bufnr)
  if
    span_cache.bufnr == bufnr
    and span_cache.tick == tick
    and span_cache.row == row
    and span_cache.col == col
    and span_cache.mode == scan_mode
  then
    return span_cache.span, row, col, lines
  end

  local span = scanner.find_math_at_cursor(lines, row, col, {
    mode = scan_mode,
    doc_structure = doc_structure,
  })
  span_cache.bufnr = bufnr
  span_cache.tick = tick
  span_cache.row = row
  span_cache.col = col
  span_cache.mode = scan_mode
  span_cache.span = span
  return span, row, col, lines
end

---Safely stop and close a libuv timer.
---@param timer any
local function close_timer(timer)
  if not timer then
    return
  end
  local ok, closing = pcall(function()
    return timer:is_closing()
  end)
  if ok and not closing then
    pcall(timer.stop, timer)
    pcall(timer.close, timer)
  end
end

---Check whether `bufnr` is a regular TeX buffer eligible for math preview.
---@param bufnr integer
---@return boolean
local function is_eligible_tex_buffer(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return false
  end
  if vim.bo[bufnr].buftype ~= "" then
    return false
  end
  local ft = vim.bo[bufnr].filetype
  if TEX_FILETYPES[ft] then
    return true
  end
  local name = vim.api.nvim_buf_get_name(bufnr):lower()
  return vim.endswith(name, ".tex") or vim.endswith(name, ".ltx")
end

---Resolve whether math preview is currently enabled (runtime toggle override or config).
---@param cfg NuxifierConfig | nil
---@return boolean
function M.is_enabled(cfg)
  if runtime_override ~= nil then
    return runtime_override
  end
  local resolved_cfg = cfg or config.get()
  return resolved_cfg.math_preview and resolved_cfg.math_preview.enabled == true
end

---Check whether the current UI session and terminal support displaying graphics previews.
---@param cfg NuxifierConfig | nil
---@return boolean
function M.can_display(cfg)
  local resolved_cfg = cfg or config.get()
  if #vim.api.nvim_list_uis() == 0 and not terminal.has_test_sink() then
    return false
  end
  local proto = terminal.detect_protocol(resolved_cfg.math_preview.protocol)
  return proto ~= "none"
end

---Resolve a `NuxifierProject` for `bufnr`, falling back to a standalone scratch project for bare TeX snippets.
---@param bufnr integer
---@param cfg NuxifierConfig
---@param buf_lines string[] | nil
---@return NuxifierProject
local function resolve_or_fallback_project(bufnr, cfg, buf_lines)
  local buf_name = vim.api.nvim_buf_get_name(bufnr)
  local engine_cfg = (cfg.compiler and cfg.compiler.engine) or "auto"
  local header_parts = {}
  if type(buf_lines) == "table" then
    local limit = math.min(#buf_lines, 20)
    for i = 1, limit do
      header_parts[i] = buf_lines[i] or ""
    end
  end
  local header_sig = table.concat(header_parts, "\n")

  if
    project_cache.bufnr == bufnr
    and project_cache.buf_name == buf_name
    and project_cache.engine_cfg == engine_cfg
    and project_cache.header_sig == header_sig
    and project_cache.project ~= nil
  then
    return project_cache.project
  end

  local detected = root.detect(bufnr, cfg)
  local project
  if detected then
    project = detected
  else
    local abs_name = (buf_name ~= "") and vim.fs.normalize(vim.fn.fnamemodify(buf_name, ":p")) or ""
    local root_dir = (abs_name ~= "") and vim.fs.dirname(abs_name) or vim.fn.getcwd()
    local main_tex = (abs_name ~= "") and abs_name or vim.fs.joinpath(root_dir, "__nuxifier_scratch.tex")
    local engine = (engine_cfg ~= "auto") and engine_cfg or "pdflatex"
    local hash = vim.fn.sha256("math_scratch|" .. main_tex .. "|" .. tostring(bufnr)):sub(1, 16)
    project = {
      root_dir = root_dir,
      main_tex = main_tex,
      jobname = "math_scratch",
      engine = engine,
      project_hash = hash,
    }
  end

  project_cache.bufnr = bufnr
  project_cache.buf_name = buf_name
  project_cache.engine_cfg = engine_cfg
  project_cache.header_sig = header_sig
  project_cache.project = project
  return project
end

---Cancel pending debounce timer and hide the floating preview immediately.
function M.clear_preview()
  req_seq = req_seq + 1
  close_timer(debounce_timer)
  debounce_timer = nil
  local st = ui.get_state()
  if st.visible or st.win ~= nil then
    ui.hide()
  end
end

---Return whether the cursor in `bufnr` currently sits inside any closed or unclosed math span.
---@param bufnr integer | nil
---@param mode_override "i" | "n" | nil
---@return boolean
function M.is_cursor_in_math(bufnr, mode_override)
  local target_buf = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  return scan_cursor_cached(target_buf, mode_override) ~= nil
end

---Lazily install a filetype `enabled` predicate into `nvim-cmp` (without force-loading `cmp`)
---so completion suggestions are disabled inside LaTeX math spans while keeping text completions intact.
---@return boolean installed
function M.ensure_cmp_math_guard()
  local cfg = config.get()
  if not (cfg.math_preview and cfg.math_preview.disable_cmp_in_math) then
    return false
  end

  local cmp = package.loaded["cmp"]
  if type(cmp) ~= "table" or type(cmp.setup) ~= "table" or type(cmp.setup.filetype) ~= "function" then
    return false
  end

  if installed_cmp_ref ~= cmp then
    installed_cmp_ref = cmp
    installed_cmp_preds = {}
  end

  local cmp_cfg = package.loaded["cmp.config"]
  local filetypes = { "tex", "plaintex", "latex" }
  local any_installed = false

  for _, ft in ipairs(filetypes) do
    local existing_ft = (type(cmp_cfg) == "table" and type(cmp_cfg.filetypes) == "table") and cmp_cfg.filetypes[ft] or nil
    local cur_enabled = (type(existing_ft) == "table") and existing_ft.enabled or nil

    if installed_cmp_preds[ft] and (not existing_ft or cur_enabled == installed_cmp_preds[ft]) then
      any_installed = true
    else
      local merged = {}
      if type(existing_ft) == "table" then
        for k, v in pairs(existing_ft) do
          if k ~= "revision" then
            merged[k] = v
          end
        end
      end

      local prev_enabled = (cur_enabled ~= installed_cmp_preds[ft]) and cur_enabled or nil
      local pred = function()
        local cur_cfg = config.get()
        if cur_cfg.math_preview and cur_cfg.math_preview.disable_cmp_in_math then
          local cur_buf = vim.api.nvim_get_current_buf()
          if is_eligible_tex_buffer(cur_buf) and M.is_cursor_in_math(cur_buf, "i") then
            return false
          end
        end

        if type(prev_enabled) == "function" then
          return prev_enabled()
        elseif type(prev_enabled) == "boolean" then
          return prev_enabled
        end

        local live_cmp_cfg = package.loaded["cmp.config"]
        local global_en = (
          type(live_cmp_cfg) == "table"
          and type(live_cmp_cfg.global) == "table"
          and live_cmp_cfg.global.enabled
        ) or nil
        if type(global_en) == "function" then
          return global_en()
        elseif type(global_en) == "boolean" then
          return global_en
        end
        return true
      end

      merged.enabled = pred
      local ok_set = pcall(cmp.setup.filetype, ft, merged)
      if ok_set then
        installed_cmp_preds[ft] = pred
        any_installed = true
      end
    end
  end

  return any_installed
end

---Close an open `nvim-cmp` popup immediately if the cursor is inside a LaTeX math span.
---@param bufnr integer
---@param mode_override "i" | "n" | nil
local function close_cmp_if_in_math(bufnr, mode_override)
  local cfg = config.get()
  if not (cfg.math_preview and cfg.math_preview.disable_cmp_in_math) then
    return
  end
  M.ensure_cmp_math_guard()
  if not M.is_cursor_in_math(bufnr, mode_override or "i") then
    return
  end
  local cmp = package.loaded["cmp"]
  if type(cmp) == "table" and type(cmp.visible) == "function" and type(cmp.close) == "function" then
    local ok_vis, is_vis = pcall(cmp.visible)
    if ok_vis and is_vis then
      pcall(cmp.close)
    end
  end
end

---Return whether the cursor in `bufnr` currently sits inside an unclosed math delimiter.
---@param bufnr integer
---@return boolean
function M.has_unclosed_math_at_cursor(bufnr)
  local span = scan_cursor_cached(bufnr, nil)
  return (span ~= nil) and (span.closed == false)
end

---Execute a formula scan, sanitize, render, and float display pass for `bufnr`.
---@param bufnr integer
---@param mode_override "i" | "n" | nil
---@param on_done (fun(shown: boolean)) | nil
local function execute_update(bufnr, mode_override, on_done)
  local cfg = config.get()
  local mp = cfg.math_preview
  if not M.is_enabled(cfg) or not M.can_display(cfg) then
    M.clear_preview()
    if on_done then
      on_done(false)
    end
    return
  end

  local win = vim.api.nvim_get_current_win()
  if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= bufnr then
    M.clear_preview()
    if on_done then
      on_done(false)
    end
    return
  end

  local raw_mode = mode_override or (vim.api.nvim_get_mode().mode or "n")
  local is_insert = (raw_mode == "i") or vim.startswith(raw_mode, "i") or vim.startswith(raw_mode, "R")
  if is_insert and not mp.show_in_insert then
    M.clear_preview()
    if on_done then
      on_done(false)
    end
    return
  end
  if (not is_insert) and not mp.show_in_normal then
    M.clear_preview()
    if on_done then
      on_done(false)
    end
    return
  end

  local scan_mode = is_insert and "i" or "n"
  local span, cursor_row, _, lines = scan_cursor_cached(bufnr, scan_mode)

  if not span or not cursor_row or vim.trim(span.raw_tex or "") == "" then
    M.clear_preview()
    if on_done then
      on_done(false)
    end
    return
  end

  local project = resolve_or_fallback_project(bufnr, cfg, lines)
  local pre = renderer.extract_math_preamble(project, "dvi_ipc")
  local prep = sanitize.prepare(span, {
    placeholder = mp.placeholder,
    macro_arities = pre.macro_arities,
  })

  if prep.is_empty then
    M.clear_preview()
    if on_done then
      on_done(false)
    end
    return
  end

  req_seq = req_seq + 1
  local my_seq = req_seq
  local fg_hex, bg_hex = ui.resolve_colors()
  local proto = terminal.detect_protocol(mp.protocol)
  local render_bg = (proto == "sixel") and bg_hex or nil

  local ws = shadow.ensure(project, cfg)
  local scratch_dir = ws and vim.fs.joinpath(ws.base_dir, "math") or nil

  renderer.render(project, {
    prepared = prep,
    backend = mp.backend,
    dpi = mp.dpi,
    fg_hex = fg_hex,
    bg_hex = render_bg,
    ws = ws,
    pre_dvi = pre,
  }, function(res)
    if my_seq ~= req_seq then
      if on_done then
        on_done(false)
      end
      return
    end

    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= bufnr then
      ui.hide()
      if on_done then
        on_done(false)
      end
      return
    end

    if not mode_override then
      local cur_m = vim.api.nvim_get_mode().mode or "n"
      local now_insert = vim.startswith(cur_m, "i") or vim.startswith(cur_m, "R")
      if (now_insert and not mp.show_in_insert) or ((not now_insert) and not mp.show_in_normal) then
        ui.hide()
        if on_done then
          on_done(false)
        end
        return
      end
    end

    if not res.ok or not res.png_bytes or not res.width_px or not res.height_px then
      if not mp.keep_last_on_error then
        ui.hide()
      end
      if on_done then
        on_done(false)
      end
      return
    end

    local content_hash = vim.fn.sha256(
      table.concat({
        pre.hash,
        fg_hex,
        bg_hex,
        tostring(mp.dpi),
        prep.tex_expr,
        tostring(res.used_fallback_expr == true),
      }, "|")
    )

    local draft_ipc = package.loaded["nuxifier.draft_ipc"]
    if type(draft_ipc) == "table" and type(draft_ipc.hide) == "function" then
      draft_ipc.hide()
    end

    local shown = ui.show({
      parent_win = win,
      span = span,
      cursor_row = cursor_row,
      png_bytes = res.png_bytes,
      width_px = res.width_px,
      height_px = res.height_px,
      content_hash = content_hash,
      protocol = mp.protocol,
      max_width_cols = mp.max_width_cols,
      max_height_rows = mp.max_height_rows,
      position = mp.position,
      border = mp.border,
      x11_padding = mp.x11_padding,
      scratch_dir = scratch_dir,
    })
    if on_done then
      on_done(shown)
    end
  end)
end

---Schedule (or run immediately) a formula preview update for `bufnr`.
---@param bufnr integer | nil
---@param immediate boolean | nil
---@param mode_override "i" | "n" | nil
---@param on_done (fun(shown: boolean)) | nil
function M.trigger(bufnr, immediate, mode_override, on_done)
  local target_buf = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  local cfg = config.get()
  if not M.is_enabled(cfg) or not M.can_display(cfg) or not is_eligible_tex_buffer(target_buf) then
    M.clear_preview()
    if on_done then
      on_done(false)
    end
    return
  end

  local win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == target_buf then
    local raw_mode = mode_override or (vim.api.nvim_get_mode().mode or "n")
    local is_insert = (raw_mode == "i") or vim.startswith(raw_mode, "i") or vim.startswith(raw_mode, "R")
    local scan_mode = is_insert and "i" or "n"
    local span = scan_cursor_cached(target_buf, scan_mode)
    if not span or vim.trim(span.raw_tex or "") == "" then
      M.clear_preview()
      if on_done then
        on_done(false)
      end
      return
    end
  end

  close_timer(debounce_timer)
  debounce_timer = nil

  local delay = immediate and 0 or (cfg.math_preview.debounce_ms or 50)
  if delay <= 0 then
    execute_update(target_buf, mode_override, on_done)
    return
  end

  local t = vim.uv.new_timer()
  debounce_timer = t
  t:start(delay, 0, function()
    close_timer(t)
    if debounce_timer == t then
      debounce_timer = nil
    end
    vim.schedule(function()
      execute_update(target_buf, mode_override, on_done)
    end)
  end)
end

---Install the single idempotent global augroup for automatic math previews (zero per-buffer autocmds).
function M.ensure_global_autocmds()
  if math_augroup then
    return
  end
  math_augroup = vim.api.nvim_create_augroup("nuxifier_math_preview", { clear = true })

  vim.api.nvim_create_autocmd("InsertEnter", {
    group = math_augroup,
    desc = "Nuxifier math: preview formula under cursor and guard cmp on InsertEnter",
    callback = function(ev)
      if is_eligible_tex_buffer(ev.buf) then
        close_cmp_if_in_math(ev.buf, "i")
        vim.schedule(function()
          if vim.api.nvim_buf_is_valid(ev.buf) and is_eligible_tex_buffer(ev.buf) then
            close_cmp_if_in_math(ev.buf, "i")
          end
        end)
        M.trigger(ev.buf, true, "i")
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "TextChangedI", "CursorMovedI" }, {
    group = math_augroup,
    desc = "Nuxifier math: update or hide live formula preview and guard cmp in Insert mode",
    callback = function(ev)
      if is_eligible_tex_buffer(ev.buf) then
        close_cmp_if_in_math(ev.buf, "i")
        M.trigger(ev.buf, false, "i")
      end
    end,
  })

  vim.api.nvim_create_autocmd("InsertLeave", {
    group = math_augroup,
    desc = "Nuxifier math: hide insert-only formula preview on InsertLeave",
    callback = function(ev)
      if not is_eligible_tex_buffer(ev.buf) then
        if ui.get_state().visible then
          M.clear_preview()
        end
        return
      end
      local cfg = config.get()
      if cfg.math_preview and cfg.math_preview.show_in_normal then
        M.trigger(ev.buf, true, "n")
      else
        M.clear_preview()
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "CursorMoved", "TextChanged" }, {
    group = math_augroup,
    desc = "Nuxifier math: optional Normal-mode formula preview",
    callback = function(ev)
      local cfg = config.get()
      if cfg.math_preview and cfg.math_preview.show_in_normal and is_eligible_tex_buffer(ev.buf) then
        M.trigger(ev.buf, false, "n")
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "BufLeave", "WinLeave", "BufUnload", "TabLeave", "CmdlineEnter" }, {
    group = math_augroup,
    desc = "Nuxifier math: hide preview float on window, buffer, tab, or cmdline leave",
    callback = function(ev)
      if ev.event == "BufUnload" and (buf_cache.bufnr == ev.buf or project_cache.bufnr == ev.buf) then
        reset_caches()
      end
      if ui.get_state().visible then
        M.clear_preview()
      end
    end,
  })

  vim.api.nvim_create_autocmd("VimResized", {
    group = math_augroup,
    desc = "Nuxifier math: refresh TIOCGWINSZ terminal metrics on resize",
    callback = function()
      terminal.invalidate_metrics()
    end,
  })

  vim.api.nvim_create_autocmd("ColorScheme", {
    group = math_augroup,
    desc = "Nuxifier math: clear cached formula PNGs on colorscheme change",
    callback = function()
      renderer.clear_cache()
      if ui.get_state().visible then
        M.trigger(0, true)
      end
    end,
  })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = math_augroup,
    desc = "Nuxifier math: shut down persistent workers and X11 overlay on exit",
    callback = function()
      M.shutdown()
    end,
  })
end

---Ensure global math preview listeners are active when enabled.
---@param _ integer | nil
function M.maybe_auto_attach(_)
  if M.is_enabled() then
    M.ensure_global_autocmds()
  end
end

---Explicitly start/enable live math preview.
---@param bufnr integer | nil
---@return boolean enabled
function M.start(bufnr)
  runtime_override = true
  M.ensure_global_autocmds()
  local cur_m = vim.api.nvim_get_mode().mode or "n"
  if vim.startswith(cur_m, "i") or vim.startswith(cur_m, "R") then
    M.trigger(bufnr or 0, true, "i")
  elseif config.get().math_preview.show_in_normal then
    M.trigger(bufnr or 0, true, "n")
  end
  return true
end

---Explicitly stop/disable live math preview, hiding any open float and stopping workers.
---@return boolean enabled
function M.stop()
  runtime_override = false
  M.clear_preview()
  renderer.shutdown()
  return false
end

---Toggle live math preview on or off.
---@param bufnr integer | nil
---@return boolean enabled
function M.toggle(bufnr)
  if M.is_enabled() then
    return M.stop()
  end
  return M.start(bufnr)
end

---Reconcile active state after `require("nuxifier").setup(opts)` runs.
---@param cfg NuxifierConfig
function M.on_setup(cfg)
  runtime_override = nil
  reset_caches()
  M.ensure_global_autocmds()
  M.ensure_cmp_math_guard()
  if not (cfg.math_preview and cfg.math_preview.enabled) then
    M.clear_preview()
    renderer.shutdown()
  end
end

---Return current UI state snapshot for inspection and tests.
---@return table
function M.get_state()
  local ui_st = ui.get_state()
  ui_st.enabled = M.is_enabled()
  ui_st.global_hooks_active = math_augroup ~= nil
  return ui_st
end

---Shut down all math preview timers, floating windows, X11 overlays, and TeX workers.
function M.shutdown()
  req_seq = req_seq + 1
  close_timer(debounce_timer)
  debounce_timer = nil
  ui.shutdown()
  renderer.shutdown()
  if math_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, math_augroup)
    math_augroup = nil
  end
  runtime_override = nil
  reset_caches()
  installed_cmp_ref = nil
  installed_cmp_preds = {}
end

return M
