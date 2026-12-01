---Zathura PDF viewer adapter using D-Bus and SyncTeX CLI flags.
---See DESIGN.md (Viewer Adapter Interface, SyncTeX Path Translation) and TASKS.md (Slice 6).

local config = require("nuxifier.config")

---@type NuxifierViewerAdapter
local M = {
  name = "zathura",
}

local DBUS_SERVICE_BUS = "org.freedesktop.DBus"
local DBUS_OBJECT_BUS = "/org/freedesktop/DBus"
local ZATHURA_OBJECT = "/org/pwmt/zathura"
local ZATHURA_IFACE = "org.pwmt.zathura"

---Normalize a path to a clean absolute path.
---@param path string
---@return string
local function normalize_abs(path)
  local abs = path
  if not vim.startswith(abs, "/") then
    abs = vim.fn.fnamemodify(abs, ":p")
  end
  return vim.fs.normalize(abs)
end

---Compare two file paths, falling back to realpath resolution when symlinks differ.
---@param a string
---@param b string
---@return boolean
local function same_file_path(a, b)
  local na = normalize_abs(a)
  local nb = normalize_abs(b)
  if na == nb then
    return true
  end
  local ra = vim.uv.fs_realpath(na)
  local rb = vim.uv.fs_realpath(nb)
  return ra ~= nil and rb ~= nil and normalize_abs(ra) == normalize_abs(rb)
end

---Parse a quoted string starting at `start_idx` (pointing at opening `quote_ch`).
---@param str string
---@param start_idx integer
---@param quote_ch string
---@return string | nil
local function parse_quoted_string(str, start_idx, quote_ch)
  if str:sub(start_idx, start_idx) ~= quote_ch then
    return nil
  end
  local out = {}
  local i = start_idx + 1
  local len = #str
  while i <= len do
    local ch = str:sub(i, i)
    if ch == "\\" and i < len then
      local nxt = str:sub(i + 1, i + 1)
      if nxt == quote_ch or nxt == "\\" or nxt == "'" or nxt == '"' then
        table.insert(out, nxt)
      elseif nxt == "n" then
        table.insert(out, "\n")
      elseif nxt == "t" then
        table.insert(out, "\t")
      else
        table.insert(out, nxt)
      end
      i = i + 2
    elseif ch == quote_ch then
      return table.concat(out)
    else
      table.insert(out, ch)
      i = i + 1
    end
  end
  return nil
end

---Check whether an X11 or Wayland display is active in the environment.
---@return boolean
function M.has_display()
  local display = vim.env.DISPLAY
  local wayland = vim.env.WAYLAND_DISPLAY
  return (type(display) == "string" and display ~= "") or (type(wayland) == "string" and wayland ~= "")
end

---Check whether a D-Bus session bus address is active in the environment.
---@return boolean
function M.has_dbus_session()
  local addr = vim.env.DBUS_SESSION_BUS_ADDRESS
  return type(addr) == "string" and addr ~= ""
end

---Detect whether gdbus or dbus-send is available according to config.
---@param preference NuxifierDbusTool | nil
---@return "gdbus" | "dbus-send" | nil
function M.detect_dbus_tool(preference)
  local pref = preference
  if pref == nil then
    local cfg = config.get()
    pref = cfg.viewer and cfg.viewer.zathura and cfg.viewer.zathura.dbus_tool or "auto"
  end

  if pref == "gdbus" then
    return vim.fn.executable("gdbus") == 1 and "gdbus" or nil
  end
  if pref == "dbus-send" then
    return vim.fn.executable("dbus-send") == 1 and "dbus-send" or nil
  end

  if vim.fn.executable("gdbus") == 1 then
    return "gdbus"
  end
  if vim.fn.executable("dbus-send") == 1 then
    return "dbus-send"
  end
  return nil
end

---Build the command vector to launch Zathura for `pdf_path`.
---@param pdf_path string
---@param opts NuxifierViewerOpenOpts | nil
---@return string[]
function M.build_open_cmd(pdf_path, opts)
  local cfg = config.get()
  local zcfg = cfg.viewer and cfg.viewer.zathura or {}
  local cmd = { "zathura", "--fork" }

  if type(zcfg.extra_args) == "table" then
    for _, arg in ipairs(zcfg.extra_args) do
      if type(arg) == "string" and arg ~= "" then
        table.insert(cmd, arg)
      end
    end
  end

  if type(opts) == "table" and type(opts.extra_args) == "table" then
    for _, arg in ipairs(opts.extra_args) do
      if type(arg) == "string" and arg ~= "" then
        table.insert(cmd, arg)
      end
    end
  end

  if type(opts) == "table" and type(opts.editor_cmd) == "string" and opts.editor_cmd ~= "" then
    table.insert(cmd, "-x")
    table.insert(cmd, opts.editor_cmd)
  end

  table.insert(cmd, normalize_abs(pdf_path))
  return cmd
end

---Build the command vector for Zathura `--synctex-forward`.
---@param pdf_path string
---@param tex_file string
---@param line integer
---@param col integer
---@param pid integer | nil
---@return string[]
function M.build_forward_sync_cmd(pdf_path, tex_file, line, col, pid)
  local target_line = math.max(1, math.floor(tonumber(line) or 1))
  local target_col = math.max(1, math.floor(tonumber(col) or 1))
  local norm_tex = normalize_abs(tex_file)
  local norm_pdf = normalize_abs(pdf_path)

  local cmd = { "zathura" }
  if type(pid) == "number" and pid > 0 then
    table.insert(cmd, "--synctex-pid")
    table.insert(cmd, tostring(math.floor(pid)))
  end
  table.insert(cmd, "--synctex-forward")
  table.insert(cmd, string.format("%d:%d:%s", target_line, target_col, norm_tex))
  table.insert(cmd, norm_pdf)
  return cmd
end

---Build the D-Bus command vector to list active session bus names.
---@param tool "gdbus" | "dbus-send"
---@return string[]
function M.build_dbus_list_cmd(tool)
  if tool == "dbus-send" then
    return {
      "dbus-send",
      "--session",
      "--dest=" .. DBUS_SERVICE_BUS,
      "--type=method_call",
      "--print-reply",
      DBUS_OBJECT_BUS,
      "org.freedesktop.DBus.ListNames",
    }
  end
  return {
    "gdbus",
    "call",
    "--session",
    "--dest",
    DBUS_SERVICE_BUS,
    "--object-path",
    DBUS_OBJECT_BUS,
    "--method",
    "org.freedesktop.DBus.ListNames",
  }
end

---Build the D-Bus command vector to query a Zathura instance's `filename` property.
---@param tool "gdbus" | "dbus-send"
---@param service string
---@return string[]
function M.build_dbus_filename_cmd(tool, service)
  if tool == "dbus-send" then
    return {
      "dbus-send",
      "--session",
      "--dest=" .. service,
      "--type=method_call",
      "--print-reply",
      ZATHURA_OBJECT,
      "org.freedesktop.DBus.Properties.Get",
      "string:" .. ZATHURA_IFACE,
      "string:filename",
    }
  end
  return {
    "gdbus",
    "call",
    "--session",
    "--dest",
    service,
    "--object-path",
    ZATHURA_OBJECT,
    "--method",
    "org.freedesktop.DBus.Properties.Get",
    ZATHURA_IFACE,
    "filename",
  }
end

---Build the D-Bus command vector to invoke `org.pwmt.zathura.SynctexView`.
---@param tool "gdbus" | "dbus-send"
---@param service string
---@param tex_file string
---@param line integer
---@param col integer
---@return string[]
function M.build_dbus_synctex_cmd(tool, service, tex_file, line, col)
  local target_line = math.max(1, math.floor(tonumber(line) or 1))
  local target_col = math.max(1, math.floor(tonumber(col) or 1))
  local norm_tex = normalize_abs(tex_file)

  if tool == "dbus-send" then
    return {
      "dbus-send",
      "--session",
      "--dest=" .. service,
      "--type=method_call",
      ZATHURA_OBJECT,
      ZATHURA_IFACE .. ".SynctexView",
      "string:" .. norm_tex,
      "uint32:" .. tostring(target_line),
      "uint32:" .. tostring(target_col),
    }
  end
  return {
    "gdbus",
    "call",
    "--session",
    "--dest",
    service,
    "--object-path",
    ZATHURA_OBJECT,
    "--method",
    ZATHURA_IFACE .. ".SynctexView",
    norm_tex,
    tostring(target_line),
    tostring(target_col),
  }
end

---Build the D-Bus command vector to invoke `org.pwmt.zathura.OpenDocument` (reload fallback).
---@param tool "gdbus" | "dbus-send"
---@param service string
---@param pdf_path string
---@return string[]
function M.build_dbus_reload_cmd(tool, service, pdf_path)
  local norm_pdf = normalize_abs(pdf_path)
  if tool == "dbus-send" then
    return {
      "dbus-send",
      "--session",
      "--dest=" .. service,
      "--type=method_call",
      ZATHURA_OBJECT,
      ZATHURA_IFACE .. ".OpenDocument",
      "string:" .. norm_pdf,
      "string:",
      "int32:-1",
    }
  end
  return {
    "gdbus",
    "call",
    "--session",
    "--dest",
    service,
    "--object-path",
    ZATHURA_OBJECT,
    "--method",
    ZATHURA_IFACE .. ".OpenDocument",
    "--",
    norm_pdf,
    "",
    "-1",
  }
end

---Build the D-Bus command vector to invoke `org.pwmt.zathura.CloseDocument`.
---@param tool "gdbus" | "dbus-send"
---@param service string
---@return string[]
function M.build_dbus_close_cmd(tool, service)
  if tool == "dbus-send" then
    return {
      "dbus-send",
      "--session",
      "--dest=" .. service,
      "--type=method_call",
      ZATHURA_OBJECT,
      ZATHURA_IFACE .. ".CloseDocument",
    }
  end
  return {
    "gdbus",
    "call",
    "--session",
    "--dest",
    service,
    "--object-path",
    ZATHURA_OBJECT,
    "--method",
    ZATHURA_IFACE .. ".CloseDocument",
  }
end

---Extract Zathura D-Bus service names (`org.pwmt.zathura.PID-<pid>`) from ListNames output.
---@param stdout string | nil
---@return string[]
function M.parse_dbus_services(stdout)
  local services = {}
  if type(stdout) ~= "string" or stdout == "" then
    return services
  end
  local seen = {}
  for name in stdout:gmatch("org%.pwmt%.zathura%.PID%-%d+") do
    if not seen[name] then
      seen[name] = true
      table.insert(services, name)
    end
  end
  return services
end

---Extract the `filename` string from `gdbus` or `dbus-send` Properties.Get output.
---@param stdout string | nil
---@return string | nil
function M.parse_dbus_filename(stdout)
  if type(stdout) ~= "string" or stdout == "" then
    return nil
  end

  -- gdbus GVariant format: (<'/path/to/file.pdf'>,) or (<"/path/with 'quote'/file.pdf">,)
  local gv_idx = stdout:find("(<", 1, true)
  if gv_idx then
    local q_idx = gv_idx + 2
    local q_ch = stdout:sub(q_idx, q_idx)
    if q_ch == "'" or q_ch == '"' then
      local parsed = parse_quoted_string(stdout, q_idx, q_ch)
      if parsed and parsed ~= "" then
        return parsed
      end
    end
  end

  -- dbus-send --print-reply format: variant       string "/path/to/file.pdf"
  local _, str_end = stdout:find('string%s+"')
  if str_end then
    local parsed = parse_quoted_string(stdout, str_end, '"')
    if parsed and parsed ~= "" then
      return parsed
    end
  end

  return nil
end

---Locate an active Zathura D-Bus service displaying `pdf_path`.
---@param pdf_path string
---@param on_result fun(service: string | nil, pid: integer | nil)
local function find_matching_service(pdf_path, on_result)
  if type(pdf_path) ~= "string" or pdf_path == "" then
    on_result(nil, nil)
    return
  end

  if not M.has_dbus_session() then
    on_result(nil, nil)
    return
  end

  local tool = M.detect_dbus_tool()
  if not tool then
    on_result(nil, nil)
    return
  end

  local target_pdf = normalize_abs(pdf_path)
  local list_cmd = M.build_dbus_list_cmd(tool)

  local ok_list = pcall(vim.system, list_cmd, { text = true }, function(list_res)
    vim.schedule(function()
      if not list_res or list_res.code ~= 0 then
        on_result(nil, nil)
        return
      end

      local services = M.parse_dbus_services(list_res.stdout)
      if #services == 0 then
        on_result(nil, nil)
        return
      end

      local remaining = #services
      local resolved = false

      for _, service in ipairs(services) do
        local prop_cmd = M.build_dbus_filename_cmd(tool, service)
        local ok_prop = pcall(vim.system, prop_cmd, { text = true }, function(prop_res)
          vim.schedule(function()
            if resolved then
              return
            end
            if prop_res and prop_res.code == 0 then
              local fname = M.parse_dbus_filename(prop_res.stdout)
              if fname and same_file_path(fname, target_pdf) then
                resolved = true
                local pid = tonumber(service:match("PID%-(%d+)$"))
                on_result(service, pid)
                return
              end
            end
            remaining = remaining - 1
            if remaining <= 0 and not resolved then
              resolved = true
              on_result(nil, nil)
            end
          end)
        end)

        if not ok_prop then
          remaining = remaining - 1
          if remaining <= 0 and not resolved then
            resolved = true
            on_result(nil, nil)
          end
        end
      end
    end)
  end)

  if not ok_list then
    on_result(nil, nil)
  end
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
  if type(pdf_path) ~= "string" or pdf_path == "" then
    return false, "nuxifier.viewer.zathura.open: invalid pdf_path"
  end

  local avail, avail_err = M.is_available()
  if not avail then
    return false, avail_err
  end

  if not M.has_display() then
    return false, "no active graphical display (DISPLAY and WAYLAND_DISPLAY are unset)"
  end

  local cmd = M.build_open_cmd(pdf_path, opts)
  local ok_spawn, spawn_err = pcall(vim.system, cmd, { detach = true, text = true }, function() end)
  if not ok_spawn then
    return false, "failed to launch zathura: " .. tostring(spawn_err)
  end

  return true, nil
end

---Check asynchronously via D-Bus whether a Zathura instance already holds pdf_path.
---@param pdf_path string
---@param on_result fun(running: boolean)
function M.is_running(pdf_path, on_result)
  if type(on_result) ~= "function" then
    return
  end
  find_matching_service(pdf_path, function(service)
    on_result(service ~= nil)
  end)
end

---Trigger a reload if needed (Zathura auto-reloads on atomic file replacement).
---@param pdf_path string
---@return boolean ok
---@return string | nil err
function M.reload(pdf_path)
  if type(pdf_path) ~= "string" or pdf_path == "" then
    return false, "nuxifier.viewer.zathura.reload: invalid pdf_path"
  end

  if not M.has_dbus_session() then
    return false, "no active D-Bus session (DBUS_SESSION_BUS_ADDRESS is unset)"
  end

  local tool = M.detect_dbus_tool()
  if not tool then
    return false, "neither gdbus nor dbus-send found in PATH"
  end

  local norm_pdf = normalize_abs(pdf_path)
  find_matching_service(norm_pdf, function(service)
    if not service then
      return
    end
    local reload_cmd = M.build_dbus_reload_cmd(tool, service, norm_pdf)
    pcall(vim.system, reload_cmd, { text = true }, function() end)
  end)

  return true, nil
end

---Jump Zathura to the given TeX source location via SyncTeX forward search.
---@param pdf_path string
---@param tex_file string
---@param line integer
---@param col integer
---@return boolean ok
---@return string | nil err
function M.forward_sync(pdf_path, tex_file, line, col)
  if type(pdf_path) ~= "string" or pdf_path == "" then
    return false, "nuxifier.viewer.zathura.forward_sync: invalid pdf_path"
  end
  if type(tex_file) ~= "string" or tex_file == "" then
    return false, "nuxifier.viewer.zathura.forward_sync: invalid tex_file"
  end

  local avail, avail_err = M.is_available()
  if not avail then
    return false, avail_err
  end

  if not M.has_display() then
    return false, "no active graphical display (DISPLAY and WAYLAND_DISPLAY are unset)"
  end

  local cmd = M.build_forward_sync_cmd(pdf_path, tex_file, line, col)
  local ok_spawn, spawn_err = pcall(vim.system, cmd, { detach = true, text = true }, function() end)
  if not ok_spawn then
    return false, "failed to invoke zathura --synctex-forward: " .. tostring(spawn_err)
  end

  return true, nil
end

---Close the Zathura instance viewing pdf_path via D-Bus.
---@param pdf_path string
---@return boolean ok
---@return string | nil err
function M.close(pdf_path)
  if type(pdf_path) ~= "string" or pdf_path == "" then
    return false, "nuxifier.viewer.zathura.close: invalid pdf_path"
  end

  if not M.has_dbus_session() then
    return false, "no active D-Bus session (DBUS_SESSION_BUS_ADDRESS is unset)"
  end

  local tool = M.detect_dbus_tool()
  if not tool then
    return false, "neither gdbus nor dbus-send found in PATH"
  end

  find_matching_service(pdf_path, function(service)
    if not service then
      return
    end
    local close_cmd = M.build_dbus_close_cmd(tool, service)
    pcall(vim.system, close_cmd, { text = true }, function() end)
  end)

  return true, nil
end

return M
