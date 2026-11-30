---Partial-document fast path for enclosing sections, chapters, and Beamer frames.
---See DESIGN.md (Partial-Document Fast Path) and TASKS.md (Slice 5).

---@alias NuxifierUnitKind "frame" | "subsection" | "section" | "chapter"

---@class NuxifierPartialSlice
---@field kind NuxifierUnitKind
---@field title string | nil
---@field start_line integer 1-indexed start line in the real source file.
---@field end_line integer 1-indexed end line in the real source file.
---@field source_file string Absolute path to the real source file.
---@field lines string[] Extracted source lines for the unit.

---@class NuxifierPartialDocument
---@field slice NuxifierPartialSlice
---@field lines string[] Complete synthetic TeX source lines ready for shadow compilation.
---@field line_offset integer Signed offset satisfying real_line = partial_line - line_offset.

---@class NuxifierPartialBuildOpts
---@field main_aux_path string | nil Optional path to main.aux for read-only label/citation import.
---@field use_nofiles boolean | nil Default true so partial runs do not overwrite main .aux files.
---@field padded_preamble boolean | nil True when lines are compiled against a precompiled .fmt.

local M = {}

---Find the smallest enclosing structural LaTeX unit around cursor_line.
---@param lines string[]
---@param cursor_line integer 1-indexed cursor line.
---@param source_file string
---@param granularity NuxifierPartialGranularity | nil
---@return NuxifierPartialSlice | nil
function M.find_enclosing_unit(lines, cursor_line, source_file, granularity)
  local _, _, _, _ = lines, cursor_line, source_file, granularity
  error("nuxifier.partial.find_enclosing_unit: not implemented yet (see TASKS.md Slice 5)")
end

---Wrap an extracted slice in a self-contained partial document and compute its line offset.
---@param preamble_lines string[]
---@param slice NuxifierPartialSlice
---@param opts NuxifierPartialBuildOpts | nil
---@return NuxifierPartialDocument
function M.build_document(preamble_lines, slice, opts)
  local _, _, _ = preamble_lines, slice, opts
  error("nuxifier.partial.build_document: not implemented yet (see TASKS.md Slice 5)")
end

return M
