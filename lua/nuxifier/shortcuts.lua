---Optional Texifier-style buffer-local editing shortcuts with VimTeX coexistence guards.
---See DESIGN.md (Public Commands and Optional Keymaps) and TASKS.md (Slice 7).

local M = {}

---Return whether VimTeX is loaded in the current Neovim session.
---@return boolean
function M.is_vimtex_loaded()
  return vim.g.loaded_vimtex ~= nil
end

---Return the default shortcut definitions table.
---@return table<string, table>
function M.default_mappings()
  error("nuxifier.shortcuts.default_mappings: not implemented yet (see TASKS.md Slice 7)")
end

---Attach buffer-local keymaps for bufnr when enabled and safe alongside VimTeX.
---@param bufnr integer
---@param cfg NuxifierConfig | nil
---@return boolean attached
function M.attach(bufnr, cfg)
  local _, _ = bufnr, cfg
  error("nuxifier.shortcuts.attach: not implemented yet (see TASKS.md Slice 7)")
end

---Remove nuxifier buffer-local keymaps from bufnr.
---@param bufnr integer
function M.detach(bufnr)
  local _ = bufnr
  error("nuxifier.shortcuts.detach: not implemented yet (see TASKS.md Slice 7)")
end

return M
