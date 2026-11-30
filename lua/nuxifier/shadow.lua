---RAM-backed shadow workspace and kpathsea environment builder.
---See DESIGN.md (Shadow Workspace Layout) and TASKS.md (Slice 1).

---@class NuxifierWorkspace
---@field project_hash string
---@field root_dir string Real project root directory.
---@field base_dir string Shadow root directory for this project.
---@field src_dir string Mirrored directory for unsaved buffers and synthetic entrypoints.
---@field build_dir string TeX -output-directory for aux, log, bcf, bbl, and staging pdf.
---@field fmt_dir string Cache directory for precompiled .fmt files.
---@field live_dir string Atomic preview directory read by the PDF viewer.
---@field using_shm boolean True when base_dir resides under /dev/shm.
---@field shadowed_files table<string, string> Map of real absolute path to shadow absolute path.

local M = {}

---Choose /dev/shm or the fallback cache directory based on availability and free space.
---@param cfg NuxifierConfig
---@return string base_root
---@return boolean using_shm
function M.resolve_base_dir(cfg)
  local _ = cfg
  error("nuxifier.shadow.resolve_base_dir: not implemented yet (see TASKS.md Slice 1)")
end

---Create or reuse the shadow directory tree for a project.
---@param project NuxifierProject
---@param cfg NuxifierConfig | nil
---@return NuxifierWorkspace | nil ws
---@return string | nil err
function M.ensure(project, cfg)
  local _, _ = project, cfg
  error("nuxifier.shadow.ensure: not implemented yet (see TASKS.md Slice 1)")
end

---Flush unsaved Neovim buffers belonging to the project into ws.src_dir.
---@param ws NuxifierWorkspace
---@param bufnrs integer[] | nil
---@return table<string, string> shadowed_files
---@return string | nil err
function M.sync_buffers(ws, bufnrs)
  local _, _ = ws, bufnrs
  error("nuxifier.shadow.sync_buffers: not implemented yet (see TASKS.md Slice 1)")
end

---Write a synthetic TeX entrypoint inside ws.src_dir (for stripped preamble or partial builds).
---@param ws NuxifierWorkspace
---@param relpath string Relative path within ws.src_dir.
---@param lines string[]
---@return string | nil written_path
---@return string | nil err
function M.write_entrypoint(ws, relpath, lines)
  local _, _, _ = ws, relpath, lines
  error("nuxifier.shadow.write_entrypoint: not implemented yet (see TASKS.md Slice 1)")
end

---Construct TEXINPUTS, BIBINPUTS, and BSTINPUTS for shadow-over-project resolution.
---@param ws NuxifierWorkspace
---@return table<string, string> env
function M.build_env(ws)
  local _ = ws
  error("nuxifier.shadow.build_env: not implemented yet (see TASKS.md Slice 1)")
end

---Ensure matching subdirectories exist under ws.build_dir for \include targets.
---@param ws NuxifierWorkspace
---@param relpaths string[]
---@return boolean ok
---@return string | nil err
function M.ensure_include_dirs(ws, relpaths)
  local _, _ = ws, relpaths
  error("nuxifier.shadow.ensure_include_dirs: not implemented yet (see TASKS.md Slice 1)")
end

---Remove transient files (and optionally cached .fmt files) from the shadow workspace.
---@param ws NuxifierWorkspace
---@param remove_fmt boolean | nil
---@return boolean ok
---@return string | nil err
function M.cleanup(ws, remove_fmt)
  local _, _ = ws, remove_fmt
  error("nuxifier.shadow.cleanup: not implemented yet (see TASKS.md Slice 1)")
end

return M
