---Public entrypoint and statusline API for nuxifier.nvim.
---See DESIGN.md (Module Boundaries, Public Commands) and TASKS.md (Slice 2, Slice 7).

local config = require("nuxifier.config")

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
  local _ = bufnr
  local cfg = config.get()
  return vim.deepcopy(project_status.default or default_status(cfg))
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
function M.full_build(bufnr)
  local _ = bufnr
  vim.notify("nuxifier: full_build() is not implemented yet (see TASKS.md Slice 2)", vim.log.levels.WARN)
end

---Clear any cached/poisoned preamble state and rebuild the .fmt file.
---@param bufnr integer | nil
function M.rebuild_preamble(bufnr)
  local _ = bufnr
  vim.notify("nuxifier: rebuild_preamble() is not implemented yet (see TASKS.md Slice 3)", vim.log.levels.WARN)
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
