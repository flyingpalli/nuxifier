---Async TeX log parser, vim.diagnostic publisher, and document outline extractor.
---See DESIGN.md (Async TeX Log Parsing) and TASKS.md (Slice 4).

---@class NuxifierDiagnosticItem
---@field file string Real absolute path to the affected source file.
---@field lnum integer 0-indexed line number for vim.diagnostic.
---@field col integer 0-indexed column number for vim.diagnostic.
---@field severity integer vim.diagnostic.severity value.
---@field message string Human-readable diagnostic message.
---@field source string Diagnostic source name ("nuxifier", "biber", or "bibtex").

---@class NuxifierOutlineItem
---@field kind "chapter" | "section" | "subsection" | "subsubsection" | "frame" | "label"
---@field text string Heading title or label name.
---@field file string Absolute path to the source file.
---@field lnum integer 1-indexed line number.

---@class NuxifierDiagnosticCounts
---@field errors integer
---@field warnings integer

local M = {}

local diagnostic_ns = nil

---Return the dedicated vim.diagnostic namespace for nuxifier.nvim.
---@return integer
function M.namespace()
  if not diagnostic_ns then
    diagnostic_ns = vim.api.nvim_create_namespace("nuxifier_diagnostics")
  end
  return diagnostic_ns
end

---Parse raw TeX/Biber log text into diagnostics mapped back to real project file paths.
---@param log_text string
---@param ws NuxifierWorkspace
---@param build_meta NuxifierSyncMeta | nil
---@param cfg NuxifierConfig | nil
---@return NuxifierDiagnosticItem[]
function M.parse_log_text(log_text, ws, build_meta, cfg)
  local _, _, _, _ = log_text, ws, build_meta, cfg
  error("nuxifier.parser.parse_log_text: not implemented yet (see TASKS.md Slice 4)")
end

---Read and parse a TeX .log file asynchronously without blocking the Neovim UI thread.
---@param log_path string
---@param ws NuxifierWorkspace
---@param build_meta NuxifierSyncMeta | nil
---@param cfg NuxifierConfig | nil
---@param on_done fun(items: NuxifierDiagnosticItem[], err: string | nil)
function M.parse_log_async(log_path, ws, build_meta, cfg, on_done)
  local _, _, _, _, _ = log_path, ws, build_meta, cfg, on_done
  error("nuxifier.parser.parse_log_async: not implemented yet (see TASKS.md Slice 4)")
end

---Publish parsed diagnostics to loaded buffers belonging to root_dir.
---@param items NuxifierDiagnosticItem[]
---@param root_dir string
---@return NuxifierDiagnosticCounts
function M.publish_diagnostics(items, root_dir)
  local _, _ = items, root_dir
  error("nuxifier.parser.publish_diagnostics: not implemented yet (see TASKS.md Slice 4)")
end

---Clear nuxifier diagnostics for one buffer or all buffers.
---@param bufnr integer | nil
function M.clear_diagnostics(bufnr)
  local _ = bufnr
  error("nuxifier.parser.clear_diagnostics: not implemented yet (see TASKS.md Slice 4)")
end

---Extract structural outline entries (sections, frames, labels) across the project.
---@param project NuxifierProject
---@param lines string[] | nil
---@return NuxifierOutlineItem[]
function M.extract_outline(project, lines)
  local _, _ = project, lines
  error("nuxifier.parser.extract_outline: not implemented yet (see TASKS.md Slice 4)")
end

return M
