---Preamble analysis, recursive dependency hashing, and .fmt format dumping for pdfLaTeX.
---See DESIGN.md (Preamble Precompilation Strategy) and TASKS.md (Slice 3).

---@class NuxifierPreamblePlan
---@field supported boolean True if a .fmt dump can be attempted for this document.
---@field reason string | nil Reason when supported is false (e.g. non-pdflatex engine, unsafe class).
---@field hash string | nil Deterministic SHA-256 hash of engine, dumped lines, and local dependencies.
---@field split_line integer 1-indexed line where the dynamic tail preamble or \begin{document} begins.
---@field document_line integer 1-indexed line of \begin{document}.
---@field dumped_lines string[] Lines included in the .fmt dump.
---@field tail_lines string[] Preamble lines executed dynamically on each compile.
---@field dependencies string[] Resolved local \input, \include, .sty, and .cls file paths.
---@field fmt_path string | nil Target .fmt path inside ws.fmt_dir.

---@class NuxifierFormatResult
---@field ok boolean
---@field fmt_path string | nil
---@field cached boolean
---@field duration_ms number
---@field log_path string | nil
---@field err string | nil

local M = {}

---Analyze a document preamble and compute a safe prefix-split dump plan.
---@param project NuxifierProject
---@param lines string[]
---@param cfg NuxifierConfig | nil
---@return NuxifierPreamblePlan
function M.analyze(project, lines, cfg)
  local _, _, _ = project, lines, cfg
  error("nuxifier.preamble.analyze: not implemented yet (see TASKS.md Slice 3)")
end

---Recursively collect local \input files and local .sty/.cls files referenced in the preamble.
---@param root_dir string
---@param preamble_lines string[]
---@return string[] dependencies
function M.collect_dependencies(root_dir, preamble_lines)
  local _, _ = root_dir, preamble_lines
  error("nuxifier.preamble.collect_dependencies: not implemented yet (see TASKS.md Slice 3)")
end

---Compute a cache hash from engine metadata, dumped preamble lines, and local dependency contents.
---@param engine NuxifierResolvedEngine
---@param dumped_lines string[]
---@param dependencies string[]
---@return string hash
function M.compute_hash(engine, dumped_lines, dependencies)
  local _, _, _ = engine, dumped_lines, dependencies
  error("nuxifier.preamble.compute_hash: not implemented yet (see TASKS.md Slice 3)")
end

---Produce shadow main.tex lines with lines 1..(split_line - 1) replaced by `%` padding lines.
---@param lines string[]
---@param plan NuxifierPreamblePlan
---@return string[]
function M.build_shadow_main(lines, plan)
  local _, _ = lines, plan
  error("nuxifier.preamble.build_shadow_main: not implemented yet (see TASKS.md Slice 3)")
end

---Ensure the planned .fmt file exists in ws.fmt_dir, dumping asynchronously via pdftex -ini if needed.
---@param project NuxifierProject
---@param ws NuxifierWorkspace
---@param plan NuxifierPreamblePlan
---@param cfg NuxifierConfig
---@param on_done fun(result: NuxifierFormatResult)
function M.ensure_format(project, ws, plan, cfg, on_done)
  local _, _, _, _, _ = project, ws, plan, cfg, on_done
  error("nuxifier.preamble.ensure_format: not implemented yet (see TASKS.md Slice 3)")
end

---Return whether a preamble hash has been poisoned after a dump or format-load failure.
---@param project_hash string
---@param preamble_hash string
---@return boolean
function M.is_poisoned(project_hash, preamble_hash)
  local _, _ = project_hash, preamble_hash
  error("nuxifier.preamble.is_poisoned: not implemented yet (see TASKS.md Slice 3)")
end

---Mark a preamble hash as poisoned for the current session so builds fall back safely.
---@param project_hash string
---@param preamble_hash string
---@param reason string | nil
function M.mark_poisoned(project_hash, preamble_hash, reason)
  local _, _, _ = project_hash, preamble_hash, reason
  error("nuxifier.preamble.mark_poisoned: not implemented yet (see TASKS.md Slice 3)")
end

---Clear poisoned preamble entries for a project (called by :NuxifierRebuildPreamble).
---@param project_hash string
function M.clear_poison(project_hash)
  local _ = project_hash
  error("nuxifier.preamble.clear_poison: not implemented yet (see TASKS.md Slice 3)")
end

return M
