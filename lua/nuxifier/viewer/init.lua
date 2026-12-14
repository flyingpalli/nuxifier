---Viewer adapter registry for PDF preview backends (Zathura primary, extensible to Sioyek and MuPDF).

local config = require("nuxifier.config")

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

local REQUIRED_METHODS = {
  "is_available",
  "open",
  "is_running",
  "reload",
  "forward_sync",
  "close",
}

---@type table<string, NuxifierViewerAdapter>
local registry = {}

---@type NuxifierViewerAdapter
local noop_adapter = {
  name = "none",
  is_available = function()
    return true, nil
  end,
  open = function(_pdf_path, _opts)
    return true, nil
  end,
  is_running = function(_pdf_path, on_result)
    if type(on_result) == "function" then
      on_result(false)
    end
  end,
  reload = function(_pdf_path)
    return true, nil
  end,
  forward_sync = function(_pdf_path, _tex_file, _line, _col)
    return true, nil
  end,
  close = function(_pdf_path)
    return true, nil
  end,
}

---Register a viewer adapter under the given name.
---@param name string
---@param adapter NuxifierViewerAdapter
function M.register(name, adapter)
  if type(name) ~= "string" or name == "" then
    error("nuxifier.viewer.register: name must be a non-empty string", 2)
  end
  if type(adapter) ~= "table" then
    error("nuxifier.viewer.register: adapter must be a table", 2)
  end
  for _, method_name in ipairs(REQUIRED_METHODS) do
    if type(adapter[method_name]) ~= "function" then
      error(
        string.format("nuxifier.viewer.register: adapter %q is missing method %q", name, method_name),
        2
      )
    end
  end

  registry[name] = adapter
end

---Remove a previously registered custom adapter.
---@param name string
function M.unregister(name)
  if type(name) == "string" then
    registry[name] = nil
  end
end

---Check whether an adapter name has an explicit entry in the custom registry.
---@param name string | nil
---@return boolean
function M.is_registered(name)
  return type(name) == "string" and registry[name] ~= nil
end

---Clear all custom registered adapters (intended for tests).
function M.reset()
  registry = {}
end

---Return the adapter for the configured or specified viewer name.
---@param name NuxifierViewerName | string | nil
---@return NuxifierViewerAdapter | nil adapter
---@return string | nil err
function M.get(name)
  local target = name
  if target == nil then
    target = config.get().viewer.name
  end

  if type(target) ~= "string" or target == "" then
    return nil, "nuxifier.viewer.get: invalid viewer name"
  end

  if registry[target] then
    return registry[target], nil
  end

  if target == "none" then
    return noop_adapter, nil
  end

  if target == "zathura" then
    return require("nuxifier.viewer.zathura"), nil
  end

  if target == "sioyek" then
    return require("nuxifier.viewer.sioyek"), nil
  end

  return nil, "nuxifier.viewer.get: unknown PDF viewer adapter: " .. target
end

---List registered viewer adapter names.
---@return string[]
function M.list()
  local seen = {
    none = true,
    sioyek = true,
    zathura = true,
  }
  local names = { "none", "sioyek", "zathura" }
  for name in pairs(registry) do
    if not seen[name] then
      seen[name] = true
      table.insert(names, name)
    end
  end
  table.sort(names)
  return names
end

return M
