---Zathura PDF viewer adapter using D-Bus and SyncTeX CLI flags.
---See DESIGN.md (Viewer Adapter Interface, SyncTeX Path Translation) and TASKS.md (Slice 6).

---@type NuxifierViewerAdapter
local M = {
  name = "zathura",
}

---Detect whether gdbus or dbus-send is available according to config.
---@param preference NuxifierDbusTool | nil
---@return "gdbus" | "dbus-send" | nil
function M.detect_dbus_tool(preference)
  local _ = preference
  error("nuxifier.viewer.zathura.detect_dbus_tool: not implemented yet (see TASKS.md Slice 6)")
end

---Check whether the zathura binary is installed and executable.
---@return boolean ok
---@return string | nil err
function M.is_available()
  if vim.fn.executable("zathura") == 1 then
    return true, nil
  end
  return false, "zathura binary not found in PATH"
end

---Launch Zathura for pdf_path with optional inverse-search command wiring.
---@param pdf_path string
---@param opts NuxifierViewerOpenOpts | nil
---@return boolean ok
---@return string | nil err
function M.open(pdf_path, opts)
  local _, _ = pdf_path, opts
  error("nuxifier.viewer.zathura.open: not implemented yet (see TASKS.md Slice 6)")
end

---Check asynchronously via D-Bus whether a Zathura instance already holds pdf_path.
---@param pdf_path string
---@param on_result fun(running: boolean)
function M.is_running(pdf_path, on_result)
  local _, _ = pdf_path, on_result
  error("nuxifier.viewer.zathura.is_running: not implemented yet (see TASKS.md Slice 6)")
end

---Trigger a reload if needed (Zathura auto-reloads on atomic file replacement).
---@param pdf_path string
---@return boolean ok
---@return string | nil err
function M.reload(pdf_path)
  local _ = pdf_path
  error("nuxifier.viewer.zathura.reload: not implemented yet (see TASKS.md Slice 6)")
end

---Jump Zathura to the given TeX source location via SyncTeX forward search.
---@param pdf_path string
---@param tex_file string
---@param line integer
---@param col integer
---@return boolean ok
---@return string | nil err
function M.forward_sync(pdf_path, tex_file, line, col)
  local _, _, _, _ = pdf_path, tex_file, line, col
  error("nuxifier.viewer.zathura.forward_sync: not implemented yet (see TASKS.md Slice 6)")
end

---Close the Zathura instance viewing pdf_path via D-Bus or tracked PID.
---@param pdf_path string
---@return boolean ok
---@return string | nil err
function M.close(pdf_path)
  local _ = pdf_path
  error("nuxifier.viewer.zathura.close: not implemented yet (see TASKS.md Slice 6)")
end

return M
