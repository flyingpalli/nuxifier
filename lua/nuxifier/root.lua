---Project root and TeX engine detection.
---See DESIGN.md (Engine Detection, Module Boundaries) and TASKS.md (Slice 1).

---@alias NuxifierResolvedEngine "pdflatex" | "lualatex" | "xelatex"

---@class NuxifierMagicComments
---@field root string | nil
---@field program string | nil

---@class NuxifierProject
---@field root_dir string Absolute path to the project root directory.
---@field main_tex string Absolute path to the entrypoint .tex file.
---@field jobname string Base filename of main_tex without extension.
---@field engine NuxifierResolvedEngine Resolved TeX engine.
---@field project_hash string Deterministic SHA-256 prefix identifying this project.

local M = {}

---Parse leading `% !TEX root` and `% !TEX program` directives from file lines.
---@param lines string[]
---@return NuxifierMagicComments
function M.parse_magic_comments(lines)
  local _ = lines
  error("nuxifier.root.parse_magic_comments: not implemented yet (see TASKS.md Slice 1)")
end

---Resolve the TeX engine from config override, magic comments, or package heuristics.
---@param main_tex string
---@param lines string[] | nil
---@param cfg NuxifierConfig | nil
---@return NuxifierResolvedEngine
function M.detect_engine(main_tex, lines, cfg)
  local _, _, _ = main_tex, lines, cfg
  error("nuxifier.root.detect_engine: not implemented yet (see TASKS.md Slice 1)")
end

---Compute a stable short hash for a (root_dir, main_tex) pair.
---@param root_dir string
---@param main_tex string
---@return string
function M.hash_project(root_dir, main_tex)
  local _, _ = root_dir, main_tex
  error("nuxifier.root.hash_project: not implemented yet (see TASKS.md Slice 1)")
end

---Detect the project root, main .tex file, and engine for a buffer.
---@param bufnr integer | nil
---@param cfg NuxifierConfig | nil
---@return NuxifierProject | nil project
---@return string | nil err
function M.detect(bufnr, cfg)
  local _, _ = bufnr, cfg
  error("nuxifier.root.detect: not implemented yet (see TASKS.md Slice 1)")
end

return M
