---@alias NuxifierEngine "auto" | "pdflatex" | "lualatex" | "xelatex"
---@alias NuxifierBibTool "auto" | "biber" | "bibtex" | "none"
---@alias NuxifierPreambleMode "smart" | "auto" | "mylatexformat" | "off"
---@alias NuxifierPartialGranularity "auto" | "viewport" | "paragraph" | "frame" | "subsection" | "section" | "chapter"
---@alias NuxifierViewerName "zathura" | "sioyek" | "none" | string
---@alias NuxifierDbusTool "auto" | "gdbus" | "dbus-send"
---@alias NuxifierLogLevel "debug" | "info" | "warn" | "error"
---@alias NuxifierMathProtocol "auto" | "x11" | "kitty" | "kitty_unicode" | "iterm2" | "sixel" | "none"
---@alias NuxifierMathBackend "auto" | "dvi_ipc" | "pdf_oneshot"
---@alias NuxifierMathPosition "above" | "below"
---@alias NuxifierMathBorder "none" | "single" | "rounded" | "solid" | "double"
---@alias NuxifierMathPlaceholder "box" | "empty"

---@alias NuxifierCancelOnEdit boolean | "adaptive"
---@alias NuxifierDraftSynctex "uncompressed" | "off" | "compressed"

---@class NuxifierCompilerConfig
---@field engine NuxifierEngine
---@field extra_args string[]
---@field shell_escape boolean
---@field timeout_ms integer
---@field cancel_grace_ms integer
---@field cancel_on_edit NuxifierCancelOnEdit
---@field cancel_age_ratio number
---@field double_buffer_build boolean
---@field draft_uncompressed_pdf boolean
---@field draft_synctex NuxifierDraftSynctex
---@field draft_nofiles boolean
---@field max_reruns integer
---@field bib_tool NuxifierBibTool
---@field sync_pdf_to_root boolean

---@class NuxifierPreambleConfig
---@field enabled boolean
---@field mode NuxifierPreambleMode
---@field optimistic_dump boolean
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
---@field auto_in_insert boolean
---@field insert_granularity NuxifierPartialGranularity
---@field viewport_margin_lines integer
---@field full_build_idle_ms integer
---@field granularity NuxifierPartialGranularity
---@field full_build_on_save boolean
---@field import_main_aux boolean

---@class NuxifierZathuraConfig
---@field extra_args string[]
---@field dbus_tool NuxifierDbusTool

---@class NuxifierSioyekConfig
---@field extra_args string[]

---@class NuxifierViewerConfig
---@field name NuxifierViewerName
---@field auto_open boolean
---@field focus_on_open boolean Forwarded to viewer adapters as opts.focus (Zathura focus follows WM rules)
---@field zathura NuxifierZathuraConfig
---@field sioyek NuxifierSioyekConfig

---@class NuxifierSynctexConfig
---@field enabled boolean
---@field auto_forward_on_build boolean
---@field inverse_search boolean

---@class NuxifierDiagnosticsConfig
---@field enabled boolean
---@field show_warnings boolean
---@field show_hbox_warnings boolean
---@field update_in_insert boolean
---@field parse_in_insert boolean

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

---@class NuxifierMathPreviewConfig
---@field enabled boolean
---@field show_in_insert boolean
---@field show_in_normal boolean
---@field debounce_ms integer
---@field protocol NuxifierMathProtocol
---@field backend NuxifierMathBackend
---@field dpi integer
---@field max_width_cols integer
---@field max_height_rows integer
---@field position NuxifierMathPosition
---@field border NuxifierMathBorder
---@field placeholder NuxifierMathPlaceholder
---@field keep_last_on_error boolean
---@field defer_full_build_on_unclosed boolean
---@field disable_cmp_in_math boolean
---@field x11_padding "auto" | integer[]

---@class NuxifierWarmWorkerConfig
---@field enabled boolean
---@field preload_fonts boolean
---@field preload_pdfxform boolean
---@field engines string[]
---@field boot_timeout_ms integer
---@field idle_ttl_ms integer

---@class NuxifierDraftIpcConfig
---@field enabled boolean
---@field dpi integer
---@field max_pages integer
---@field max_width_cols integer
---@field max_height_rows integer
---@field position NuxifierMathPosition
---@field border NuxifierMathBorder
---@field protocol NuxifierMathProtocol
---@field debounce_ms integer

---@class NuxifierConfig
---@field auto_start boolean
---@field compile_in_insert boolean
---@field smart_debounce boolean
---@field debounce_boundary_ms integer
---@field debounce_ms integer
---@field max_debounce_ms integer
---@field log_level NuxifierLogLevel
---@field compiler NuxifierCompilerConfig
---@field preamble NuxifierPreambleConfig
---@field shadow NuxifierShadowConfig
---@field partial NuxifierPartialConfig
---@field warm_worker NuxifierWarmWorkerConfig
---@field draft_ipc NuxifierDraftIpcConfig
---@field viewer NuxifierViewerConfig
---@field synctex NuxifierSynctexConfig
---@field diagnostics NuxifierDiagnosticsConfig
---@field shortcuts NuxifierShortcutsConfig
---@field coexistence NuxifierCoexistenceConfig
---@field template NuxifierTemplateConfig
---@field math_preview NuxifierMathPreviewConfig

local M = {}

---@return string
local function default_shm_dir()
  local uid = type(vim.uv.getuid) == "function" and vim.uv.getuid() or nil
  if type(uid) == "number" and uid >= 0 then
    return "/dev/shm/nuxifier-nvim-" .. tostring(uid)
  end
  return "/dev/shm/nuxifier-nvim"
end

---@type NuxifierConfig
M.defaults = {
  auto_start = false,
  compile_in_insert = true,
  smart_debounce = true,
  debounce_boundary_ms = 15,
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
    cancel_on_edit = "adaptive",
    cancel_age_ratio = 0.25,
    double_buffer_build = true,
    draft_uncompressed_pdf = true,
    draft_synctex = "uncompressed",
    draft_nofiles = true,
    max_reruns = 3,
    bib_tool = "auto",
    sync_pdf_to_root = true,
  },
  preamble = {
    enabled = true,
    mode = "smart",
    optimistic_dump = true,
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
    shm_dir = default_shm_dir(),
    fallback_dir = nil,
    min_shm_free_mb = 256,
    cleanup_on_exit = false,
  },
  partial = {
    enabled = false,
    auto_in_insert = true,
    insert_granularity = "viewport",
    viewport_margin_lines = 25,
    full_build_idle_ms = 800,
    granularity = "auto",
    full_build_on_save = true,
    import_main_aux = true,
  },
  warm_worker = {
    enabled = true,
    preload_fonts = true,
    preload_pdfxform = true,
    engines = { "pdflatex", "lualatex", "xelatex" },
    boot_timeout_ms = 15000,
    idle_ttl_ms = 300000,
  },
  draft_ipc = {
    enabled = true,
    dpi = 160,
    max_pages = 450,
    max_width_cols = 80,
    max_height_rows = 24,
    position = "below",
    border = "rounded",
    protocol = "auto",
    debounce_ms = 25,
  },
  viewer = {
    name = "zathura",
    auto_open = true,
    focus_on_open = false,
    zathura = {
      extra_args = {},
      dbus_tool = "auto",
    },
    sioyek = {
      extra_args = {},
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
    parse_in_insert = false,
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
      toggle_math_preview = "m",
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
  math_preview = {
    enabled = true,
    show_in_insert = true,
    show_in_normal = false,
    debounce_ms = 50,
    protocol = "auto",
    backend = "auto",
    dpi = 220,
    max_width_cols = 72,
    max_height_rows = 14,
    position = "above",
    border = "rounded",
    placeholder = "box",
    keep_last_on_error = true,
    defer_full_build_on_unclosed = true,
    disable_cmp_in_math = true,
    x11_padding = "auto",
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
  check(check_type(cfg.smart_debounce, "boolean", "smart_debounce"))
  check(check_integer_min(cfg.debounce_boundary_ms, 0, "debounce_boundary_ms"))
  check(check_integer_min(cfg.debounce_ms, 0, "debounce_ms"))
  check(check_integer_min(cfg.max_debounce_ms, 0, "max_debounce_ms"))
  check(check_enum(cfg.log_level, { "debug", "info", "warn", "error" }, "log_level"))

  check(check_type(cfg.compiler, "table", "compiler"))
  check(check_type(cfg.preamble, "table", "preamble"))
  check(check_type(cfg.shadow, "table", "shadow"))
  check(check_type(cfg.partial, "table", "partial"))
  check(check_type(cfg.warm_worker, "table", "warm_worker"))
  check(check_type(cfg.draft_ipc, "table", "draft_ipc"))
  check(check_type(cfg.viewer, "table", "viewer"))
  check(check_type(cfg.synctex, "table", "synctex"))
  check(check_type(cfg.diagnostics, "table", "diagnostics"))
  check(check_type(cfg.shortcuts, "table", "shortcuts"))
  check(check_type(cfg.coexistence, "table", "coexistence"))
  check(check_type(cfg.template, "table", "template"))
  check(check_type(cfg.math_preview, "table", "math_preview"))

  if first_err then
    return false, first_err
  end

  -- compiler
  check(check_enum(cfg.compiler.engine, { "auto", "pdflatex", "lualatex", "xelatex" }, "compiler.engine"))
  check(check_string_list(cfg.compiler.extra_args, "compiler.extra_args"))
  check(check_type(cfg.compiler.shell_escape, "boolean", "compiler.shell_escape"))
  check(check_integer_min(cfg.compiler.timeout_ms, 1000, "compiler.timeout_ms"))
  check(check_integer_min(cfg.compiler.cancel_grace_ms, 0, "compiler.cancel_grace_ms"))
  if type(cfg.compiler.cancel_on_edit) ~= "boolean" and cfg.compiler.cancel_on_edit ~= "adaptive" then
    check(
      string.format(
        "compiler.cancel_on_edit: expected boolean or 'adaptive', got %s",
        tostring(cfg.compiler.cancel_on_edit)
      )
    )
  end
  if
    type(cfg.compiler.cancel_age_ratio) ~= "number"
    or cfg.compiler.cancel_age_ratio <= 0
    or cfg.compiler.cancel_age_ratio > 1
  then
    check(
      string.format(
        "compiler.cancel_age_ratio: expected number in (0, 1], got %s",
        tostring(cfg.compiler.cancel_age_ratio)
      )
    )
  end
  check(check_type(cfg.compiler.double_buffer_build, "boolean", "compiler.double_buffer_build"))
  check(check_type(cfg.compiler.draft_uncompressed_pdf, "boolean", "compiler.draft_uncompressed_pdf"))
  check(check_enum(cfg.compiler.draft_synctex, { "uncompressed", "off", "compressed" }, "compiler.draft_synctex"))
  check(check_type(cfg.compiler.draft_nofiles, "boolean", "compiler.draft_nofiles"))
  check(check_integer_min(cfg.compiler.max_reruns, 0, "compiler.max_reruns"))
  check(check_enum(cfg.compiler.bib_tool, { "auto", "biber", "bibtex", "none" }, "compiler.bib_tool"))
  check(check_type(cfg.compiler.sync_pdf_to_root, "boolean", "compiler.sync_pdf_to_root"))

  -- preamble
  check(check_type(cfg.preamble.enabled, "boolean", "preamble.enabled"))
  check(check_enum(cfg.preamble.mode, { "smart", "auto", "mylatexformat", "off" }, "preamble.mode"))
  check(check_type(cfg.preamble.optimistic_dump, "boolean", "preamble.optimistic_dump"))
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
  local partial_granularities = { "auto", "viewport", "paragraph", "frame", "subsection", "section", "chapter" }
  check(check_type(cfg.partial.enabled, "boolean", "partial.enabled"))
  check(check_type(cfg.partial.auto_in_insert, "boolean", "partial.auto_in_insert"))
  check(check_enum(cfg.partial.insert_granularity, partial_granularities, "partial.insert_granularity"))
  check(check_integer_min(cfg.partial.viewport_margin_lines, 0, "partial.viewport_margin_lines"))
  check(check_integer_min(cfg.partial.full_build_idle_ms, 0, "partial.full_build_idle_ms"))
  check(check_enum(cfg.partial.granularity, partial_granularities, "partial.granularity"))
  check(check_type(cfg.partial.full_build_on_save, "boolean", "partial.full_build_on_save"))
  check(check_type(cfg.partial.import_main_aux, "boolean", "partial.import_main_aux"))

  -- warm_worker
  check(check_type(cfg.warm_worker.enabled, "boolean", "warm_worker.enabled"))
  check(check_type(cfg.warm_worker.preload_fonts, "boolean", "warm_worker.preload_fonts"))
  check(check_type(cfg.warm_worker.preload_pdfxform, "boolean", "warm_worker.preload_pdfxform"))
  check(check_string_list(cfg.warm_worker.engines, "warm_worker.engines"))
  check(check_integer_min(cfg.warm_worker.boot_timeout_ms, 1000, "warm_worker.boot_timeout_ms"))
  check(check_integer_min(cfg.warm_worker.idle_ttl_ms, 1000, "warm_worker.idle_ttl_ms"))

  -- draft_ipc
  check(check_type(cfg.draft_ipc.enabled, "boolean", "draft_ipc.enabled"))
  check(check_integer_min(cfg.draft_ipc.dpi, 72, "draft_ipc.dpi"))
  check(check_integer_min(cfg.draft_ipc.max_pages, 10, "draft_ipc.max_pages"))
  check(check_integer_min(cfg.draft_ipc.max_width_cols, 8, "draft_ipc.max_width_cols"))
  check(check_integer_min(cfg.draft_ipc.max_height_rows, 1, "draft_ipc.max_height_rows"))
  check(check_enum(cfg.draft_ipc.position, { "above", "below" }, "draft_ipc.position"))
  check(
    check_enum(
      cfg.draft_ipc.border,
      { "none", "single", "rounded", "solid", "double" },
      "draft_ipc.border"
    )
  )
  check(
    check_enum(
      cfg.draft_ipc.protocol,
      { "auto", "x11", "kitty", "kitty_unicode", "iterm2", "sixel", "none" },
      "draft_ipc.protocol"
    )
  )
  check(check_integer_min(cfg.draft_ipc.debounce_ms, 0, "draft_ipc.debounce_ms"))

  -- viewer
  if type(cfg.viewer.name) ~= "string" or cfg.viewer.name == "" then
    check(string.format("viewer.name: expected non-empty string, got %s", type(cfg.viewer.name)))
  elseif cfg.viewer.name ~= "zathura" and cfg.viewer.name ~= "sioyek" and cfg.viewer.name ~= "none" then
    local viewer_mod = package.loaded["nuxifier.viewer"]
    local is_registered = type(viewer_mod) == "table"
      and type(viewer_mod.is_registered) == "function"
      and viewer_mod.is_registered(cfg.viewer.name)
    if not is_registered then
      check(
        string.format(
          "viewer.name: invalid value %q (expected 'zathura', 'sioyek', 'none', or an adapter registered via nuxifier.viewer.register)",
          cfg.viewer.name
        )
      )
    end
  end
  check(check_type(cfg.viewer.auto_open, "boolean", "viewer.auto_open"))
  check(check_type(cfg.viewer.focus_on_open, "boolean", "viewer.focus_on_open"))
  check(check_type(cfg.viewer.zathura, "table", "viewer.zathura"))
  check(check_type(cfg.viewer.sioyek, "table", "viewer.sioyek"))

  -- synctex
  check(check_type(cfg.synctex.enabled, "boolean", "synctex.enabled"))
  check(check_type(cfg.synctex.auto_forward_on_build, "boolean", "synctex.auto_forward_on_build"))
  check(check_type(cfg.synctex.inverse_search, "boolean", "synctex.inverse_search"))

  -- diagnostics
  check(check_type(cfg.diagnostics.enabled, "boolean", "diagnostics.enabled"))
  check(check_type(cfg.diagnostics.show_warnings, "boolean", "diagnostics.show_warnings"))
  check(check_type(cfg.diagnostics.show_hbox_warnings, "boolean", "diagnostics.show_hbox_warnings"))
  check(check_type(cfg.diagnostics.update_in_insert, "boolean", "diagnostics.update_in_insert"))
  check(check_type(cfg.diagnostics.parse_in_insert, "boolean", "diagnostics.parse_in_insert"))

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

  -- math_preview
  check(check_type(cfg.math_preview.enabled, "boolean", "math_preview.enabled"))
  check(check_type(cfg.math_preview.show_in_insert, "boolean", "math_preview.show_in_insert"))
  check(check_type(cfg.math_preview.show_in_normal, "boolean", "math_preview.show_in_normal"))
  check(check_integer_min(cfg.math_preview.debounce_ms, 0, "math_preview.debounce_ms"))
  check(
    check_enum(
      cfg.math_preview.protocol,
      { "auto", "x11", "kitty", "kitty_unicode", "iterm2", "sixel", "none" },
      "math_preview.protocol"
    )
  )
  check(check_enum(cfg.math_preview.backend, { "auto", "dvi_ipc", "pdf_oneshot" }, "math_preview.backend"))
  check(check_integer_min(cfg.math_preview.dpi, 72, "math_preview.dpi"))
  check(check_integer_min(cfg.math_preview.max_width_cols, 8, "math_preview.max_width_cols"))
  check(check_integer_min(cfg.math_preview.max_height_rows, 1, "math_preview.max_height_rows"))
  check(check_enum(cfg.math_preview.position, { "above", "below" }, "math_preview.position"))
  check(
    check_enum(
      cfg.math_preview.border,
      { "none", "single", "rounded", "solid", "double" },
      "math_preview.border"
    )
  )
  check(check_enum(cfg.math_preview.placeholder, { "box", "empty" }, "math_preview.placeholder"))
  check(check_type(cfg.math_preview.keep_last_on_error, "boolean", "math_preview.keep_last_on_error"))
  check(
    check_type(
      cfg.math_preview.defer_full_build_on_unclosed,
      "boolean",
      "math_preview.defer_full_build_on_unclosed"
    )
  )
  check(check_type(cfg.math_preview.disable_cmp_in_math, "boolean", "math_preview.disable_cmp_in_math"))
  local xpad = cfg.math_preview.x11_padding
  if xpad ~= "auto" then
    if type(xpad) ~= "table" or #xpad ~= 2 then
      check("math_preview.x11_padding: expected 'auto' or { x, y } integer pair")
    else
      check(check_integer_min(xpad[1], 0, "math_preview.x11_padding[1]"))
      check(check_integer_min(xpad[2], 0, "math_preview.x11_padding[2]"))
    end
  end

  if first_err then
    return false, first_err
  end

  check(check_string_list(cfg.viewer.zathura.extra_args, "viewer.zathura.extra_args"))
  check(check_enum(cfg.viewer.zathura.dbus_tool, { "auto", "gdbus", "dbus-send" }, "viewer.zathura.dbus_tool"))
  check(check_string_list(cfg.viewer.sioyek.extra_args, "viewer.sioyek.extra_args"))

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
