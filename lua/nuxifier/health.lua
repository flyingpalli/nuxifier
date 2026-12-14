---Health checks for `:checkhealth nuxifier`.

local config = require("nuxifier.config")
local terminal = require("nuxifier.math.terminal")

local M = {}

---@param cmd string[]
---@param timeout_ms integer | nil
---@return boolean ok
---@return string output
local function run_probe_full(cmd, timeout_ms)
  local ok, obj = pcall(function()
    return vim.system(cmd, { text = true }):wait(timeout_ms or 3000)
  end)
  if not ok or not obj then
    return false, ""
  end
  local out = (obj.stdout and obj.stdout ~= "" and obj.stdout) or (obj.stderr or "")
  return obj.code == 0, out
end

---@param cmd string[]
---@param timeout_ms integer | nil
---@return boolean ok
---@return string output
local function run_probe(cmd, timeout_ms)
  local ok, out = run_probe_full(cmd, timeout_ms)
  local first_line = vim.split(out, "\n", { plain = true })[1] or ""
  return ok, vim.trim(first_line)
end

---@param bin string
---@param label string
---@param severity "error" | "warn" | "info"
---@param version_args string[] | nil
---@param advice string | nil
---@return boolean found
local function check_binary(bin, label, severity, version_args, advice)
  local path = vim.fn.exepath(bin)
  if path == "" then
    local msg = string.format("%s (%s) not found in PATH", label, bin)
    if severity == "error" then
      vim.health.error(msg, advice and { advice } or nil)
    elseif severity == "warn" then
      vim.health.warn(msg, advice and { advice } or nil)
    else
      vim.health.info(msg)
    end
    return false
  end

  if version_args then
    local ok, line = run_probe(vim.list_extend({ bin }, version_args))
    if ok and line ~= "" then
      vim.health.ok(string.format("%s found at %s (%s)", label, path, line))
      return true
    end
  end

  vim.health.ok(string.format("%s found at %s", label, path))
  return true
end

local function check_neovim()
  vim.health.start("nuxifier: Neovim and Lua runtime")

  local uname = vim.uv.os_uname()
  local sysname = type(uname) == "table" and uname.sysname or "unknown"
  if sysname == "Linux" then
    vim.health.ok("Operating system: Linux")
  else
    vim.health.warn(
      "Operating system is " .. tostring(sysname) .. " (nuxifier.nvim targets Linux)",
      { "Features using /dev/shm, /proc, and Linux TIOCGWINSZ ioctl require Linux" }
    )
  end

  local version = tostring(vim.version())
  if vim.fn.has("nvim-0.10") == 1 then
    vim.health.ok("Neovim version " .. version .. " (>= 0.10 required)")
  else
    vim.health.error("Neovim version " .. version .. " is unsupported", { "Upgrade to Neovim 0.10 or newer" })
  end

  local apis = {
    { name = "vim.system", ok = vim.system ~= nil },
    { name = "vim.uv", ok = vim.uv ~= nil },
    { name = "vim.fs", ok = vim.fs ~= nil },
    { name = "vim.diagnostic", ok = vim.diagnostic ~= nil },
  }
  for _, api in ipairs(apis) do
    if api.ok then
      vim.health.ok(api.name .. " is available")
    else
      vim.health.error(api.name .. " is missing")
    end
  end
end

local function check_tex_toolchain(cfg)
  vim.health.start("nuxifier: TeX Live toolchain")

  local pdf_sev = (cfg.compiler.engine == "pdflatex" or cfg.compiler.engine == "auto") and "error" or "warn"
  local lua_sev = (cfg.compiler.engine == "lualatex") and "error" or "info"
  local xe_sev = (cfg.compiler.engine == "xelatex") and "error" or "info"

  check_binary("pdflatex", "pdfLaTeX", pdf_sev, { "--version" }, "Install TeX Live (e.g. texlive-latex-base)")
  check_binary("pdftex", "pdfTeX", "warn", { "--version" }, "Required for .fmt preamble precompilation")
  check_binary("lualatex", "LuaLaTeX", lua_sev, { "--version" }, "Install texlive-luatex when compiler.engine = 'lualatex'")
  check_binary("xelatex", "XeLaTeX", xe_sev, { "--version" }, "Install texlive-xetex when compiler.engine = 'xelatex'")
  check_binary("biber", "Biber", "warn", { "--version" }, "Install biber for biblatex bibliography support")
  check_binary("bibtex", "BibTeX", "warn", { "--version" }, "Install bibtex for BibTeX bibliography support")
  check_binary("synctex", "SyncTeX CLI", "warn", { "help" }, "Install synctex for SyncTeX query diagnostics")

  if vim.fn.executable("kpsewhich") == 1 then
    local ok, mylatex_path = run_probe({ "kpsewhich", "mylatexformat.ltx" })
    if ok and mylatex_path ~= "" then
      vim.health.ok("mylatexformat.ltx found at " .. mylatex_path)
    else
      vim.health.info("mylatexformat.ltx not found (optional, native prefix-split .fmt dumping does not require it)")
    end
  else
    vim.health.warn("kpsewhich not found in PATH")
  end
end

local function check_viewer_and_ipc(cfg)
  vim.health.start("nuxifier: PDF viewer and D-Bus IPC")

  vim.health.info("Configured viewer: " .. cfg.viewer.name)
  if cfg.viewer.name == "zathura" then
    local found_zathura = check_binary(
      "zathura",
      "Zathura",
      "warn",
      { "--version" },
      "Install zathura and zathura-pdf-mupdf (or zathura-pdf-poppler)"
    )
    if found_zathura then
      local ok_zv, zv_out = run_probe_full({ "zathura", "--version" })
      if ok_zv and zv_out ~= "" then
        if zv_out:find("pdf%-mupdf") then
          vim.health.ok("Zathura PDF backend: pdf-mupdf (fast MuPDF renderer)")
        elseif zv_out:find("pdf%-poppler") then
          vim.health.info(
            "Zathura PDF backend: pdf-poppler (for 3-6x faster live page redraws, consider installing zathura-pdf-mupdf or setting viewer.name = 'sioyek')"
          )
        end
      end
    end

    local has_gdbus = vim.fn.exepath("gdbus") ~= ""
    local has_dbus_send = vim.fn.exepath("dbus-send") ~= ""
    if has_gdbus then
      vim.health.ok("gdbus found at " .. vim.fn.exepath("gdbus"))
    end
    if has_dbus_send then
      vim.health.ok("dbus-send found at " .. vim.fn.exepath("dbus-send"))
    end
    if not has_gdbus and not has_dbus_send then
      vim.health.warn("Neither gdbus nor dbus-send found in PATH", {
        "Install libglib2.0-bin or dbus-bin for Zathura D-Bus IPC",
      })
    end

    local display = vim.env.DISPLAY or vim.env.WAYLAND_DISPLAY
    if type(display) == "string" and display ~= "" then
      vim.health.ok("Graphical display session detected: " .. display)
    else
      vim.health.info("No DISPLAY or WAYLAND_DISPLAY set (expected in headless sessions)")
    end

    local dbus_addr = vim.env.DBUS_SESSION_BUS_ADDRESS
    if type(dbus_addr) == "string" and dbus_addr ~= "" then
      vim.health.ok("D-Bus session bus active")
    else
      vim.health.info("DBUS_SESSION_BUS_ADDRESS not set (Zathura duplicate-window check requires D-Bus)")
    end
  elseif cfg.viewer.name == "sioyek" then
    check_binary(
      "sioyek",
      "Sioyek",
      "warn",
      { "--version" },
      "Install sioyek for GPU-accelerated MuPDF rendering with native SyncTeX"
    )
    local display = vim.env.DISPLAY or vim.env.WAYLAND_DISPLAY
    if type(display) == "string" and display ~= "" then
      vim.health.ok("Graphical display session detected: " .. display)
    else
      vim.health.info("No DISPLAY or WAYLAND_DISPLAY set (expected in headless sessions)")
    end
  elseif cfg.viewer.name == "none" then
    vim.health.info("Viewer integration disabled by config")
  else
    vim.health.info("Custom viewer adapter configured: " .. tostring(cfg.viewer.name))
  end

  if vim.v.servername and vim.v.servername ~= "" then
    vim.health.ok("Neovim RPC servername active: " .. vim.v.servername)
  else
    vim.health.info("No active v:servername (expected in headless runs, inverse search needs an RPC socket)")
  end
end

local function check_shadow_storage(cfg)
  vim.health.start("nuxifier: Shadow workspace storage")

  if not cfg.shadow.prefer_shm then
    vim.health.info("shadow.prefer_shm is false (using fallback cache directory)")
  end

  local shm_dir = cfg.shadow.shm_dir or config.defaults.shadow.shm_dir
  local shm_stat = vim.uv.fs_stat(shm_dir)
  local shm_root = (shm_stat and shm_stat.type == "directory") and shm_dir or (vim.fs.dirname(shm_dir) or "/dev/shm")
  local stat = vim.uv.fs_stat(shm_root)
  local writable = stat and stat.type == "directory" and vim.uv.fs_access(shm_root, "RWX")
  if writable then
    local fs_info = vim.uv.fs_statfs(shm_root)
    if fs_info and fs_info.bavail and fs_info.bsize then
      local free_mb = math.floor((fs_info.bavail * fs_info.bsize) / (1024 * 1024))
      if free_mb >= cfg.shadow.min_shm_free_mb then
        vim.health.ok(
          string.format(
            "/dev/shm is writable with %d MiB free (threshold: %d MiB)",
            free_mb,
            cfg.shadow.min_shm_free_mb
          )
        )
      else
        vim.health.warn(
          string.format(
            "/dev/shm has only %d MiB free (threshold: %d MiB), will fall back to cache dir",
            free_mb,
            cfg.shadow.min_shm_free_mb
          )
        )
      end
    else
      vim.health.ok("/dev/shm is writable (free space stats unavailable)")
    end
  else
    vim.health.warn("/dev/shm is unavailable or not writable, will use fallback cache directory")
  end

  local fallback_dir = cfg.shadow.fallback_dir or vim.fs.joinpath(vim.fn.stdpath("cache"), "nuxifier")
  vim.health.info("Fallback cache directory: " .. fallback_dir)
end

local function check_plugin_state(cfg)
  vim.health.start("nuxifier: Configuration and coexistence")

  local ok, err = config.validate(cfg)
  if ok then
    vim.health.ok("Configuration is valid (setup called: " .. tostring(config.is_configured()) .. ")")
  else
    vim.health.error("Configuration validation failed: " .. tostring(err))
  end

  vim.health.info(
    string.format(
      "Engine=%s, Preamble=%s (%s, optimistic=%s), Partial=%s (auto_in_insert=%s/%s), CompileInInsert=%s, SmartDebounce=%s (%dms/%dms, max=%dms), CancelOnEdit=%s, DoubleBuffer=%s, Shortcuts=%s",
      cfg.compiler.engine,
      tostring(cfg.preamble.enabled),
      cfg.preamble.mode,
      tostring(cfg.preamble.optimistic_dump),
      tostring(cfg.partial.enabled),
      tostring(cfg.partial.auto_in_insert),
      tostring(cfg.partial.insert_granularity),
      tostring(cfg.compile_in_insert),
      tostring(cfg.smart_debounce),
      cfg.debounce_boundary_ms,
      cfg.debounce_ms,
      cfg.max_debounce_ms,
      tostring(cfg.compiler.cancel_on_edit),
      tostring(cfg.compiler.double_buffer_build),
      tostring(cfg.shortcuts.enabled)
    )
  )
  vim.health.info(
    string.format(
      "FastDraft: UncompressedPDF=%s, DraftSyncTeX=%s, DraftNoFiles=%s, WarmWorker=%s, DraftIPC=%s",
      tostring(cfg.compiler.draft_uncompressed_pdf),
      tostring(cfg.compiler.draft_synctex),
      tostring(cfg.compiler.draft_nofiles),
      tostring(cfg.warm_worker and cfg.warm_worker.enabled),
      tostring(cfg.draft_ipc and cfg.draft_ipc.enabled)
    )
  )

  if vim.g.loaded_vimtex ~= nil then
    vim.health.info(
      "VimTeX detected (respect_vimtex="
        .. tostring(cfg.coexistence.respect_vimtex)
        .. ", override_vimtex_keymaps="
        .. tostring(cfg.coexistence.override_vimtex_keymaps)
        .. ")"
    )
  else
    vim.health.info("VimTeX not loaded (standalone mode)")
  end

  if cfg.template and cfg.template.enabled then
    local raw_tpl = type(cfg.template.path) == "string" and vim.trim(cfg.template.path) or ""
    if raw_tpl == "" then
      vim.health.warn("template.enabled is true, yet template.path is unset")
    else
      local tpl_path = vim.fs.normalize(vim.fn.expand(raw_tpl))
      local st = vim.uv.fs_stat(tpl_path)
      if st and st.type == "file" and vim.uv.fs_access(tpl_path, "R") then
        vim.health.ok(string.format("Template file readable at %s (filename=%s)", tpl_path, cfg.template.filename))
      else
        vim.health.warn("Configured template file not found or unreadable: " .. tpl_path)
      end
    end
  end
end

local function check_math_preview(cfg)
  vim.health.start("nuxifier: Live math formula preview")

  local mp = cfg.math_preview or {}
  vim.health.info(
    string.format(
      "Enabled=%s, Insert=%s, Normal=%s, Placeholder=%s, Debounce=%dms, Backend=%s, Protocol=%s",
      tostring(mp.enabled),
      tostring(mp.show_in_insert),
      tostring(mp.show_in_normal),
      tostring(mp.placeholder),
      tonumber(mp.debounce_ms) or 50,
      tostring(mp.backend),
      tostring(mp.protocol)
    )
  )

  check_binary("latex", "LaTeX (DVI IPC worker)", "warn", { "--version" }, "Install texlive-latex-base for fast dvi_ipc math previews")
  check_binary("dvipng", "dvipng", "warn", { "--version" }, "Install dvipng for <10ms live formula rasterization")
  check_binary("pdftocairo", "pdftocairo", "info", { "-v" }, "Install poppler-utils for pdf_oneshot fallback rasterization")

  local detected = terminal.detect_protocol(mp.protocol)
  if detected ~= "none" then
    vim.health.ok("Resolved graphics protocol: " .. detected)
  else
    vim.health.info("No graphics protocol detected in current environment (expected in headless runs)")
  end

  if terminal.is_x11_cairo_available() then
    vim.health.ok("LuaJIT FFI libX11 + libcairo available (supports Alacritty and X11 terminals)")
  else
    vim.health.info("LuaJIT FFI libX11 + libcairo unavailable")
  end

  local metrics = terminal.get_tty_metrics(false)
  vim.health.info(
    string.format(
      "Terminal cell metrics: %.1fx%.1f px via %s (pixel_size=%s, grid %dx%d cells, %dx%d px)",
      metrics.cell_w,
      metrics.cell_h,
      tostring(metrics.tty_path or "/dev/tty"),
      tostring(metrics.has_pixel_size),
      metrics.cols,
      metrics.rows,
      metrics.xpixel,
      metrics.ypixel
    )
  )
  local alac_pad = terminal.detect_alacritty_padding(false)
  if alac_pad then
    vim.health.info(
      string.format(
        "Detected Alacritty padding: x=%d, y=%d, dynamic_padding=%s",
        alac_pad.x,
        alac_pad.y,
        tostring(alac_pad.dynamic)
      )
    )
  end

  if vim.env.TMUX and vim.env.TMUX ~= "" then
    if terminal.is_tmux_passthrough_enabled() then
      vim.health.ok("tmux allow-passthrough is enabled")
    elseif detected ~= "x11" then
      vim.health.warn("tmux allow-passthrough is off", { "Add `set -g allow-passthrough on` to ~/.tmux.conf" })
    end
  end
end

---Entrypoint invoked by `:checkhealth nuxifier`.
function M.check()
  local cfg = config.get()
  check_neovim()
  check_tex_toolchain(cfg)
  check_viewer_and_ipc(cfg)
  check_math_preview(cfg)
  check_shadow_storage(cfg)
  check_plugin_state(cfg)
end

return M
