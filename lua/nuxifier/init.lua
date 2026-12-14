---Public entrypoint and statusline API for nuxifier.nvim.

local compiler = require("nuxifier.compiler")
local config = require("nuxifier.config")
local draft_ipc = require("nuxifier.draft_ipc")
local math_preview = require("nuxifier.math")
local parser = require("nuxifier.parser")
local preamble = require("nuxifier.preamble")
local root = require("nuxifier.root")
local shadow = require("nuxifier.shadow")
local shortcuts = require("nuxifier.shortcuts")
local synctex = require("nuxifier.synctex")
local template = require("nuxifier.template")
local viewer = require("nuxifier.viewer")

local orig_vim_system = vim.system

---@alias NuxifierState "idle" | "debouncing" | "dumping_preamble" | "compiling" | "error"

---@class NuxifierStatus
---@field state NuxifierState
---@field active boolean
---@field mode "full" | "partial"
---@field engine "pdflatex" | "lualatex" | "xelatex" | nil
---@field root string | nil
---@field preamble_cached boolean
---@field preamble_poisoned boolean
---@field last_duration_ms number | nil
---@field errors integer
---@field warnings integer
---@field partial_enabled boolean
---@field warm_worker_ready boolean
---@field draft_ipc_active boolean
---@field math_preview_active boolean

---@class NuxifierLiveSession
---@field project NuxifierProject
---@field augroup integer
---@field augroup_name string
---@field buffers table<integer, boolean>

local M = {}

---@type table<string, NuxifierLiveSession>
local active_projects = {}

---@type table<string, boolean>
local TEX_FILETYPES = {
  tex = true,
  plaintex = true,
  latex = true,
}

---@type table<string, boolean>
local PROJECT_FILE_EXTS = {
  [".tex"] = true,
  [".ltx"] = true,
  [".sty"] = true,
  [".cls"] = true,
  [".bib"] = true,
  [".tikz"] = true,
  [".pgf"] = true,
}

---@type table<string, NuxifierStatus>
local project_status = {}

---@type table<string, NuxifierProject>
local project_meta = {}

---@type table<string, NuxifierDiagnosticItem[]>
local project_diagnostics = {}

---@type table<string, string>
local project_log_path = {}

---@type table<string, boolean>
local project_partial = {}

---@type table<string, integer>
local project_toggle_run_count = {}

---@type table<string, boolean>
local project_viewer_opened = {}

---@type table<string, boolean>
local project_viewer_opening = {}

---@type table<string, integer>
local project_viewer_gen = {}

---@type table<string, boolean>
local project_pending_forward = {}

---@type table<string, table<string, boolean>>
local tracked_workspaces = {}

---@type table<string, integer>
local project_last_handled_run = {}

---@type table<integer, { was_unclosed_math: boolean, last_line_count: integer | nil }>
local buf_insert_state = {}

---@type table<string, uv.uv_timer_t>
local project_idle_full_timers = {}

---@type table<string, boolean>
local project_needs_full_refresh = {}

---@param hash string
local function clear_idle_full_timer(hash)
  local timer = project_idle_full_timers[hash]
  if timer then
    project_idle_full_timers[hash] = nil
    if not timer:is_closing() then
      pcall(timer.stop, timer)
      pcall(timer.close, timer)
    end
  end
end

local function clear_all_idle_full_timers()
  for h in pairs(project_idle_full_timers) do
    clear_idle_full_timer(h)
  end
  project_needs_full_refresh = {}
end

---@type table<string, boolean>
local WORD_BOUNDARY_CHARS = {
  [" "] = true,
  ["\t"] = true,
  ["."] = true,
  [","] = true,
  [";"] = true,
  ["!"] = true,
  ["?"] = true,
  ["}"] = true,
  ["$"] = true,
  [")"] = true,
}

local reset_generation = 0

---Resolve whether partial compilation is enabled for a project (per-project override or config default).
---@param project_hash string | nil
---@param cfg NuxifierConfig
---@return boolean
local function resolve_partial_enabled(project_hash, cfg)
  if project_hash and project_partial[project_hash] ~= nil then
    return project_partial[project_hash]
  end
  return cfg.partial.enabled == true
end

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

---Check whether `child` equals `parent` or resides inside `parent`.
---@param parent string
---@param child string
---@return boolean
local function is_path_under(parent, child)
  local norm_parent = normalize_abs(parent)
  local norm_child = normalize_abs(child)
  if norm_child == norm_parent then
    return true
  end
  local prefix = norm_parent == "/" and "/" or (norm_parent .. "/")
  return vim.startswith(norm_child, prefix)
end

---@param cfg NuxifierConfig
---@return NuxifierStatus
local function default_status(cfg)
  return {
    state = "idle",
    active = false,
    mode = cfg.partial.enabled and "partial" or "full",
    engine = nil,
    root = nil,
    preamble_cached = false,
    preamble_poisoned = false,
    last_duration_ms = nil,
    errors = 0,
    warnings = 0,
    partial_enabled = cfg.partial.enabled,
    warm_worker_ready = false,
    draft_ipc_active = draft_ipc.is_enabled(cfg),
    math_preview_active = math_preview.is_enabled(cfg),
  }
end

---Ensure a status entry exists for `project` and return it.
---@param project NuxifierProject
---@param cfg NuxifierConfig | nil
---@return NuxifierStatus
local function ensure_project_status(project, cfg)
  local resolved_cfg = cfg or config.get()
  local hash = project.project_hash
  local st = project_status[hash]
  local partial_on = resolve_partial_enabled(hash, resolved_cfg)
  if not st then
    st = default_status(resolved_cfg)
    st.partial_enabled = partial_on
    st.mode = partial_on and "partial" or "full"
    project_status[hash] = st
  else
    st.partial_enabled = partial_on
  end
  st.engine = project.engine
  st.root = project.root_dir
  st.active = active_projects[hash] ~= nil
  project_meta[hash] = vim.deepcopy(project)
  return st
end

---Apply a compiler state snapshot onto a project's NuxifierStatus record.
---@param project NuxifierProject
---@param snap table
local function apply_compiler_snapshot(project, snap)
  local cfg = config.get()
  local hash = project.project_hash
  local st = ensure_project_status(project, cfg)
  local partial_on = resolve_partial_enabled(hash, cfg)
  st.state = snap.state or "idle"
  st.partial_enabled = partial_on

  local toggle_rc = project_toggle_run_count[hash]
  local is_busy = (snap.has_active_run == true) or (snap.pending_req ~= nil)
  if is_busy then
    st.mode = snap.mode or st.mode
  elseif toggle_rc ~= nil and (snap.run_count or 0) <= toggle_rc then
    st.mode = partial_on and "partial" or "full"
  else
    st.mode = snap.mode or (partial_on and "partial" or "full")
  end

  st.engine = snap.engine or project.engine
  st.root = snap.root or project.root_dir
  if snap.preamble_cached ~= nil then
    st.preamble_cached = snap.preamble_cached == true
  end
  if snap.preamble_poisoned ~= nil then
    st.preamble_poisoned = snap.preamble_poisoned == true
  end
  if snap.warm_worker_ready ~= nil then
    st.warm_worker_ready = snap.warm_worker_ready == true
  end
  if snap.errors ~= nil then
    st.errors = snap.errors
  end
  if snap.warnings ~= nil then
    st.warnings = snap.warnings
  end
  if type(snap.last_diagnostics) == "table" then
    project_diagnostics[hash] = vim.deepcopy(snap.last_diagnostics)
  end
  local log_p = snap.last_log_path or (snap.last_result and snap.last_result.log_path)
  if type(log_p) == "string" and log_p ~= "" then
    project_log_path[hash] = log_p
  end
  if type(snap.ws_base_dir) == "string" and snap.ws_base_dir ~= "" then
    tracked_workspaces[hash] = tracked_workspaces[hash] or {}
    tracked_workspaces[hash][normalize_abs(snap.ws_base_dir)] = true
  end
  st.last_duration_ms = snap.last_duration_ms
end

---Sync any states tracked by compiler.lua into local status tables.
local function sync_from_compiler()
  for _, snap in pairs(compiler.list_states()) do
    if snap.project then
      apply_compiler_snapshot(snap.project, snap)
    end
  end
end

---Check whether a viewer launch is safe in the current Neovim session.
---@param viewer_name string | nil
---@param adapter NuxifierViewerAdapter | nil
---@return boolean
local function can_auto_open_viewer(viewer_name, adapter)
  if not adapter then
    return false
  end
  if #vim.api.nvim_list_uis() > 0 then
    return true
  end
  if viewer.is_registered(viewer_name) then
    return true
  end
  if vim.system ~= orig_vim_system then
    return true
  end
  return false
end

---Build a workspace descriptor for SyncTeX coordinate mapping, discovering on-disk shadow files.
---@param project NuxifierProject
---@param cfg NuxifierConfig
---@param build_meta NuxifierSyncMeta | nil
---@param focus_file string | nil
---@return NuxifierWorkspace | nil
local function build_workspace_for_sync(project, cfg, build_meta, focus_file)
  local base_dir = nil
  if type(build_meta) == "table" then
    if type(build_meta.live_pdf) == "string" and build_meta.live_pdf ~= "" then
      local live_dir = vim.fs.dirname(normalize_abs(build_meta.live_pdf))
      if vim.fs.basename(live_dir) == "live" then
        base_dir = vim.fs.dirname(live_dir)
      end
    end
    if not base_dir and type(build_meta.synthetic_file) == "string" and build_meta.synthetic_file ~= "" then
      local src_dir = vim.fs.dirname(normalize_abs(build_meta.synthetic_file))
      if vim.fs.basename(src_dir) == "src" then
        base_dir = vim.fs.dirname(src_dir)
      end
    end
  end

  ---@type NuxifierWorkspace | nil
  local ws = nil
  if base_dir then
    local norm_base = normalize_abs(base_dir)
    ws = {
      project_hash = project.project_hash,
      root_dir = normalize_abs(project.root_dir),
      base_dir = norm_base,
      src_dir = normalize_abs(vim.fs.joinpath(norm_base, "src")),
      build_dir = normalize_abs(vim.fs.joinpath(norm_base, "build")),
      fmt_dir = normalize_abs(vim.fs.joinpath(norm_base, "fmt")),
      live_dir = normalize_abs(vim.fs.joinpath(norm_base, "live")),
      using_shm = vim.startswith(norm_base, "/dev/shm/"),
      shadowed_files = {},
    }
  else
    ws = shadow.ensure(project, cfg)
  end

  if ws and type(focus_file) == "string" and focus_file ~= "" then
    local norm_focus = normalize_abs(focus_file)
    local norm_root = normalize_abs(ws.root_dir)
    local root_prefix = norm_root == "/" and "/" or (norm_root .. "/")
    if vim.startswith(norm_focus, root_prefix) then
      local rel = norm_focus:sub(#root_prefix + 1)
      if rel ~= "" then
        local shadow_candidate = normalize_abs(vim.fs.joinpath(ws.src_dir, rel))
        local st = vim.uv.fs_stat(shadow_candidate)
        if st and st.type == "file" then
          ws.shadowed_files[norm_focus] = shadow_candidate
        end
      end
    end
  end

  return ws
end

---Handle post-build SyncTeX registration and first-success viewer auto-open.
---@param project NuxifierProject
---@param snap table
local function maybe_handle_build_completion(project, snap)
  local res = snap.last_result
  if type(res) ~= "table" or snap.has_active_run then
    return
  end

  local hash = project.project_hash
  local run_count = tonumber(snap.run_count) or 0
  if run_count <= (project_last_handled_run[hash] or 0) then
    return
  end
  project_last_handled_run[hash] = run_count

  if not res.ok or not res.pdf_updated or type(res.live_pdf) ~= "string" or res.live_pdf == "" then
    return
  end

  local cfg = config.get()
  local build_meta = snap.last_sync_meta
  local ws = build_workspace_for_sync(project, cfg, build_meta, nil)
  if ws then
    tracked_workspaces[hash] = tracked_workspaces[hash] or {}
    tracked_workspaces[hash][normalize_abs(ws.base_dir)] = true
    synctex.register_context(ws, build_meta)
  end

  if cfg.viewer.name == "none" then
    return
  end

  local adapter = viewer.get(cfg.viewer.name)
  if not adapter or not can_auto_open_viewer(cfg.viewer.name, adapter) then
    return
  end

  local function maybe_auto_forward()
    local latest_cfg = config.get()
    if not (latest_cfg.synctex.enabled and latest_cfg.synctex.auto_forward_on_build) then
      return
    end
    local cur_buf = vim.api.nvim_get_current_buf()
    if vim.api.nvim_buf_is_valid(cur_buf) then
      local cur_name = vim.api.nvim_buf_get_name(cur_buf)
      if cur_name ~= "" and is_path_under(project.root_dir, cur_name) then
        M.forward_sync(cur_buf)
      end
    end
  end

  if cfg.viewer.auto_open and not project_viewer_opened[hash] then
    if project_viewer_opening[hash] then
      if cfg.synctex.enabled and cfg.synctex.auto_forward_on_build then
        project_pending_forward[hash] = true
      end
      return
    end

    local gen = reset_generation
    local vgen = project_viewer_gen[hash] or 0
    local live_pdf = res.live_pdf
    ---@type NuxifierViewerOpenOpts
    local open_opts = {
      focus = cfg.viewer.focus_on_open,
      editor_cmd = (cfg.synctex.enabled and cfg.synctex.inverse_search) and synctex.editor_command() or nil,
    }
    project_viewer_opening[hash] = true
    project_pending_forward[hash] = (cfg.synctex.enabled and cfg.synctex.auto_forward_on_build) == true
    adapter.is_running(live_pdf, function(running)
      if gen ~= reset_generation or (project_viewer_gen[hash] or 0) ~= vgen then
        return
      end
      project_viewer_opening[hash] = nil
      local do_fwd = project_pending_forward[hash] == true
      project_pending_forward[hash] = nil
      if running then
        project_viewer_opened[hash] = true
        if do_fwd then
          maybe_auto_forward()
        end
        return
      end
      local opened = adapter.open(live_pdf, open_opts)
      if opened then
        project_viewer_opened[hash] = true
        if do_fwd then
          maybe_auto_forward()
        end
      end
    end)
    return
  end

  maybe_auto_forward()
end

compiler.set_state_listener(function(project, snap)
  if not project or not snap then
    for _, session in pairs(active_projects) do
      pcall(vim.api.nvim_del_augroup_by_id, session.augroup)
    end
    active_projects = {}
    shortcuts.reset()
    project_status = {}
    project_meta = {}
    project_diagnostics = {}
    project_log_path = {}
    project_partial = {}
    project_toggle_run_count = {}
    project_viewer_opened = {}
    project_viewer_opening = {}
    project_viewer_gen = {}
    project_pending_forward = {}
    tracked_workspaces = {}
    project_last_handled_run = {}
    buf_insert_state = {}
    clear_all_idle_full_timers()
    reset_generation = reset_generation + 1
    synctex.reset()
    template.reset()
    math_preview.shutdown()
    draft_ipc.reset()
    return
  end
  apply_compiler_snapshot(project, snap)
  maybe_handle_build_completion(project, snap)
end)

---Resolve the 1-indexed cursor line for a buffer from an active window, if visible.
---@param bufnr integer
---@return integer | nil
local function get_buffer_cursor_line(bufnr)
  local cur_win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_is_valid(cur_win) and vim.api.nvim_win_get_buf(cur_win) == bufnr then
    return vim.api.nvim_win_get_cursor(cur_win)[1]
  end
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == bufnr then
      return vim.api.nvim_win_get_cursor(win)[1]
    end
  end
  return nil
end

---Resolve the visible 1-indexed top/bottom lines for `bufnr` if displayed in the current window.
---@param bufnr integer
---@return integer | nil view_top
---@return integer | nil view_bottom
local function get_buffer_view_bounds(bufnr)
  local cur_win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_is_valid(cur_win) and vim.api.nvim_win_get_buf(cur_win) == bufnr then
    local ok_top, top_l = pcall(vim.fn.line, "w0")
    local ok_bot, bot_l = pcall(vim.fn.line, "w$")
    return (ok_top and type(top_l) == "number" and top_l >= 1) and top_l or nil,
      (ok_bot and type(bot_l) == "number" and bot_l >= 1) and bot_l or nil
  end
  return nil, nil
end

---Check whether the most recent Insert-mode edit landed on a word or TeX group boundary.
---@param bufnr integer
---@param bstate { was_unclosed_math: boolean, last_line_count: integer | nil }
---@return boolean
local function is_word_boundary_edit(bufnr, bstate)
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local prev_count = bstate.last_line_count
  bstate.last_line_count = line_count
  if prev_count ~= nil and line_count > prev_count then
    return true
  end

  local win = vim.api.nvim_get_current_win()
  if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= bufnr then
    return false
  end
  local pos = vim.api.nvim_win_get_cursor(win)
  local row, col = pos[1], pos[2]
  if col < 1 then
    return false
  end
  local line = (vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false))[1] or ""
  if col > #line then
    return false
  end
  local prev_ch = line:sub(col, col)
  return WORD_BOUNDARY_CHARS[prev_ch] == true
end

---Check whether `bufnr` is a TeX buffer by filetype or file extension.
---@param bufnr integer
---@return boolean
local function is_tex_buffer(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  local ft = vim.bo[bufnr].filetype
  if TEX_FILETYPES[ft] then
    return true
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name ~= "" then
    local lower = name:lower()
    if vim.endswith(lower, ".tex") or vim.endswith(lower, ".ltx") then
      return true
    end
  end
  return false
end

---Check whether a loaded buffer belongs to `project` and should trigger live rebuilds.
---@param bufnr integer
---@param project NuxifierProject
---@param cfg NuxifierConfig
---@return boolean
local function is_project_source_buffer(bufnr, project, cfg)
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return false
  end
  if vim.bo[bufnr].buftype ~= "" then
    return false
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" or not is_path_under(project.root_dir, name) then
    return false
  end

  local ft = vim.bo[bufnr].filetype
  local ext = name:lower():match("(%.[^./\\]+)$") or ""
  if not TEX_FILETYPES[ft] and ft ~= "bib" and not PROJECT_FILE_EXTS[ext] then
    return false
  end

  if is_tex_buffer(bufnr) then
    local detected = root.detect(bufnr, cfg)
    if detected and detected.project_hash ~= project.project_hash then
      return false
    end
  end

  return true
end

---Stop an active project session by hash, clearing its autocmds, timers, and active builds.
---@param hash string
---@return boolean was_active
local function stop_project(hash)
  local session = active_projects[hash]
  local was_active = session ~= nil
  if session then
    active_projects[hash] = nil
    pcall(vim.api.nvim_del_augroup_by_id, session.augroup)
    local cur_cfg = config.get()
    for b in pairs(session.buffers) do
      buf_insert_state[b] = nil
      if not cur_cfg.shortcuts.enabled then
        shortcuts.detach(b)
      end
    end
  end

  compiler.cancel(hash)
  draft_ipc.stop(hash)
  clear_idle_full_timer(hash)
  project_needs_full_refresh[hash] = nil

  -- Intentionally clear viewer-opened state on stop (and advance viewer generation to invalidate
  -- any in-flight is_running callback) so restarting live mode can reopen a viewer that was closed
  -- while stopped; adapter.is_running() still avoids duplicate viewer windows if it stayed open.
  project_viewer_gen[hash] = (project_viewer_gen[hash] or 0) + 1
  project_viewer_opened[hash] = nil
  project_viewer_opening[hash] = nil
  project_pending_forward[hash] = nil

  if project_status[hash] then
    project_status[hash].active = false
    local snap = compiler.get_state(hash)
    if not snap or (not snap.has_active_run and not snap.has_timer) then
      if project_status[hash].state == "debouncing" then
        project_status[hash].state = "idle"
      end
    end
  end

  return was_active
end

---Attach project-scoped buffer autocmds and optional shortcuts to `bufnr`.
---@param session NuxifierLiveSession
---@param bufnr integer
---@param cfg NuxifierConfig
local function attach_buffer_to_session(session, bufnr, cfg)
  if not vim.api.nvim_buf_is_valid(bufnr) or session.buffers[bufnr] then
    return
  end
  session.buffers[bufnr] = true

  local hash = session.project.project_hash
  local augroup = session.augroup

  local edit_events = { "TextChanged" }
  if cfg.compile_in_insert then
    table.insert(edit_events, "TextChangedI")
  end

  vim.api.nvim_create_autocmd(edit_events, {
    group = augroup,
    buffer = bufnr,
    desc = "Nuxifier: schedule debounced build on edit",
    callback = function(ev)
      local live = active_projects[hash]
      if not live or not vim.api.nvim_buf_is_valid(ev.buf) then
        return
      end
      local cur_cfg = config.get()
      local bstate = buf_insert_state[ev.buf]
      if not bstate then
        bstate = {
          was_unclosed_math = false,
          last_line_count = vim.api.nvim_buf_line_count(ev.buf),
        }
        buf_insert_state[ev.buf] = bstate
      end

      local in_insert = ev.event == "TextChangedI"
      local just_closed_math = false
      local delay_override = nil

      if in_insert then
        local unclosed = math_preview.has_unclosed_math_at_cursor(ev.buf)
        if cur_cfg.math_preview and cur_cfg.math_preview.defer_full_build_on_unclosed and unclosed then
          bstate.was_unclosed_math = true
          bstate.last_line_count = vim.api.nvim_buf_line_count(ev.buf)
          return
        end
        just_closed_math = (bstate.was_unclosed_math == true) and not unclosed
        bstate.was_unclosed_math = false
        if cur_cfg.smart_debounce and is_word_boundary_edit(ev.buf, bstate) then
          delay_override = cur_cfg.debounce_boundary_ms
        end
      else
        bstate.was_unclosed_math = false
        bstate.last_line_count = vim.api.nvim_buf_line_count(ev.buf)
      end

      clear_idle_full_timer(hash)
      local partial_on = resolve_partial_enabled(hash, cur_cfg)
      local snap_now = compiler.get_state(hash)
      local auto_partial = in_insert
        and not partial_on
        and cur_cfg.partial
        and cur_cfg.partial.auto_in_insert == true
        and snap_now ~= nil
        and snap_now.has_completed_full_build == true

      local req_mode = (partial_on or auto_partial) and "partial" or "full"
      local req_granularity = nil
      local view_top, view_bottom = nil, nil
      if auto_partial then
        req_granularity = cur_cfg.partial.insert_granularity or "viewport"
        view_top, view_bottom = get_buffer_view_bounds(ev.buf)
        project_needs_full_refresh[hash] = true
      elseif req_mode == "full" then
        project_needs_full_refresh[hash] = nil
      end

      ---@type NuxifierBuildRequest
      local req = {
        mode = req_mode,
        granularity = req_granularity,
        view_top = view_top,
        view_bottom = view_bottom,
        rebuild_preamble = false,
        sync_to_root = false,
        bufnr = ev.buf,
        cursor_line = get_buffer_cursor_line(ev.buf),
        trigger = "edit",
        delay_ms = delay_override,
        in_insert = in_insert,
      }
      if just_closed_math then
        compiler.run_now(live.project, req)
      else
        compiler.schedule(live.project, req)
      end

      if in_insert and draft_ipc.is_enabled(cur_cfg) then
        if math_preview.is_cursor_in_math(ev.buf, "i") then
          draft_ipc.hide()
        else
          draft_ipc.schedule_preview(live.project, ev.buf, cur_cfg)
        end
      end

      if auto_partial and cur_cfg.partial and (cur_cfg.partial.full_build_idle_ms or 0) > 0 then
        local idle_ms = cur_cfg.partial.full_build_idle_ms
        local idle_timer = vim.uv.new_timer()
        if idle_timer then
          project_idle_full_timers[hash] = idle_timer
          local buf_ref = ev.buf
          idle_timer:start(idle_ms, 0, function()
            vim.schedule(function()
              if project_idle_full_timers[hash] ~= idle_timer then
                return
              end
              clear_idle_full_timer(hash)
              local live_now = active_projects[hash]
              if not live_now or not project_needs_full_refresh[hash] then
                return
              end
              local latest_cfg = config.get()
              if resolve_partial_enabled(hash, latest_cfg) then
                project_needs_full_refresh[hash] = nil
                return
              end
              project_needs_full_refresh[hash] = nil
              compiler.schedule(live_now.project, {
                mode = "full",
                rebuild_preamble = false,
                sync_to_root = false,
                bufnr = vim.api.nvim_buf_is_valid(buf_ref) and buf_ref or nil,
                cursor_line = vim.api.nvim_buf_is_valid(buf_ref) and get_buffer_cursor_line(buf_ref) or nil,
                trigger = "edit",
                in_insert = false,
              })
            end)
          end)
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd("InsertLeave", {
    group = augroup,
    buffer = bufnr,
    desc = "Nuxifier: run deferred full refresh or SyncTeX refresh after Insert mode",
    callback = function(ev)
      local live = active_projects[hash]
      if not live or not vim.api.nvim_buf_is_valid(ev.buf) then
        return
      end
      clear_idle_full_timer(hash)
      draft_ipc.hide()
      local cur_cfg = config.get()
      local partial_on = resolve_partial_enabled(hash, cur_cfg)
      if project_needs_full_refresh[hash] and not partial_on then
        project_needs_full_refresh[hash] = nil
        compiler.schedule(live.project, {
          mode = "full",
          rebuild_preamble = false,
          sync_to_root = false,
          bufnr = ev.buf,
          cursor_line = get_buffer_cursor_line(ev.buf),
          trigger = "edit",
          in_insert = false,
        })
        return
      end
      if cur_cfg.synctex and cur_cfg.synctex.enabled and cur_cfg.compiler and cur_cfg.compiler.draft_synctex == "off" then
        local snap = compiler.get_state(hash)
        if snap and snap.needs_synctex_refresh and not snap.has_active_run and not snap.pending_req then
          compiler.schedule(live.project, {
            mode = partial_on and "partial" or "full",
            rebuild_preamble = false,
            sync_to_root = false,
            bufnr = ev.buf,
            cursor_line = get_buffer_cursor_line(ev.buf),
            trigger = "edit",
            in_insert = false,
          })
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd("BufLeave", {
    group = augroup,
    buffer = bufnr,
    desc = "Nuxifier: hide terminal draft preview when leaving buffer",
    callback = function()
      draft_ipc.hide()
    end,
  })

  vim.api.nvim_create_autocmd("BufWritePost", {
    group = augroup,
    buffer = bufnr,
    desc = "Nuxifier: trigger build on save",
    callback = function(ev)
      local live = active_projects[hash]
      if not live or not vim.api.nvim_buf_is_valid(ev.buf) then
        return
      end
      clear_idle_full_timer(hash)
      project_needs_full_refresh[hash] = nil
      local cur_cfg = config.get()
      live.project.engine = root.detect_engine(live.project.main_tex, nil, cur_cfg)
      local partial_on = resolve_partial_enabled(hash, cur_cfg)
      local use_full = (cur_cfg.partial.full_build_on_save == true) or (not partial_on)
      ---@type NuxifierBuildRequest
      local req = {
        mode = use_full and "full" or "partial",
        rebuild_preamble = false,
        sync_to_root = use_full and (cur_cfg.compiler.sync_pdf_to_root == true) or false,
        bufnr = ev.buf,
        cursor_line = get_buffer_cursor_line(ev.buf),
        trigger = "save",
      }
      compiler.run_now(live.project, req)
    end,
  })

  vim.api.nvim_create_autocmd("BufUnload", {
    group = augroup,
    buffer = bufnr,
    desc = "Nuxifier: detach unloaded buffer from live session",
    callback = function(ev)
      local live = active_projects[hash]
      if not live then
        return
      end
      live.buffers[ev.buf] = nil
      buf_insert_state[ev.buf] = nil
      shortcuts.detach(ev.buf)
      pcall(vim.api.nvim_clear_autocmds, { group = live.augroup, buffer = ev.buf })

      local remaining = 0
      for b in pairs(live.buffers) do
        if b ~= ev.buf and vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_is_loaded(b) then
          remaining = remaining + 1
        else
          live.buffers[b] = nil
        end
      end

      if remaining == 0 then
        stop_project(hash)
      end
    end,
  })

  if cfg.shortcuts.enabled and is_tex_buffer(bufnr) then
    shortcuts.attach(bufnr, cfg)
  end

  if project_diagnostics[hash] and #project_diagnostics[hash] > 0 then
    parser.refresh_buffer_diagnostics(bufnr, project_diagnostics[hash], session.project.root_dir)
  end
end

---Cleanly stop all sessions, terminate active compiler process groups, and optionally delete shadow dirs on exit.
local function handle_vim_leave()
  local cur_cfg = config.get()

  local active_hashes = {}
  for h in pairs(active_projects) do
    table.insert(active_hashes, h)
  end
  for _, h in ipairs(active_hashes) do
    stop_project(h)
  end

  compiler.shutdown()
  math_preview.shutdown()
  draft_ipc.shutdown()

  if not cur_cfg.shadow.cleanup_on_exit then
    return
  end

  sync_from_compiler()
  local base_root = shadow.resolve_base_dir(cur_cfg)
  local all_hashes = {}
  for h in pairs(project_meta) do
    all_hashes[h] = true
  end
  for h in pairs(tracked_workspaces) do
    all_hashes[h] = true
  end

  for h in pairs(all_hashes) do
    local proj = project_meta[h]
    local root_dir = (proj and proj.root_dir) or ""
    local bases = {}
    if tracked_workspaces[h] then
      for bdir in pairs(tracked_workspaces[h]) do
        bases[normalize_abs(bdir)] = true
      end
    end
    bases[normalize_abs(vim.fs.joinpath(base_root, h))] = true

    for proj_base in pairs(bases) do
      if vim.uv.fs_stat(proj_base) ~= nil then
        ---@type NuxifierWorkspace
        local ws = {
          project_hash = h,
          root_dir = root_dir,
          base_dir = proj_base,
          src_dir = vim.fs.joinpath(proj_base, "src"),
          build_dir = vim.fs.joinpath(proj_base, "build"),
          fmt_dir = vim.fs.joinpath(proj_base, "fmt"),
          live_dir = vim.fs.joinpath(proj_base, "live"),
          using_shm = vim.startswith(proj_base, "/dev/shm/"),
          shadowed_files = {},
        }
        pcall(shadow.cleanup, ws, true)
      end
    end
  end
  tracked_workspaces = {}
end

local resolve_tracked_hash

---Ensure the lazy FileType, BufReadPost, and VimLeavePre bootstrap autocmds exist.
local function ensure_bootstrap_autocmd()
  local bootstrap_group = vim.api.nvim_create_augroup("nuxifier_bootstrap", { clear = true })
  vim.api.nvim_create_autocmd("FileType", {
    group = bootstrap_group,
    pattern = { "tex", "plaintex", "latex" },
    desc = "Nuxifier lazy auto-start and optional shortcuts bootstrap",
    callback = function(ev)
      if not vim.api.nvim_buf_is_valid(ev.buf) or vim.bo[ev.buf].buftype ~= "" then
        return
      end
      local cfg = config.get()
      if cfg.math_preview and cfg.math_preview.enabled then
        math_preview.maybe_auto_attach(ev.buf)
      end
      if not config.is_configured() then
        return
      end
      local buf_name = vim.api.nvim_buf_get_name(ev.buf)
      if buf_name ~= "" then
        local _, tpl_err = template.maybe_apply(ev.buf, cfg)
        if tpl_err and cfg.log_level ~= "error" then
          vim.notify("nuxifier: " .. tostring(tpl_err), vim.log.levels.WARN)
        end
      end
      if cfg.auto_start and buf_name ~= "" then
        M.start(ev.buf)
      elseif cfg.shortcuts.enabled then
        shortcuts.attach(ev.buf, cfg)
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "BufNewFile", "BufReadPost" }, {
    group = bootstrap_group,
    pattern = { "*.tex", "*.ltx", "*.sty", "*.cls", "*.bib", "*.tikz", "*.pgf" },
    desc = "Nuxifier: apply starter template on empty main.tex and publish cached diagnostics",
    callback = function(ev)
      if not vim.api.nvim_buf_is_valid(ev.buf) or vim.bo[ev.buf].buftype ~= "" then
        return
      end
      if config.is_configured() then
        local cfg = config.get()
        local _, tpl_err = template.maybe_apply(ev.buf, cfg)
        if tpl_err and cfg.log_level ~= "error" then
          vim.notify("nuxifier: " .. tostring(tpl_err), vim.log.levels.WARN)
        end
      end
      if ev.event ~= "BufReadPost" or next(project_diagnostics) == nil then
        return
      end
      local cfg = config.get()
      local hash = resolve_tracked_hash(ev.buf, false, cfg)
      if hash and project_diagnostics[hash] and #project_diagnostics[hash] > 0 then
        local proj = project_meta[hash]
        parser.refresh_buffer_diagnostics(ev.buf, project_diagnostics[hash], proj and proj.root_dir or nil)
      end
    end,
  })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = bootstrap_group,
    desc = "Nuxifier: cancel active compiler jobs and clean up shadow workspaces on exit",
    callback = handle_vim_leave,
  })
end

---Find the active project_hash associated with `target_buf`, if any.
---@param target_buf integer
---@return string | nil
local function find_active_hash_for_buffer(target_buf)
  for hash, session in pairs(active_projects) do
    if session.buffers[target_buf] then
      return hash
    end
  end
  return nil
end

---Resolve the tracked project_hash matching `bufnr`, if any.
---@param target_buf integer
---@param explicit_buf boolean
---@param cfg NuxifierConfig
---@return string | nil
resolve_tracked_hash = function(target_buf, explicit_buf, cfg)
  if not vim.api.nvim_buf_is_valid(target_buf) then
    return nil
  end

  local active_hash = find_active_hash_for_buffer(target_buf)
  if active_hash then
    return active_hash
  end

  local raw_name = vim.api.nvim_buf_get_name(target_buf)
  if raw_name == "" then
    return nil
  end

  sync_from_compiler()
  if next(project_meta) == nil then
    return nil
  end

  local buf_path = normalize_abs(raw_name)

  -- Exact entrypoint match first.
  for hash, proj in pairs(project_meta) do
    if normalize_abs(proj.main_tex) == buf_path then
      return hash
    end
  end

  -- Longest root_dir prefix match for subfiles.
  local best_len = -1
  local best_hashes = {}
  for hash, proj in pairs(project_meta) do
    if is_path_under(proj.root_dir, buf_path) then
      local rlen = #normalize_abs(proj.root_dir)
      if rlen > best_len then
        best_len = rlen
        best_hashes = { hash }
      elseif rlen == best_len then
        table.insert(best_hashes, hash)
      end
    end
  end

  if #best_hashes == 1 then
    return best_hashes[1]
  end

  if #best_hashes > 1 or explicit_buf then
    local detected = root.detect(target_buf, cfg)
    if detected and (project_status[detected.project_hash] or compiler.get_state(detected.project_hash)) then
      return detected.project_hash
    end
  end

  return nil
end

---Configure nuxifier.nvim with user options.
---@param opts table | nil
---@return NuxifierConfig
function M.setup(opts)
  local cfg = config.setup(opts)
  ensure_bootstrap_autocmd()
  math_preview.on_setup(cfg)
  if not cfg.shortcuts.enabled then
    shortcuts.reset()
  end

  -- Refresh buffer autocmds and shortcuts on any already-active live sessions.
  for _, session in pairs(active_projects) do
    local old_bufs = {}
    for b in pairs(session.buffers) do
      table.insert(old_bufs, b)
      pcall(vim.api.nvim_clear_autocmds, { group = session.augroup, buffer = b })
    end
    session.buffers = {}
    for _, b in ipairs(old_bufs) do
      if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_is_loaded(b) then
        attach_buffer_to_session(session, b, cfg)
      end
    end
  end

  if cfg.auto_start or cfg.shortcuts.enabled or (cfg.template and cfg.template.enabled) then
    local cur_buf = vim.api.nvim_get_current_buf()
    if vim.api.nvim_buf_is_valid(cur_buf) and vim.bo[cur_buf].buftype == "" and is_tex_buffer(cur_buf) then
      local name = vim.api.nvim_buf_get_name(cur_buf)
      if name ~= "" then
        local _, tpl_err = template.maybe_apply(cur_buf, cfg)
        if tpl_err and cfg.log_level ~= "error" then
          vim.notify("nuxifier: " .. tostring(tpl_err), vim.log.levels.WARN)
        end
      end
      if cfg.auto_start and name ~= "" then
        M.start(cur_buf)
      elseif cfg.shortcuts.enabled then
        shortcuts.attach(cur_buf, cfg)
      end
    end
  end
  return cfg
end

---Return live build and diagnostic status for statusline integrations.
---@param bufnr integer | nil
---@return NuxifierStatus
function M.status(bufnr)
  local cfg = config.get()
  local explicit_buf = bufnr ~= nil and bufnr ~= 0
  local target_buf = explicit_buf and bufnr or vim.api.nvim_get_current_buf()

  local hash = resolve_tracked_hash(target_buf, explicit_buf, cfg)
  if not hash then
    return vim.deepcopy(default_status(cfg))
  end

  local snap = compiler.get_state(hash)
  if snap and snap.project then
    apply_compiler_snapshot(snap.project, snap)
  elseif project_status[hash] then
    local partial_on = resolve_partial_enabled(hash, cfg)
    project_status[hash].partial_enabled = partial_on
    project_status[hash].mode = partial_on and "partial" or "full"
  end

  local st = project_status[hash] or default_status(cfg)
  st.active = active_projects[hash] ~= nil
  st.math_preview_active = math_preview.is_enabled(cfg)
  return vim.deepcopy(st)
end

---Start live LaTeX compilation for the given or current buffer.
---@param bufnr integer | nil
---@return boolean started
---@return string | nil err
function M.start(bufnr)
  local cfg = config.get()
  local explicit_buf = bufnr ~= nil and bufnr ~= 0
  local target_buf = explicit_buf and bufnr or vim.api.nvim_get_current_buf()

  if not vim.api.nvim_buf_is_valid(target_buf) then
    local msg = "invalid buffer for start"
    vim.notify("nuxifier: " .. msg, vim.log.levels.ERROR)
    return false, msg
  end

  local _, tpl_err = template.maybe_apply(target_buf, cfg)
  if tpl_err and cfg.log_level ~= "error" then
    vim.notify("nuxifier: " .. tostring(tpl_err), vim.log.levels.WARN)
  end

  local project, err = root.detect(target_buf, cfg)
  if not project then
    local msg = tostring(err or "no LaTeX project found")
    vim.notify("nuxifier: " .. msg, vim.log.levels.ERROR)
    return false, msg
  end

  local hash = project.project_hash
  local st = ensure_project_status(project, cfg)

  local function maybe_run_template_build()
    if template.consume_initial_build(target_buf) then
      ---@type NuxifierBuildRequest
      local init_req = {
        mode = "full",
        rebuild_preamble = false,
        sync_to_root = false,
        fast_initial = true,
        bufnr = target_buf,
        cursor_line = get_buffer_cursor_line(target_buf),
        trigger = "edit",
      }
      compiler.run_now(project, init_req, function(res)
        local live = active_projects[hash]
        local snap = compiler.get_state(hash)
        if
          res
          and res.ok
          and live
          and not res.used_fmt
          and snap
          and not snap.has_active_run
          and not snap.has_timer
          and snap.pending_req == nil
        then
          local cur_cfg = config.get()
          if cur_cfg.preamble and cur_cfg.preamble.enabled and cur_cfg.preamble.mode ~= "off" then
            compiler.schedule(live.project, {
              mode = "full",
              rebuild_preamble = false,
              sync_to_root = false,
              bufnr = target_buf,
              cursor_line = get_buffer_cursor_line(target_buf),
              trigger = "edit",
            })
          end
        end
      end)
    end
  end

  local existing = active_projects[hash]
  if existing then
    existing.project = project
    attach_buffer_to_session(existing, target_buf, cfg)
    st.active = true
    maybe_run_template_build()
    return true, nil
  end

  local augroup_name = "nuxifier_live_" .. hash
  local augroup = vim.api.nvim_create_augroup(augroup_name, { clear = true })

  ---@type NuxifierLiveSession
  local session = {
    project = project,
    augroup = augroup,
    augroup_name = augroup_name,
    buffers = {},
  }
  active_projects[hash] = session
  st.active = true

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = augroup,
    desc = "Nuxifier: cancel active jobs and clean up on exit",
    callback = handle_vim_leave,
  })

  vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile" }, {
    group = augroup,
    pattern = { "*.tex", "*.ltx", "*.sty", "*.cls", "*.bib", "*.tikz", "*.pgf" },
    desc = "Nuxifier: attach newly opened project buffers",
    callback = function(ev)
      local live = active_projects[hash]
      if not live or live.buffers[ev.buf] or not vim.api.nvim_buf_is_valid(ev.buf) then
        return
      end
      local cur_cfg = config.get()
      if is_project_source_buffer(ev.buf, live.project, cur_cfg) then
        attach_buffer_to_session(live, ev.buf, cur_cfg)
      end
    end,
  })

  attach_buffer_to_session(session, target_buf, cfg)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if b ~= target_buf and is_project_source_buffer(b, project, cfg) then
      attach_buffer_to_session(session, b, cfg)
    end
  end

  if cfg.math_preview and cfg.math_preview.enabled then
    math_preview.maybe_auto_attach(target_buf)
  end
  maybe_run_template_build()

  return true, nil
end

---Stop live LaTeX compilation and cancel active jobs for the current project.
---@param bufnr integer | nil
---@return boolean stopped
---@return string | nil err
function M.stop(bufnr)
  local cfg = config.get()
  local explicit_buf = bufnr ~= nil and bufnr ~= 0
  local target_buf = explicit_buf and bufnr or vim.api.nvim_get_current_buf()

  local hash = nil
  if vim.api.nvim_buf_is_valid(target_buf) then
    hash = find_active_hash_for_buffer(target_buf)
    if not hash then
      hash = resolve_tracked_hash(target_buf, explicit_buf, cfg)
    end
    if not hash then
      local detected = root.detect(target_buf, cfg)
      if detected then
        hash = detected.project_hash
      end
    end
  end

  if not hash then
    return false, "no active LaTeX project found"
  end

  local was_active = stop_project(hash)
  return was_active, nil
end

---Toggle live LaTeX compilation for the given or current buffer.
---@param bufnr integer | nil
---@return boolean active
---@return string | nil err
function M.toggle(bufnr)
  local cfg = config.get()
  local explicit_buf = bufnr ~= nil and bufnr ~= 0
  local target_buf = explicit_buf and bufnr or vim.api.nvim_get_current_buf()

  if not vim.api.nvim_buf_is_valid(target_buf) then
    local msg = "invalid buffer for toggle"
    vim.notify("nuxifier: " .. msg, vim.log.levels.ERROR)
    return false, msg
  end

  local hash = find_active_hash_for_buffer(target_buf)
  if not hash then
    local tracked = resolve_tracked_hash(target_buf, explicit_buf, cfg)
    if tracked and active_projects[tracked] then
      hash = tracked
    else
      local detected = root.detect(target_buf, cfg)
      if detected and active_projects[detected.project_hash] then
        hash = detected.project_hash
      end
    end
  end

  if hash and active_projects[hash] then
    stop_project(hash)
    return false, nil
  end

  local ok, err = M.start(target_buf)
  return ok, err
end

---Trigger a full build for the current project.
---@param bufnr integer | nil
---@param on_done (fun(result: NuxifierBuildResult)) | nil
---@return boolean started
---@return string | nil err
function M.full_build(bufnr, on_done)
  local target_buf = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  local cfg = config.get()
  local project, err = root.detect(target_buf, cfg)
  if not project then
    vim.notify("nuxifier: " .. tostring(err), vim.log.levels.ERROR)
    return false, err
  end

  ensure_project_status(project, cfg)

  ---@type NuxifierBuildRequest
  local req = {
    mode = "full",
    rebuild_preamble = false,
    sync_to_root = cfg.compiler.sync_pdf_to_root,
    bufnr = target_buf,
    trigger = "manual",
  }

  compiler.run_now(project, req, on_done)
  return true, nil
end

---Clear any cached/poisoned preamble state and rebuild the .fmt file.
---@param bufnr integer | nil
---@param on_done (fun(result: NuxifierBuildResult)) | nil
---@return boolean started
---@return string | nil err
function M.rebuild_preamble(bufnr, on_done)
  local target_buf = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  local cfg = config.get()
  local project, err = root.detect(target_buf, cfg)
  if not project then
    vim.notify("nuxifier: " .. tostring(err), vim.log.levels.ERROR)
    return false, err
  end

  local st = ensure_project_status(project, cfg)
  preamble.clear_poison(project.project_hash)
  st.preamble_cached = false
  st.preamble_poisoned = false

  local qstate = compiler.get_state(project.project_hash)
  if not qstate or not qstate.has_active_run then
    local ws = shadow.ensure(project, cfg)
    if ws then
      preamble.clear_cache(ws)
    end
  end

  ---@type NuxifierBuildRequest
  local req = {
    mode = "full",
    rebuild_preamble = true,
    sync_to_root = cfg.compiler.sync_pdf_to_root,
    bufnr = target_buf,
    trigger = "manual",
  }

  compiler.run_now(project, req, on_done)
  math_preview.shutdown()
  if cfg.math_preview and cfg.math_preview.enabled then
    math_preview.maybe_auto_attach(target_buf)
  end
  return true, nil
end

---Toggle partial-document fast compilation for the current project.
---@param bufnr integer | nil
---@return boolean | nil enabled
---@return string | nil err
function M.toggle_partial(bufnr)
  local cfg = config.get()
  local explicit_buf = bufnr ~= nil and bufnr ~= 0
  local target_buf = explicit_buf and bufnr or vim.api.nvim_get_current_buf()

  local project, err = root.detect(target_buf, cfg)
  if not project then
    local hash = resolve_tracked_hash(target_buf, explicit_buf, cfg)
    if hash and project_meta[hash] then
      project = project_meta[hash]
    end
  end

  if not project then
    local msg = tostring(err or "no LaTeX project found")
    vim.notify("nuxifier: " .. msg, vim.log.levels.WARN)
    return nil, msg
  end

  local hash = project.project_hash
  local st = ensure_project_status(project, cfg)
  local next_enabled = not resolve_partial_enabled(hash, cfg)
  project_partial[hash] = next_enabled

  local snap = compiler.get_state(hash)
  project_toggle_run_count[hash] = (snap and snap.run_count) or 0
  st.partial_enabled = next_enabled
  if not (snap and (snap.has_active_run or snap.pending_req ~= nil)) then
    st.mode = next_enabled and "partial" or "full"
  end

  vim.notify(
    "nuxifier: partial compilation " .. (next_enabled and "enabled" or "disabled"),
    vim.log.levels.INFO
  )
  return next_enabled, nil
end

---Perform SyncTeX forward search from the current cursor position.
---@param bufnr integer | nil
---@return boolean ok
---@return string | nil err
function M.forward_sync(bufnr)
  local cfg = config.get()
  if not cfg.synctex.enabled then
    local msg = "SyncTeX is disabled in configuration"
    vim.notify("nuxifier: " .. msg, vim.log.levels.WARN)
    return false, msg
  end

  local explicit_buf = bufnr ~= nil and bufnr ~= 0
  local target_buf = explicit_buf and bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(target_buf) then
    local msg = "invalid buffer for forward sync"
    vim.notify("nuxifier: " .. msg, vim.log.levels.WARN)
    return false, msg
  end

  sync_from_compiler()
  local project, err = root.detect(target_buf, cfg)
  if not project then
    local hash = resolve_tracked_hash(target_buf, explicit_buf, cfg)
    if hash and project_meta[hash] then
      project = project_meta[hash]
    end
  end

  if not project then
    local msg = tostring(err or "no LaTeX project found")
    vim.notify("nuxifier: " .. msg, vim.log.levels.WARN)
    return false, msg
  end

  local snap = compiler.get_state(project.project_hash)
  local build_meta = snap and snap.last_sync_meta or nil
  local buf_name = vim.api.nvim_buf_get_name(target_buf)
  local ws = build_workspace_for_sync(project, cfg, build_meta, buf_name)
  if not ws then
    local msg = "failed to resolve shadow workspace"
    vim.notify("nuxifier: " .. msg, vim.log.levels.WARN)
    return false, msg
  end

  local line = 1
  local col = 1
  local cur_win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_buf(cur_win) == target_buf then
    local pos = vim.api.nvim_win_get_cursor(cur_win)
    line = pos[1]
    col = pos[2] + 1
  else
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_buf(win) == target_buf then
        local pos = vim.api.nvim_win_get_cursor(win)
        line = pos[1]
        col = pos[2] + 1
        break
      end
    end
  end

  local ok, sync_err = synctex.forward_search(project, ws, target_buf, line, col, build_meta)
  if not ok then
    vim.notify("nuxifier: forward sync failed: " .. tostring(sync_err), vim.log.levels.WARN)
    return false, sync_err
  end

  return true, nil
end

---Check whether vim.ui.select is Neovim's built-in blocking inputlist implementation.
---@return boolean
local function is_default_ui_select()
  if type(vim.ui) ~= "table" or type(vim.ui.select) ~= "function" then
    return true
  end
  local info = debug.getinfo(vim.ui.select, "S")
  local src = info and info.source or ""
  return src:match("vim[/\\]ui%.lua$") ~= nil
end

---Jump the current or matching window to `file` at 1-indexed `lnum`.
---@param file string
---@param lnum integer
local function jump_to_location(file, lnum)
  local target_path = normalize_abs(file)
  local target_win = nil

  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    local name = vim.api.nvim_buf_get_name(buf)
    if name ~= "" and normalize_abs(name) == target_path then
      target_win = win
      break
    end
  end

  if target_win then
    vim.api.nvim_set_current_win(target_win)
  else
    vim.cmd.edit(vim.fn.fnameescape(target_path))
  end

  local cur_buf = vim.api.nvim_get_current_buf()
  local line_count = math.max(1, vim.api.nvim_buf_line_count(cur_buf))
  local clamped_lnum = math.min(math.max(1, tonumber(lnum) or 1), line_count)
  pcall(vim.api.nvim_win_set_cursor, 0, { clamped_lnum, 0 })
  if #vim.api.nvim_list_uis() > 0 then
    pcall(vim.cmd, "normal! zz")
  end
end

---Read a file asynchronously via vim.uv and populate a scratch buffer on completion.
---@param path string
---@param bufnr integer
local function load_file_into_scratch_buf_async(path, bufnr)
  vim.uv.fs_open(path, "r", 438, function(open_err, fd)
    if open_err or not fd then
      vim.schedule(function()
        if vim.api.nvim_buf_is_valid(bufnr) then
          vim.bo[bufnr].modifiable = true
          vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "Failed to read log: " .. tostring(open_err) })
          vim.bo[bufnr].modifiable = false
        end
      end)
      return
    end

    vim.uv.fs_fstat(fd, function(stat_err, stat)
      if stat_err or not stat or stat.type ~= "file" then
        vim.uv.fs_close(fd, function()
          vim.schedule(function()
            if vim.api.nvim_buf_is_valid(bufnr) then
              vim.bo[bufnr].modifiable = true
              vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "Log path is not a regular file: " .. path })
              vim.bo[bufnr].modifiable = false
            end
          end)
        end)
        return
      end

      local chunks = {}
      local offset = 0
      local total = stat.size

      local function finish_read()
        vim.uv.fs_close(fd, function()
          local content = table.concat(chunks)
          vim.schedule(function()
            if not vim.api.nvim_buf_is_valid(bufnr) then
              return
            end
            local lines = content == "" and { "(empty log)" }
              or vim.split(content:gsub("\r\n", "\n"):gsub("\n$", ""), "\n", { plain = true })
            vim.bo[bufnr].modifiable = true
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
            vim.bo[bufnr].modifiable = false
            for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
              if vim.api.nvim_win_get_buf(win) == bufnr then
                pcall(vim.api.nvim_win_set_cursor, win, { #lines, 0 })
              end
            end
          end)
        end)
      end

      local function read_next()
        local to_read = math.min(65536, total - offset)
        if to_read <= 0 then
          finish_read()
          return
        end
        vim.uv.fs_read(fd, to_read, offset, function(read_err, chunk)
          if read_err or not chunk or #chunk == 0 then
            finish_read()
            return
          end
          table.insert(chunks, chunk)
          offset = offset + #chunk
          read_next()
        end)
      end

      read_next()
    end)
  end)
end

---Open the document outline picker for sections, frames, and labels.
---@param bufnr integer | nil
---@return NuxifierOutlineItem[]
function M.outline(bufnr)
  local cfg = config.get()
  local explicit_buf = bufnr ~= nil and bufnr ~= 0
  local target_buf = explicit_buf and bufnr or vim.api.nvim_get_current_buf()

  local project, err = root.detect(target_buf, cfg)
  if not project then
    local hash = resolve_tracked_hash(target_buf, explicit_buf, cfg)
    if hash and project_meta[hash] then
      project = project_meta[hash]
    end
  end

  if not project then
    vim.notify("nuxifier: " .. tostring(err or "no LaTeX project found"), vim.log.levels.ERROR)
    return {}
  end

  local items = parser.extract_outline(project)
  if #items == 0 then
    vim.notify("nuxifier: no outline entries found", vim.log.levels.INFO)
    return {}
  end

  local norm_root = normalize_abs(project.root_dir)
  local root_prefix = norm_root == "/" and "/" or (norm_root .. "/")

  ---@param item NuxifierOutlineItem
  ---@return string
  local function format_item(item)
    local rel = item.file
    if vim.startswith(rel, root_prefix) then
      rel = rel:sub(#root_prefix + 1)
    end
    return string.format("[%s] %s (%s:%d)", item.kind, item.text, rel, item.lnum)
  end

  if #vim.api.nvim_list_uis() > 0 or not is_default_ui_select() then
    vim.ui.select(items, {
      prompt = "Nuxifier Outline:",
      format_item = format_item,
    }, function(choice)
      if choice then
        jump_to_location(choice.file, choice.lnum)
      end
    end)
  else
    local qf_items = {}
    for _, item in ipairs(items) do
      table.insert(qf_items, {
        filename = item.file,
        lnum = item.lnum,
        col = 1,
        text = string.format("[%s] %s", item.kind, item.text),
      })
    end
    vim.fn.setqflist({}, "r", { title = "Nuxifier Outline", items = qf_items })
    pcall(vim.cmd, "copen")
  end

  return items
end

---Open the latest TeX build log and parsed diagnostics.
---@param bufnr integer | nil
---@return { kind: "quickfix" | "log_buffer" | "empty", items: NuxifierDiagnosticItem[], qf_items: table[], log_path: string | nil, bufnr: integer | nil } | nil
function M.open_log(bufnr)
  local cfg = config.get()
  local explicit_buf = bufnr ~= nil and bufnr ~= 0
  local target_buf = explicit_buf and bufnr or vim.api.nvim_get_current_buf()

  sync_from_compiler()
  local hash = resolve_tracked_hash(target_buf, explicit_buf, cfg)
  local project = hash and project_meta[hash] or nil
  local err = nil
  if not project then
    project, err = root.detect(target_buf, cfg)
  end

  if not project then
    vim.notify("nuxifier: " .. tostring(err or "no LaTeX project found"), vim.log.levels.WARN)
    return nil
  end

  local proj_hash = project.project_hash
  local snap = compiler.get_state(proj_hash)
  if snap and snap.project then
    apply_compiler_snapshot(snap.project, snap)
  end

  local items = vim.deepcopy(project_diagnostics[proj_hash] or {})
  local log_path = project_log_path[proj_hash]
  if not log_path then
    local base_root = shadow.resolve_base_dir(cfg)
    local candidate = vim.fs.joinpath(base_root, proj_hash, "build", project.jobname .. ".log")
    local st = vim.uv.fs_stat(candidate)
    if st and st.type == "file" then
      log_path = candidate
    end
  end

  local ordered = {}
  for idx, item in ipairs(items) do
    table.insert(ordered, { idx = idx, item = item })
  end
  table.sort(ordered, function(a, b)
    local sa = a.item.severity or vim.diagnostic.severity.INFO
    local sb = b.item.severity or vim.diagnostic.severity.INFO
    if sa ~= sb then
      return sa < sb
    end
    return a.idx < b.idx
  end)

  local qf_items = {}
  for _, entry in ipairs(ordered) do
    local item = entry.item
    local qtype = "I"
    if item.severity == vim.diagnostic.severity.ERROR then
      qtype = "E"
    elseif item.severity == vim.diagnostic.severity.WARN then
      qtype = "W"
    end
    table.insert(qf_items, {
      filename = item.file,
      lnum = math.max(1, (item.lnum or 0) + 1),
      col = math.max(1, (item.col or 0) + 1),
      type = qtype,
      text = string.format("[%s] %s", item.source or "nuxifier", item.message or ""),
    })
  end

  vim.fn.setqflist({}, "r", { title = "Nuxifier Log", items = qf_items })

  if #qf_items > 0 then
    pcall(vim.cmd, "copen")
    return {
      kind = "quickfix",
      items = items,
      qf_items = qf_items,
      log_path = log_path,
      bufnr = nil,
    }
  end

  if log_path and vim.uv.fs_stat(log_path) ~= nil then
    local log_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[log_buf].buftype = "nofile"
    vim.bo[log_buf].bufhidden = "wipe"
    vim.bo[log_buf].swapfile = false
    vim.bo[log_buf].filetype = "nuxifierlog"
    vim.api.nvim_buf_set_lines(log_buf, 0, -1, false, { "Loading " .. log_path .. "..." })
    vim.bo[log_buf].modifiable = false

    local reuse_win = nil
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local wb = vim.api.nvim_win_get_buf(win)
      if vim.api.nvim_buf_is_valid(wb) and vim.bo[wb].filetype == "nuxifierlog" then
        reuse_win = win
        break
      end
    end
    if reuse_win then
      vim.api.nvim_set_current_win(reuse_win)
      vim.api.nvim_win_set_buf(reuse_win, log_buf)
    else
      vim.cmd("botright split")
      vim.api.nvim_win_set_buf(0, log_buf)
    end
    load_file_into_scratch_buf_async(log_path, log_buf)

    return {
      kind = "log_buffer",
      items = items,
      qf_items = qf_items,
      log_path = log_path,
      bufnr = log_buf,
    }
  end

  vim.notify("nuxifier: no build diagnostics or log file available yet", vim.log.levels.INFO)
  return {
    kind = "empty",
    items = items,
    qf_items = qf_items,
    log_path = nil,
    bufnr = nil,
  }
end

---Enable live inline math formula previews.
---@param bufnr integer | nil
---@return boolean enabled
function M.math_preview_start(bufnr)
  local enabled = math_preview.start(bufnr)
  vim.notify("nuxifier: math preview enabled", vim.log.levels.INFO)
  return enabled
end

---Disable live inline math formula previews.
---@return boolean enabled
function M.math_preview_stop()
  local enabled = math_preview.stop()
  vim.notify("nuxifier: math preview disabled", vim.log.levels.INFO)
  return enabled
end

---Toggle live inline math formula previews on or off.
---@param bufnr integer | nil
---@return boolean enabled
function M.math_preview_toggle(bufnr)
  local enabled = math_preview.toggle(bufnr)
  vim.notify("nuxifier: math preview " .. (enabled and "enabled" or "disabled"), vim.log.levels.INFO)
  return enabled
end

---Toggle persistent `latex -ipc` terminal draft paragraph preview on or off.
---@return boolean enabled
function M.toggle_draft_preview()
  local enabled = draft_ipc.toggle()
  vim.notify("nuxifier: draft preview " .. (enabled and "enabled" or "disabled"), vim.log.levels.INFO)
  return enabled
end

return M
