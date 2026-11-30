---Public entrypoint and statusline API for nuxifier.nvim.
---See DESIGN.md (Module Boundaries, Public Commands) and TASKS.md (Slice 2, Slice 7).

local compiler = require("nuxifier.compiler")
local config = require("nuxifier.config")
local preamble = require("nuxifier.preamble")
local root = require("nuxifier.root")
local shadow = require("nuxifier.shadow")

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

local M = {}

---@type table<string, NuxifierStatus>
local project_status = {}

---@type table<string, NuxifierProject>
local project_meta = {}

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
  if not st then
    st = default_status(resolved_cfg)
    project_status[hash] = st
  end
  st.engine = project.engine
  st.root = project.root_dir
  project_meta[hash] = vim.deepcopy(project)
  return st
end

---Apply a compiler state snapshot onto a project's NuxifierStatus record.
---@param project NuxifierProject
---@param snap table
local function apply_compiler_snapshot(project, snap)
  local cfg = config.get()
  local st = ensure_project_status(project, cfg)
  st.state = snap.state or "idle"
  st.mode = snap.mode or st.mode
  st.engine = snap.engine or project.engine
  st.root = snap.root or project.root_dir
  if snap.preamble_cached ~= nil then
    st.preamble_cached = snap.preamble_cached == true
  end
  if snap.preamble_poisoned ~= nil then
    st.preamble_poisoned = snap.preamble_poisoned == true
  end
  st.last_duration_ms = snap.last_duration_ms
  st.partial_enabled = cfg.partial.enabled
end

---Sync any states tracked by compiler.lua into local status tables.
local function sync_from_compiler()
  for _, snap in pairs(compiler.list_states()) do
    if snap.project then
      apply_compiler_snapshot(snap.project, snap)
    end
  end
end

compiler.set_state_listener(function(project, snap)
  if not project or not snap then
    project_status = {}
    project_meta = {}
    return
  end
  apply_compiler_snapshot(project, snap)
end)

---Resolve the tracked project_hash matching `bufnr`, if any.
---@param target_buf integer
---@param explicit_buf boolean
---@param cfg NuxifierConfig
---@return string | nil
local function resolve_tracked_hash(target_buf, explicit_buf, cfg)
  if not vim.api.nvim_buf_is_valid(target_buf) then
    return nil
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
  return config.setup(opts)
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
  end

  local st = project_status[hash] or default_status(cfg)
  return vim.deepcopy(st)
end

---Start live LaTeX compilation for the given or current buffer.
---@param bufnr integer | nil
function M.start(bufnr)
  local _ = bufnr
  vim.notify("nuxifier: start() is not implemented yet (see TASKS.md Slice 7)", vim.log.levels.WARN)
end

---Stop live LaTeX compilation and cancel active jobs for the current project.
---@param bufnr integer | nil
function M.stop(bufnr)
  local _ = bufnr
  vim.notify("nuxifier: stop() is not implemented yet (see TASKS.md Slice 7)", vim.log.levels.WARN)
end

---Toggle live LaTeX compilation for the given or current buffer.
---@param bufnr integer | nil
function M.toggle(bufnr)
  local _ = bufnr
  vim.notify("nuxifier: toggle() is not implemented yet (see TASKS.md Slice 7)", vim.log.levels.WARN)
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
  return true, nil
end

---Toggle partial-document fast compilation for the current project.
---@param bufnr integer | nil
function M.toggle_partial(bufnr)
  local _ = bufnr
  vim.notify("nuxifier: toggle_partial() is not implemented yet (see TASKS.md Slice 5)", vim.log.levels.WARN)
end

---Perform SyncTeX forward search from the current cursor position.
---@param bufnr integer | nil
function M.forward_sync(bufnr)
  local _ = bufnr
  vim.notify("nuxifier: forward_sync() is not implemented yet (see TASKS.md Slice 6)", vim.log.levels.WARN)
end

---Open the document outline picker for sections, frames, and labels.
---@param bufnr integer | nil
function M.outline(bufnr)
  local _ = bufnr
  vim.notify("nuxifier: outline() is not implemented yet (see TASKS.md Slice 4)", vim.log.levels.WARN)
end

---Open the latest TeX build log and parsed diagnostics.
---@param bufnr integer | nil
function M.open_log(bufnr)
  local _ = bufnr
  vim.notify("nuxifier: open_log() is not implemented yet (see TASKS.md Slice 4)", vim.log.levels.WARN)
end

return M
