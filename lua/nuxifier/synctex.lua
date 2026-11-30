---SyncTeX forward and inverse search with shadow-to-real path translation.
---See DESIGN.md (SyncTeX Path Translation) and TASKS.md (Slice 6).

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

local M = {}

---Map a real source location to the corresponding path and line recorded in .synctex.gz.
---@param ws NuxifierWorkspace
---@param loc NuxifierSyncLocation
---@param build_meta NuxifierSyncMeta | nil
---@return NuxifierSyncLocation
function M.to_shadow_location(ws, loc, build_meta)
  local _, _, _ = ws, loc, build_meta
  error("nuxifier.synctex.to_shadow_location: not implemented yet (see TASKS.md Slice 6)")
end

---Map a shadow path and line reported by a viewer back to the real project file and line.
---@param ws NuxifierWorkspace
---@param loc NuxifierSyncLocation
---@param build_meta NuxifierSyncMeta | nil
---@return NuxifierSyncLocation
function M.to_real_location(ws, loc, build_meta)
  local _, _, _ = ws, loc, build_meta
  error("nuxifier.synctex.to_real_location: not implemented yet (see TASKS.md Slice 6)")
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
  local _, _, _, _, _, _ = project, ws, bufnr, line, col, build_meta
  error("nuxifier.synctex.forward_search: not implemented yet (see TASKS.md Slice 6)")
end

---Handle an inverse-search callback from a PDF viewer and jump Neovim to the real buffer.
---@param file string Path reported by the PDF viewer.
---@param line integer 1-indexed line number.
---@param col integer | nil Optional 1-indexed column number.
---@return boolean ok
---@return string | nil err
function M.inverse_search(file, line, col)
  local _, _, _ = file, line, col
  error("nuxifier.synctex.inverse_search: not implemented yet (see TASKS.md Slice 6)")
end

---Build the viewer inverse-search command template targeting this Neovim RPC server.
---@param servername string | nil Defaults to vim.v.servername.
---@return string | nil cmd
function M.editor_command(servername)
  local _ = servername
  error("nuxifier.synctex.editor_command: not implemented yet (see TASKS.md Slice 6)")
end

return M
