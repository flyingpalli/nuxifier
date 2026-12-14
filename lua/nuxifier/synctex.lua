---SyncTeX forward and inverse search with shadow-to-real path translation.

local config = require("nuxifier.config")

---@class NuxifierSyncLocation
---@field file string
---@field line integer 1-indexed line number.
---@field col integer 1-indexed column number.

---@class NuxifierSyncMeta
---@field mode "full" | "partial"
---@field live_pdf string | nil
---@field line_offset integer
---@field source_override string | nil Real source file path when mode == "partial".
---@field synthetic_file string | nil Shadow partial file path when mode == "partial".
---@field slice_start_line integer | nil Optional 1-indexed slice start in real source file.
---@field slice_end_line integer | nil Optional 1-indexed slice end in real source file.

---@class NuxifierSyncContext
---@field ws NuxifierWorkspace
---@field build_meta NuxifierSyncMeta | nil

local M = {}

---@type table<string, NuxifierSyncContext>
local registered_contexts = {}

---Normalize a path to a clean absolute path.
---@param path string
---@return string
local function normalize_abs(path)
  local abs = path
  if not vim.startswith(abs, "/") then
    abs = vim.fn.fnamemodify(abs, ":p")
  end
  return vim.fs.normalize(abs)
end

---Strip surrounding whitespace and optional double quotes from a path reported by TeX or SyncTeX.
---@param raw any
---@return string
local function clean_raw_path(raw)
  if type(raw) ~= "string" then
    return ""
  end
  local cleaned = vim.trim(raw)
  if #cleaned >= 2 and cleaned:sub(1, 1) == '"' and cleaned:sub(-1) == '"' then
    cleaned = cleaned:sub(2, -2)
  end
  return cleaned
end

---Normalize a path if non-empty, otherwise return nil.
---@param path any
---@return string | nil
local function non_empty_abs(path)
  local cleaned = clean_raw_path(path)
  if cleaned == "" then
    return nil
  end
  return normalize_abs(cleaned)
end

---Return the relative path of `child` inside `parent`, or nil if `child` is not strictly under `parent`.
---@param parent string
---@param child string
---@return string | nil
local function relative_under(parent, child)
  local norm_parent = normalize_abs(parent)
  local norm_child = normalize_abs(child)
  local prefix = norm_parent == "/" and "/" or (norm_parent .. "/")
  if not vim.startswith(norm_child, prefix) then
    return nil
  end
  local rel = norm_child:sub(#prefix + 1)
  if rel == "" then
    return nil
  end
  return rel
end

---POSIX shell single-quoting (compatible with both /bin/sh and GLib g_shell_parse_argv).
---@param str string
---@return string
local function shell_quote(str)
  return "'" .. str:gsub("'", "'\\''") .. "'"
end

---Strip an unescaped TeX comment (`%...`) from a line.
---@param line string
---@return string
local function strip_tex_comment(line)
  local i = 1
  local len = #line
  while i <= len do
    local pct = line:find("%", i, true)
    if not pct then
      return line
    end
    local bs = 0
    local j = pct - 1
    while j >= 1 and line:byte(j) == 92 do
      bs = bs + 1
      j = j - 1
    end
    if bs % 2 == 0 then
      return line:sub(1, pct - 1)
    end
    i = pct + 1
  end
  return line
end

---Inspect a synthetic partial TeX file on disk to determine its document body line range.
---@param synth_path string
---@return integer | nil doc_start_line
---@return integer | nil doc_end_line
---@return integer | nil total_lines
local function inspect_synthetic_bounds(synth_path)
  local stat = vim.uv.fs_stat(synth_path)
  if not stat or stat.type ~= "file" then
    return nil, nil, nil
  end

  local fd = vim.uv.fs_open(synth_path, "r", 438)
  if not fd then
    return nil, nil, nil
  end
  local content = ""
  if stat.size > 0 then
    content = vim.uv.fs_read(fd, stat.size, 0) or ""
  end
  vim.uv.fs_close(fd)

  local stripped = content:gsub("\n$", "")
  local lines = stripped == "" and {} or vim.split(stripped, "\n", { plain = true })
  local doc_start = nil
  local doc_end = nil

  for lnum, raw in ipairs(lines) do
    local code = strip_tex_comment(raw:gsub("\r$", ""))
    if not doc_start and code:find("\\begin%s*{%s*document%s*}") then
      doc_start = lnum
    end
    if doc_start and code:find("\\end%s*{%s*document%s*}") then
      doc_end = lnum
    end
  end

  return doc_start, doc_end, #lines
end

---Build normalized forward (`real -> shadow`) and reverse (`shadow -> real`) shadow lookup maps.
---@param ws NuxifierWorkspace | nil
---@return table<string, string> fwd
---@return table<string, string> rev
local function build_shadow_maps(ws)
  local fwd = {}
  local rev = {}
  if type(ws) ~= "table" or type(ws.shadowed_files) ~= "table" then
    return fwd, rev
  end
  for real_p, shadow_p in pairs(ws.shadowed_files) do
    if type(real_p) == "string" and real_p ~= "" and type(shadow_p) == "string" and shadow_p ~= "" then
      local norm_real = normalize_abs(real_p)
      local norm_shadow = normalize_abs(shadow_p)
      fwd[norm_real] = norm_shadow
      rev[norm_shadow] = norm_real
    end
  end
  return fwd, rev
end

---Derive a workspace descriptor from a compiler state snapshot.
---@param snap table
---@return NuxifierWorkspace | nil
local function workspace_from_snapshot(snap)
  if type(snap) ~= "table" or type(snap.project) ~= "table" then
    return nil
  end
  local proj = snap.project
  if type(proj.project_hash) ~= "string" or proj.project_hash == "" or type(proj.root_dir) ~= "string" then
    return nil
  end

  local base_dir = nil
  local meta = snap.last_sync_meta
  if type(meta) == "table" then
    local live_pdf = non_empty_abs(meta.live_pdf)
    if live_pdf then
      local live_dir = vim.fs.dirname(live_pdf)
      if vim.fs.basename(live_dir) == "live" then
        base_dir = vim.fs.dirname(live_dir)
      end
    end
    if not base_dir then
      local synth = non_empty_abs(meta.synthetic_file)
      if synth then
        local src_dir = vim.fs.dirname(synth)
        if vim.fs.basename(src_dir) == "src" then
          base_dir = vim.fs.dirname(src_dir)
        end
      end
    end
  end

  if not base_dir then
    local shadow = require("nuxifier.shadow")
    local base_root = shadow.resolve_base_dir(config.get())
    base_dir = normalize_abs(vim.fs.joinpath(base_root, proj.project_hash))
  end

  return {
    project_hash = proj.project_hash,
    root_dir = normalize_abs(proj.root_dir),
    base_dir = base_dir,
    src_dir = normalize_abs(vim.fs.joinpath(base_dir, "src")),
    build_dir = normalize_abs(vim.fs.joinpath(base_dir, "build")),
    fmt_dir = normalize_abs(vim.fs.joinpath(base_dir, "fmt")),
    live_dir = normalize_abs(vim.fs.joinpath(base_dir, "live")),
    using_shm = vim.startswith(base_dir, "/dev/shm/"),
    shadowed_files = {},
  }
end

---Register a workspace and SyncTeX metadata pair for inverse-search resolution.
---@param ws NuxifierWorkspace
---@param build_meta NuxifierSyncMeta | nil
function M.register_context(ws, build_meta)
  if type(ws) ~= "table" or type(ws.project_hash) ~= "string" or ws.project_hash == "" then
    return
  end
  registered_contexts[ws.project_hash] = {
    ws = vim.deepcopy(ws),
    build_meta = build_meta and vim.deepcopy(build_meta) or nil,
  }
end

---Clear registered SyncTeX contexts (intended for resets and tests).
function M.reset()
  registered_contexts = {}
end

---Find the best matching (ws, build_meta) context for an incoming inverse-search file path.
---@param raw_file string
---@return NuxifierWorkspace | nil ws
---@return NuxifierSyncMeta | nil build_meta
local function resolve_context_for_file(raw_file)
  local cleaned = clean_raw_path(raw_file)
  if cleaned == "" then
    return nil, nil
  end

  local is_abs = vim.startswith(cleaned, "/")
  local norm_file = is_abs and normalize_abs(cleaned) or nil
  local rel_clean = cleaned:gsub("^%./", "")

  ---@type NuxifierSyncContext[]
  local candidates = {}
  local seen_hashes = {}

  -- Registered contexts take precedence because they may carry exact shadowed_files maps.
  for hash, ctx in pairs(registered_contexts) do
    seen_hashes[hash] = true
    table.insert(candidates, ctx)
  end

  -- Also consult live compiler states so inverse search works automatically after any build.
  local ok_comp, compiler = pcall(require, "nuxifier.compiler")
  if ok_comp and type(compiler.list_states) == "function" then
    for hash, snap in pairs(compiler.list_states()) do
      if not seen_hashes[hash] then
        local ws = workspace_from_snapshot(snap)
        if ws then
          table.insert(candidates, {
            ws = ws,
            build_meta = snap.last_sync_meta,
          })
        end
      elseif registered_contexts[hash] and not registered_contexts[hash].build_meta and snap.last_sync_meta then
        registered_contexts[hash].build_meta = vim.deepcopy(snap.last_sync_meta)
      end
    end
  end

  local best_ctx = nil
  local best_score = 0

  for _, ctx in ipairs(candidates) do
    local ws = ctx.ws
    local meta = ctx.build_meta
    local score = 0

    local norm_synth = meta and non_empty_abs(meta.synthetic_file) or nil
    if norm_synth then
      if norm_file and norm_file == norm_synth then
        score = 4000
      elseif not is_abs and ws.src_dir and normalize_abs(vim.fs.joinpath(ws.src_dir, rel_clean)) == norm_synth then
        score = 3900
      elseif not is_abs and vim.fs.basename(norm_synth) == rel_clean then
        score = 3800
      end
    end

    if score == 0 and norm_file then
      local _, rev = build_shadow_maps(ws)
      if rev[norm_file] then
        score = 3000 + #norm_file
      elseif ws.src_dir and relative_under(ws.src_dir, norm_file) then
        score = 2000 + #normalize_abs(ws.src_dir)
      elseif ws.root_dir and (norm_file == normalize_abs(ws.root_dir) or relative_under(ws.root_dir, norm_file)) then
        score = 1000 + #normalize_abs(ws.root_dir)
      end
    elseif score == 0 and not is_abs then
      if ws.src_dir then
        local _, rev = build_shadow_maps(ws)
        local in_src = normalize_abs(vim.fs.joinpath(ws.src_dir, rel_clean))
        if rev[in_src] then
          score = 2500
        end
      end
    end

    if score > best_score then
      best_score = score
      best_ctx = ctx
    end
  end

  if best_ctx then
    return best_ctx.ws, best_ctx.build_meta
  end
  return nil, nil
end

---Map a real source location to the corresponding path and line recorded in .synctex.gz.
---@param ws NuxifierWorkspace | nil
---@param loc NuxifierSyncLocation
---@param build_meta NuxifierSyncMeta | nil
---@return NuxifierSyncLocation | nil mapped
---@return string | nil err
function M.to_shadow_location(ws, loc, build_meta)
  if type(loc) ~= "table" then
    return nil, "nuxifier.synctex.to_shadow_location: location must be a table"
  end

  local real_file = non_empty_abs(loc.file)
  if not real_file then
    return nil, "nuxifier.synctex.to_shadow_location: location.file must be a non-empty string"
  end

  local real_line = math.floor(tonumber(loc.line) or 1)
  if real_line < 1 then
    return nil, "nuxifier.synctex.to_shadow_location: location.line must be >= 1"
  end
  local real_col = math.max(1, math.floor(tonumber(loc.col) or 1))

  local has_synthetic_override = build_meta
    and (
      build_meta.mode == "partial"
      or (
        type(build_meta.synthetic_file) == "string"
        and build_meta.synthetic_file ~= ""
        and type(build_meta.source_override) == "string"
        and build_meta.source_override ~= ""
      )
    )
  if has_synthetic_override then
    local norm_override = non_empty_abs(build_meta.source_override)
    local norm_synth = non_empty_abs(build_meta.synthetic_file)
    if not norm_synth and ws and type(ws.src_dir) == "string" and ws.src_dir ~= "" then
      norm_synth = normalize_abs(vim.fs.joinpath(ws.src_dir, "partial_main.tex"))
    end

    if norm_override and norm_synth and real_file == norm_override then
      local offset = type(build_meta.line_offset) == "number" and build_meta.line_offset or 0
      local mapped_line = real_line + offset

      if mapped_line < 1 then
        return nil,
          string.format(
            "line %d is outside partial build scope (mapped line %d < 1 with line_offset %d)",
            real_line,
            mapped_line,
            offset
          )
      end

      if type(build_meta.slice_start_line) == "number" and real_line < build_meta.slice_start_line then
        return nil,
          string.format(
            "line %d is before partial build slice start (%d)",
            real_line,
            build_meta.slice_start_line
          )
      end

      if type(build_meta.slice_end_line) == "number" and real_line > build_meta.slice_end_line then
        return nil,
          string.format("line %d is after partial build slice end (%d)", real_line, build_meta.slice_end_line)
      end

      local body_start, body_end, total_lines = inspect_synthetic_bounds(norm_synth)
      if total_lines then
        if mapped_line > total_lines then
          return nil,
            string.format(
              "line %d is outside partial build scope (mapped line %d exceeds %d lines in %s)",
              real_line,
              mapped_line,
              total_lines,
              vim.fs.basename(norm_synth)
            )
        end
        if body_start and body_end and (mapped_line <= body_start or mapped_line >= body_end) then
          return nil,
            string.format(
              "line %d is outside partial build slice body (lines %d..%d in %s)",
              real_line,
              body_start + 1,
              body_end - 1,
              vim.fs.basename(norm_synth)
            )
        end
      end

      return {
        file = norm_synth,
        line = mapped_line,
        col = real_col,
      }, nil
    end
  end

  local fwd = build_shadow_maps(ws)
  local mapped_file = fwd[real_file] or real_file

  return {
    file = mapped_file,
    line = real_line,
    col = real_col,
  }, nil
end

---Map a shadow path and line reported by a viewer back to the real project file and line.
---@param ws NuxifierWorkspace | nil
---@param loc NuxifierSyncLocation
---@param build_meta NuxifierSyncMeta | nil
---@return NuxifierSyncLocation
function M.to_real_location(ws, loc, build_meta)
  local raw_file = type(loc) == "table" and clean_raw_path(loc.file) or ""
  local in_line = math.floor(tonumber(type(loc) == "table" and loc.line or 1) or 1)
  local in_col = math.max(1, math.floor(tonumber(type(loc) == "table" and loc.col or 1) or 1))

  local _, rev = build_shadow_maps(ws)
  local norm_synth = build_meta and non_empty_abs(build_meta.synthetic_file) or nil
  local norm_override = build_meta and non_empty_abs(build_meta.source_override) or nil
  local offset = (build_meta and type(build_meta.line_offset) == "number") and build_meta.line_offset or 0

  if raw_file == "" then
    return {
      file = norm_override or "",
      line = math.max(1, in_line),
      col = in_col,
    }
  end

  local candidate = nil
  if vim.startswith(raw_file, "/") then
    candidate = normalize_abs(raw_file)
  else
    local rel = raw_file:gsub("^%./", "")
    if norm_synth then
      if ws and ws.src_dir and normalize_abs(vim.fs.joinpath(ws.src_dir, rel)) == norm_synth then
        candidate = norm_synth
      elseif vim.fs.basename(norm_synth) == rel then
        candidate = norm_synth
      end
    end

    if not candidate and ws and ws.src_dir then
      local in_src = normalize_abs(vim.fs.joinpath(ws.src_dir, rel))
      if rev[in_src] then
        candidate = in_src
      end
    end

    if not candidate and ws and ws.root_dir then
      candidate = normalize_abs(vim.fs.joinpath(ws.root_dir, rel))
    elseif not candidate then
      candidate = normalize_abs(rel)
    end
  end

  -- Partial build synthetic file maps back to source_override with line_offset subtracted.
  if build_meta and norm_synth and candidate == norm_synth then
    local target = norm_override or candidate
    if ws and ws.src_dir and ws.root_dir then
      local rel_src = relative_under(ws.src_dir, target)
      if rel_src then
        target = normalize_abs(vim.fs.joinpath(ws.root_dir, rel_src))
      end
    end
    return {
      file = target,
      line = math.max(1, in_line - offset),
      col = in_col,
    }
  end

  -- Shadowed file maps back to the real project path.
  if rev[candidate] then
    candidate = rev[candidate]
  elseif ws and ws.src_dir and ws.root_dir then
    local rel_src = relative_under(ws.src_dir, candidate)
    if rel_src then
      candidate = normalize_abs(vim.fs.joinpath(ws.root_dir, rel_src))
    end
  end

  -- Partial mode fallback when synthetic_file was omitted in build_meta.
  local out_line = math.max(1, in_line)
  if build_meta and not norm_synth and build_meta.mode == "partial" and norm_override and candidate == norm_override then
    out_line = math.max(1, in_line - offset)
  end

  return {
    file = candidate,
    line = out_line,
    col = in_col,
  }
end

---Jump the active PDF viewer to the cursor location via SyncTeX forward search.
---@param project NuxifierProject
---@param ws NuxifierWorkspace
---@param bufnr integer
---@param line integer 1-indexed line number.
---@param col integer 1-indexed column number.
---@param build_meta NuxifierSyncMeta | nil
---@return boolean ok
---@return string | nil err
function M.forward_search(project, ws, bufnr, line, col, build_meta)
  local cfg = config.get()
  if not cfg.synctex.enabled then
    return false, "SyncTeX is disabled in configuration"
  end

  local target_buf = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  if not vim.api.nvim_buf_is_valid(target_buf) then
    return false, "invalid buffer for forward search"
  end

  local raw_name = vim.api.nvim_buf_get_name(target_buf)
  if raw_name == "" then
    return false, "current buffer has no associated file path"
  end

  local live_pdf = build_meta and non_empty_abs(build_meta.live_pdf) or nil
  if not live_pdf and ws and ws.live_dir and project and project.jobname then
    live_pdf = normalize_abs(vim.fs.joinpath(ws.live_dir, project.jobname .. ".pdf"))
  end
  if not live_pdf or vim.uv.fs_stat(live_pdf) == nil then
    return false, "no live PDF available yet (build the document first)"
  end

  local mapped, map_err = M.to_shadow_location(ws, {
    file = normalize_abs(raw_name),
    line = line,
    col = col,
  }, build_meta)
  if not mapped then
    return false, map_err
  end

  if ws and ws.project_hash then
    M.register_context(ws, build_meta)
  end

  local viewer = require("nuxifier.viewer")
  local adapter, viewer_err = viewer.get(cfg.viewer.name)
  if not adapter then
    return false, viewer_err or ("viewer not available: " .. tostring(cfg.viewer.name))
  end

  return adapter.forward_sync(live_pdf, mapped.file, mapped.line, mapped.col)
end

---Handle an inverse-search callback from a PDF viewer and jump Neovim to the real buffer.
---@param file string Path reported by the PDF viewer.
---@param line integer 1-indexed line number.
---@param col integer | nil Optional 1-indexed column number.
---@return boolean ok
---@return string | nil err
function M.inverse_search(file, line, col)
  local cleaned = clean_raw_path(file)
  if cleaned == "" then
    return false, "nuxifier.synctex.inverse_search: invalid file path"
  end

  local ws, build_meta = resolve_context_for_file(cleaned)
  local real_loc = M.to_real_location(ws, {
    file = cleaned,
    line = tonumber(line) or 1,
    col = tonumber(col) or 1,
  }, build_meta)

  local target_path = non_empty_abs(real_loc.file)
  if not target_path then
    return false, "nuxifier.synctex.inverse_search: failed to resolve target path"
  end

  local target_win = nil
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    local name = vim.api.nvim_buf_get_name(buf)
    if name ~= "" and normalize_abs(name) == target_path then
      target_win = win
      break
    end
  end

  if not target_win then
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local buf = vim.api.nvim_win_get_buf(win)
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" and normalize_abs(name) == target_path then
        target_win = win
        break
      end
    end
  end

  if target_win then
    vim.api.nvim_set_current_win(target_win)
  else
    local function is_normal_edit_win(win)
      if not vim.api.nvim_win_is_valid(win) then
        return false
      end
      local ok_cfg, wcfg = pcall(vim.api.nvim_win_get_config, win)
      if ok_cfg and type(wcfg) == "table" and type(wcfg.relative) == "string" and wcfg.relative ~= "" then
        return false
      end
      local b = vim.api.nvim_win_get_buf(win)
      return vim.api.nvim_buf_is_valid(b) and vim.bo[b].buftype == ""
    end

    local cur_w = vim.api.nvim_get_current_win()
    if not is_normal_edit_win(cur_w) then
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if is_normal_edit_win(win) then
          vim.api.nvim_set_current_win(win)
          break
        end
      end
    end

    local existing_buf = nil
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
        local name = vim.api.nvim_buf_get_name(buf)
        if name ~= "" and normalize_abs(name) == target_path then
          existing_buf = buf
          break
        end
      end
    end

    if existing_buf then
      vim.api.nvim_win_set_buf(0, existing_buf)
    else
      local st = vim.uv.fs_stat(target_path)
      if not st or st.type ~= "file" then
        return false, "nuxifier.synctex.inverse_search: file not found: " .. target_path
      end
      vim.cmd.edit(vim.fn.fnameescape(target_path))
    end
  end

  local cur_win = vim.api.nvim_get_current_win()
  local cur_buf = vim.api.nvim_win_get_buf(cur_win)
  local line_count = math.max(1, vim.api.nvim_buf_line_count(cur_buf))
  local target_line = math.min(math.max(1, math.floor(tonumber(real_loc.line) or 1)), line_count)

  local line_text = vim.api.nvim_buf_get_lines(cur_buf, target_line - 1, target_line, false)[1] or ""
  local raw_col = tonumber(col)
  local target_col = 0
  if raw_col and raw_col > 1 then
    target_col = math.min(math.floor(raw_col) - 1, math.max(0, #line_text - 1))
  end

  vim.api.nvim_win_set_cursor(cur_win, { target_line, target_col })
  if #vim.api.nvim_list_uis() > 0 then
    pcall(vim.cmd, "normal! zz")
  end

  return true, nil
end

---Build the viewer inverse-search command template targeting this Neovim RPC server.
---@param servername string | nil Defaults to vim.v.servername.
---@return string | nil cmd
function M.editor_command(servername)
  local srv = servername
  if srv == nil then
    srv = vim.v.servername
  end
  if type(srv) ~= "string" or srv == "" then
    return nil
  end

  local lua_expr = "require('nuxifier.synctex').inverse_search([====[%{input}]====], %{line}, %{column})"
  return string.format("nvim --server %s --remote-lua %q", shell_quote(srv), lua_expr)
end

return M
