---@alias NuxifierEngine "auto" | "pdflatex" | "lualatex" | "xelatex"
---@alias NuxifierBibTool "auto" | "biber" | "bibtex" | "none"
---@alias NuxifierPreambleMode "auto" | "mylatexformat" | "off"
---@alias NuxifierPartialGranularity "auto" | "frame" | "subsection" | "section" | "chapter"
---@alias NuxifierViewerName "zathura" | "none"
---@alias NuxifierDbusTool "auto" | "gdbus" | "dbus-send"
---@alias NuxifierLogLevel "debug" | "info" | "warn" | "error"

---@class NuxifierCompilerConfig
---@field engine NuxifierEngine
---@field extra_args string[]
---@field shell_escape boolean
---@field timeout_ms integer
---@field cancel_grace_ms integer
---@field cancel_on_edit boolean
---@field max_reruns integer
---@field bib_tool NuxifierBibTool
---@field sync_pdf_to_root boolean

---@class NuxifierPreambleConfig
---@field enabled boolean
---@field mode NuxifierPreambleMode
---@field unsafe_classes string[]
---@field unsafe_packages string[]
---@field marker string
---@field min_safe_lines integer
---@field dump_timeout_ms integer

---@class NuxifierShadowConfig
---@field prefer_shm boolean
---@field shm_dir string
---@field fallback_dir string | nil
---@field min_shm_free_mb integer
---@field cleanup_on_exit boolean

---@class NuxifierPartialConfig
---@field enabled boolean
---@field granularity NuxifierPartialGranularity
---@field full_build_on_save boolean
---@field import_main_aux boolean

---@class NuxifierZathuraConfig
---@field extra_args string[]
---@field dbus_tool NuxifierDbusTool

---@class NuxifierViewerConfig
---@field name NuxifierViewerName
---@field auto_open boolean
---@field focus_on_open boolean
---@field zathura NuxifierZathuraConfig

---@class NuxifierSynctexConfig
---@field enabled boolean
---@field auto_forward_on_build boolean
---@field inverse_search boolean

---@class NuxifierDiagnosticsConfig
---@field enabled boolean
---@field show_warnings boolean
---@field show_hbox_warnings boolean
---@field update_in_insert boolean

---@class NuxifierShortcutsConfig
---@field enabled boolean
---@field prefix string
---@field insert_math boolean
---@field mappings table<string, string | false>

---@class NuxifierCoexistenceConfig
---@field respect_vimtex boolean
---@field override_vimtex_keymaps boolean

---@class NuxifierTemplateConfig
---@field enabled boolean
---@field path string | nil
---@field filename string
---@field require_empty_dir boolean

---@class NuxifierConfig
---@field auto_start boolean
---@field compile_in_insert boolean
---@field debounce_ms integer
---@field max_debounce_ms integer
---@field log_level NuxifierLogLevel
---@field compiler NuxifierCompilerConfig
---@field preamble NuxifierPreambleConfig
---@field shadow NuxifierShadowConfig
---@field partial NuxifierPartialConfig
---@field viewer NuxifierViewerConfig
---@field synctex NuxifierSynctexConfig
---@field diagnostics NuxifierDiagnosticsConfig
---@field shortcuts NuxifierShortcutsConfig
---@field coexistence NuxifierCoexistenceConfig
---@field template NuxifierTemplateConfig

local M = {}

---@type NuxifierConfig
M.defaults = {
  auto_start = false,
  compile_in_insert = false,
  debounce_ms = 100,
  max_debounce_ms = 250,
  log_level = "warn",
  compiler = {
    engine = "auto",
    extra_args = {
      "-synctex=1",
      "-interaction=nonstopmode",
      "-file-line-error",
      "-halt-on-error",
    },
    shell_escape = false,
    timeout_ms = 30000,
    cancel_grace_ms = 150,
    cancel_on_edit = false,
    max_reruns = 3,
    bib_tool = "auto",
    sync_pdf_to_root = true,
  },
  preamble = {
    enabled = true,
    mode = "auto",
    unsafe_classes = {
      "beamer",
      "standalone",
    },
    unsafe_packages = {
      "biblatex",
      "tikz",
      "pgfplots",
      "cleveref",
      "hyperref",
      "minted",
      "tcolorbox",
      "forest",
    },
    marker = "% !nuxifier-endofdump",
    min_safe_lines = 1,
    dump_timeout_ms = 20000,
  },
  shadow = {
    prefer_shm = true,
    shm_dir = "/dev/shm/nuxifier-nvim",
    fallback_dir = nil,
    min_shm_free_mb = 256,
    cleanup_on_exit = false,
  },
  partial = {
    enabled = false,
    granularity = "auto",
    full_build_on_save = true,
    import_main_aux = true,
  },
  viewer = {
    name = "zathura",
    auto_open = true,
    focus_on_open = false,
    zathura = {
      extra_args = {},
      dbus_tool = "auto",
    },
  },
  synctex = {
    enabled = true,
    auto_forward_on_build = false,
    inverse_search = true,
  },
  diagnostics = {
    enabled = true,
    show_warnings = true,
    show_hbox_warnings = false,
    update_in_insert = false,
  },
  shortcuts = {
    enabled = false,
    prefix = "<localleader>n",
    insert_math = false,
    mappings = {
      toggle = "t",
      full_build = "b",
      rebuild_preamble = "p",
      toggle_partial = "s",
      forward_sync = "v",
      outline = "o",
      log = "l",
    },
  },
  coexistence = {
    respect_vimtex = true,
    override_vimtex_keymaps = false,
  },
  template = {
    enabled = false,
    path = nil,
    filename = "main.tex",
    require_empty_dir = true,
  },
}

---@type NuxifierConfig | nil
local active_config = nil
local configured = false

---@param value any
---@param expected string
---@param path string
---@return string | nil
local function check_type(value, expected, path)
  if type(value) ~= expected then
    return string.format("%s: expected %s, got %s", path, expected, type(value))
  end
  return nil
end

---@param value any
---@param allowed string[]
---@param path string
---@return string | nil
local function check_enum(value, allowed, path)
  if type(value) ~= "string" then
    return string.format("%s: expected string, got %s", path, type(value))
  end
  for _, item in ipairs(allowed) do
    if value == item then
      return nil
    end
  end
  return string.format("%s: invalid value %q (expected one of: %s)", path, value, table.concat(allowed, ", "))
end

---@param value any
---@param min_val number
---@param path string
---@return string | nil
local function check_integer_min(value, min_val, path)
  if type(value) ~= "number" or math.floor(value) ~= value then
    return string.format("%s: expected integer, got %s", path, tostring(value))
  end
  if value < min_val then
    return string.format("%s: expected >= %d, got %d", path, min_val, value)
  end
  return nil
end

---@param value any
---@param path string
---@return string | nil
local function check_string_list(value, path)
  if type(value) ~= "table" or not vim.islist(value) then
    return string.format("%s: expected list of strings", path)
  end
  for idx, item in ipairs(value) do
    if type(item) ~= "string" then
      return string.format("%s[%d]: expected string, got %s", path, idx, type(item))
    end
  end
  return nil
end

---Validate a resolved Nuxifier configuration table.
---@param cfg NuxifierConfig
---@return boolean ok
---@return string | nil err
function M.validate(cfg)
  if type(cfg) ~= "table" then
    return false, "config: expected table, got " .. type(cfg)
  end

  local first_err = nil
  ---@param err string | nil
  local function check(err)
    if not first_err and err then
      first_err = err
    end
  end

  check(check_type(cfg.auto_start, "boolean", "auto_start"))
  check(check_type(cfg.compile_in_insert, "boolean", "compile_in_insert"))
  check(check_integer_min(cfg.debounce_ms, 0, "debounce_ms"))
  check(check_integer_min(cfg.max_debounce_ms, 0, "max_debounce_ms"))
  check(check_enum(cfg.log_level, { "debug", "info", "warn", "error" }, "log_level"))

  check(check_type(cfg.compiler, "table", "compiler"))
  check(check_type(cfg.preamble, "table", "preamble"))
  check(check_type(cfg.shadow, "table", "shadow"))
  check(check_type(cfg.partial, "table", "partial"))
  check(check_type(cfg.viewer, "table", "viewer"))
  check(check_type(cfg.synctex, "table", "synctex"))
  check(check_type(cfg.diagnostics, "table", "diagnostics"))
  check(check_type(cfg.shortcuts, "table", "shortcuts"))
  check(check_type(cfg.coexistence, "table", "coexistence"))
  check(check_type(cfg.template, "table", "template"))

  if first_err then
    return false, first_err
  end

  -- compiler
  check(check_enum(cfg.compiler.engine, { "auto", "pdflatex", "lualatex", "xelatex" }, "compiler.engine"))
  check(check_string_list(cfg.compiler.extra_args, "compiler.extra_args"))
  check(check_type(cfg.compiler.shell_escape, "boolean", "compiler.shell_escape"))
  check(check_integer_min(cfg.compiler.timeout_ms, 1000, "compiler.timeout_ms"))
  check(check_integer_min(cfg.compiler.cancel_grace_ms, 0, "compiler.cancel_grace_ms"))
  check(check_type(cfg.compiler.cancel_on_edit, "boolean", "compiler.cancel_on_edit"))
  check(check_integer_min(cfg.compiler.max_reruns, 0, "compiler.max_reruns"))
  check(check_enum(cfg.compiler.bib_tool, { "auto", "biber", "bibtex", "none" }, "compiler.bib_tool"))
  check(check_type(cfg.compiler.sync_pdf_to_root, "boolean", "compiler.sync_pdf_to_root"))

  -- preamble
  check(check_type(cfg.preamble.enabled, "boolean", "preamble.enabled"))
  check(check_enum(cfg.preamble.mode, { "auto", "mylatexformat", "off" }, "preamble.mode"))
  check(check_string_list(cfg.preamble.unsafe_classes, "preamble.unsafe_classes"))
  check(check_string_list(cfg.preamble.unsafe_packages, "preamble.unsafe_packages"))
  check(check_type(cfg.preamble.marker, "string", "preamble.marker"))
  check(check_integer_min(cfg.preamble.min_safe_lines, 0, "preamble.min_safe_lines"))
  check(check_integer_min(cfg.preamble.dump_timeout_ms, 1000, "preamble.dump_timeout_ms"))

  -- shadow
  check(check_type(cfg.shadow.prefer_shm, "boolean", "shadow.prefer_shm"))
  check(check_type(cfg.shadow.shm_dir, "string", "shadow.shm_dir"))
  if cfg.shadow.fallback_dir ~= nil then
    check(check_type(cfg.shadow.fallback_dir, "string", "shadow.fallback_dir"))
  end
  check(check_integer_min(cfg.shadow.min_shm_free_mb, 16, "shadow.min_shm_free_mb"))
  check(check_type(cfg.shadow.cleanup_on_exit, "boolean", "shadow.cleanup_on_exit"))

  -- partial
  check(check_type(cfg.partial.enabled, "boolean", "partial.enabled"))
  check(
    check_enum(
      cfg.partial.granularity,
      { "auto", "frame", "subsection", "section", "chapter" },
      "partial.granularity"
    )
  )
  check(check_type(cfg.partial.full_build_on_save, "boolean", "partial.full_build_on_save"))
  check(check_type(cfg.partial.import_main_aux, "boolean", "partial.import_main_aux"))

  -- viewer
  check(check_enum(cfg.viewer.name, { "zathura", "none" }, "viewer.name"))
  check(check_type(cfg.viewer.auto_open, "boolean", "viewer.auto_open"))
  check(check_type(cfg.viewer.focus_on_open, "boolean", "viewer.focus_on_open"))
  check(check_type(cfg.viewer.zathura, "table", "viewer.zathura"))

  -- synctex
  check(check_type(cfg.synctex.enabled, "boolean", "synctex.enabled"))
  check(check_type(cfg.synctex.auto_forward_on_build, "boolean", "synctex.auto_forward_on_build"))
  check(check_type(cfg.synctex.inverse_search, "boolean", "synctex.inverse_search"))

  -- diagnostics
  check(check_type(cfg.diagnostics.enabled, "boolean", "diagnostics.enabled"))
  check(check_type(cfg.diagnostics.show_warnings, "boolean", "diagnostics.show_warnings"))
  check(check_type(cfg.diagnostics.show_hbox_warnings, "boolean", "diagnostics.show_hbox_warnings"))
  check(check_type(cfg.diagnostics.update_in_insert, "boolean", "diagnostics.update_in_insert"))

  -- shortcuts
  check(check_type(cfg.shortcuts.enabled, "boolean", "shortcuts.enabled"))
  check(check_type(cfg.shortcuts.prefix, "string", "shortcuts.prefix"))
  check(check_type(cfg.shortcuts.insert_math, "boolean", "shortcuts.insert_math"))
  check(check_type(cfg.shortcuts.mappings, "table", "shortcuts.mappings"))

  -- coexistence
  check(check_type(cfg.coexistence.respect_vimtex, "boolean", "coexistence.respect_vimtex"))
  check(check_type(cfg.coexistence.override_vimtex_keymaps, "boolean", "coexistence.override_vimtex_keymaps"))

  -- template
  check(check_type(cfg.template.enabled, "boolean", "template.enabled"))
  if cfg.template.path ~= nil then
    check(check_type(cfg.template.path, "string", "template.path"))
  end
  check(check_type(cfg.template.filename, "string", "template.filename"))
  if type(cfg.template.filename) == "string" and cfg.template.filename == "" then
    check("template.filename: must be non-empty")
  end
  check(check_type(cfg.template.require_empty_dir, "boolean", "template.require_empty_dir"))

  if first_err then
    return false, first_err
  end

  check(check_string_list(cfg.viewer.zathura.extra_args, "viewer.zathura.extra_args"))
  check(check_enum(cfg.viewer.zathura.dbus_tool, { "auto", "gdbus", "dbus-send" }, "viewer.zathura.dbus_tool"))

  if first_err then
    return false, first_err
  end

  for key, mapping in pairs(cfg.shortcuts.mappings) do
    if type(key) ~= "string" then
      return false, "shortcuts.mappings: keys must be strings"
    end
    if type(mapping) ~= "string" and mapping ~= false then
      return false, string.format("shortcuts.mappings.%s: expected string or false", key)
    end
  end

  return true, nil
end

---Merge user options into defaults, validate, and store the active configuration.
---@param opts table | nil
---@return NuxifierConfig
function M.setup(opts)
  if opts ~= nil and type(opts) ~= "table" then
    error("nuxifier.config.setup: opts must be a table or nil", 2)
  end

  local merged = vim.tbl_deep_extend("force", {}, M.defaults, opts or {})
  if merged.shadow.fallback_dir == nil then
    merged.shadow.fallback_dir = vim.fs.joinpath(vim.fn.stdpath("cache"), "nuxifier")
  end

  local ok, err = M.validate(merged)
  if not ok then
    error("nuxifier.config: invalid configuration: " .. tostring(err), 2)
  end

  active_config = merged
  configured = true
  return active_config
end

---Return the active configuration, initializing from defaults if setup was not called.
---@return NuxifierConfig
function M.get()
  if not active_config then
    local default_cfg = vim.tbl_deep_extend("force", {}, M.defaults)
    default_cfg.shadow.fallback_dir = vim.fs.joinpath(vim.fn.stdpath("cache"), "nuxifier")
    active_config = default_cfg
  end
  return active_config
end

---Return whether setup() has been called explicitly.
---@return boolean
function M.is_configured()
  return configured
end

---Reset active configuration state (intended for tests).
function M.reset()
  active_config = nil
  configured = false
end

return M
