---Single-flight async LaTeX compiler queue, process-group cleanup, and atomic PDF staging.
---See DESIGN.md (Single-Flight Job Queue, Atomic PDF Staging) and TASKS.md (Slice 2).

---@class NuxifierBuildRequest
---@field mode "full" | "partial"
---@field rebuild_preamble boolean | nil
---@field sync_to_root boolean | nil
---@field bufnr integer | nil
---@field cursor_line integer | nil
---@field trigger "edit" | "save" | "manual"

---@class NuxifierBuildResult
---@field ok boolean
---@field mode "full" | "partial"
---@field engine NuxifierResolvedEngine
---@field used_fmt boolean
---@field pdf_updated boolean
---@field live_pdf string | nil
---@field live_synctex string | nil
---@field log_path string | nil
---@field duration_ms number
---@field exit_code integer
---@field cancelled boolean
---@field line_offset integer
---@field source_override string | nil

local M = {}

---Schedule a debounced single-flight build for a project, coalescing rapid triggers.
---@param project NuxifierProject
---@param req NuxifierBuildRequest
---@param on_done fun(result: NuxifierBuildResult) | nil
function M.schedule(project, req, on_done)
  local _, _, _ = project, req, on_done
  error("nuxifier.compiler.schedule: not implemented yet (see TASKS.md Slice 2)")
end

---Start a build immediately without debounce (cancelling stale draft runs if active).
---@param project NuxifierProject
---@param req NuxifierBuildRequest
---@param on_done fun(result: NuxifierBuildResult) | nil
function M.run_now(project, req, on_done)
  local _, _, _ = project, req, on_done
  error("nuxifier.compiler.run_now: not implemented yet (see TASKS.md Slice 2)")
end

---Terminate any running compiler process group and clear pending timers for a project.
---@param project_hash string
---@return boolean cancelled
function M.cancel(project_hash)
  local _ = project_hash
  error("nuxifier.compiler.cancel: not implemented yet (see TASKS.md Slice 2)")
end

---Cancel all active builds across all projects (intended for VimLeavePre).
function M.cancel_all()
  error("nuxifier.compiler.cancel_all: not implemented yet (see TASKS.md Slice 2)")
end

---Validate build_pdf and atomically swap it into live_pdf (and optionally root_pdf).
---@param build_pdf string
---@param live_pdf string
---@param root_pdf string | nil
---@return boolean ok
---@return string | nil err
function M.stage_and_swap_pdf(build_pdf, live_pdf, root_pdf)
  local _, _, _ = build_pdf, live_pdf, root_pdf
  error("nuxifier.compiler.stage_and_swap_pdf: not implemented yet (see TASKS.md Slice 2)")
end

---Return internal queue state for a project (used by status() and tests).
---@param project_hash string
---@return table | nil
function M.get_state(project_hash)
  local _ = project_hash
  error("nuxifier.compiler.get_state: not implemented yet (see TASKS.md Slice 2)")
end

return M
