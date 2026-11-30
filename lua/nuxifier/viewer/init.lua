---Viewer adapter registry for PDF preview backends (Zathura primary, extensible to Sioyek and MuPDF).
---See DESIGN.md (Viewer Adapter Interface) and TASKS.md (Slice 6).

---@class NuxifierViewerOpenOpts
---@field focus boolean | nil
---@field editor_cmd string | nil Inverse-search command template.
---@field extra_args string[] | nil

---@class NuxifierViewerAdapter
---@field name string
---@field is_available fun(): boolean, string | nil
---@field open fun(pdf_path: string, opts?: NuxifierViewerOpenOpts): boolean, string | nil
---@field is_running fun(pdf_path: string, on_result: fun(running: boolean)): nil
---@field reload fun(pdf_path: string): boolean, string | nil
---@field forward_sync fun(pdf_path: string, tex_file: string, line: integer, col: integer): boolean, string | nil
---@field close fun(pdf_path: string): boolean, string | nil

local M = {}

---@type table<string, NuxifierViewerAdapter>
local registry = {}

---Register a viewer adapter under the given name.
---@param name string
---@param adapter NuxifierViewerAdapter
function M.register(name, adapter)
  registry[name] = adapter
end

---Return the adapter for the configured or specified viewer name.
---@param name NuxifierViewerName | string | nil
---@return NuxifierViewerAdapter | nil adapter
---@return string | nil err
function M.get(name)
  local _ = name
  error("nuxifier.viewer.get: not implemented yet (see TASKS.md Slice 6)")
end

---List registered viewer adapter names.
---@return string[]
function M.list()
  local names = { "zathura" }
  for name in pairs(registry) do
    if name ~= "zathura" then
      table.insert(names, name)
    end
  end
  table.sort(names)
  return names
end

return M
