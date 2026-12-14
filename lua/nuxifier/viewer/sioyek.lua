---Sioyek PDF viewer adapter (MuPDF + OpenGL GPU rendering with native SyncTeX support).

local config = require("nuxifier.config")

---@type NuxifierViewerAdapter
local M = {
  name = "sioyek",
}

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

---Compare two paths directly or via realpath resolution.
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

---Check whether an X11 or Wayland display is active.
---@return boolean
function M.has_display()
  local display = vim.env.DISPLAY
  local wayland = vim.env.WAYLAND_DISPLAY
  return (type(display) == "string" and display ~= "") or (type(wayland) == "string" and wayland ~= "")
end

---Translate Zathura-style `%{input}` / `%{line}` / `%{column}` placeholders into Sioyek `%1` / `%2` placeholders.
---@param editor_cmd string | nil
---@return string | nil
function M.adapt_editor_command(editor_cmd)
  if type(editor_cmd) ~= "string" or editor_cmd == "" then
    return nil
  end
  local adapted = editor_cmd:gsub("%%{input}", "%%1"):gsub("%%{line}", "%%2"):gsub("%%{column}", "1")
  return adapted
end

---Build the command vector to open or focus `pdf_path` in Sioyek.
---@param pdf_path string
---@param opts NuxifierViewerOpenOpts | nil
---@return string[]
function M.build_open_cmd(pdf_path, opts)
  local cfg = config.get()
  local scfg = cfg.viewer and cfg.viewer.sioyek or {}
  local cmd = { "sioyek", "--reuse-window" }

  if type(opts) == "table" and opts.focus == false then
    table.insert(cmd, "--nofocus")
  end

  if type(scfg.extra_args) == "table" then
    for _, arg in ipairs(scfg.extra_args) do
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
    local adapted = M.adapt_editor_command(opts.editor_cmd)
    if adapted then
      table.insert(cmd, "--inverse-search")
      table.insert(cmd, adapted)
    end
  end

  table.insert(cmd, normalize_abs(pdf_path))
  return cmd
end

---Build the command vector to explicitly reload `pdf_path` in Sioyek.
---@param pdf_path string
---@return string[]
function M.build_reload_cmd(pdf_path)
  return {
    "sioyek",
    "--reuse-window",
    "--nofocus",
    "--execute-command",
    "reload",
    normalize_abs(pdf_path),
  }
end

---Build the command vector to execute SyncTeX forward search in Sioyek.
---@param pdf_path string
---@param tex_file string
---@param line integer
---@param _col integer | nil
---@return string[]
function M.build_forward_sync_cmd(pdf_path, tex_file, line, _col)
  local safe_line = math.max(1, math.floor(tonumber(line) or 1))
  return {
    "sioyek",
    "--reuse-window",
    "--forward-search-file",
    normalize_abs(tex_file),
    "--forward-search-line",
    tostring(safe_line),
    normalize_abs(pdf_path),
  }
end

---Check whether Sioyek can be launched in the current environment.
---@return boolean ok
---@return string | nil err
function M.is_available()
  if vim.fn.executable("sioyek") ~= 1 then
    return false, "sioyek executable not found in PATH"
  end
  if not M.has_display() then
    return false, "no graphical display (DISPLAY or WAYLAND_DISPLAY) detected"
  end
  return true, nil
end

---Open `pdf_path` in Sioyek (reusing any existing window).
---@param pdf_path string
---@param opts NuxifierViewerOpenOpts | nil
---@return boolean ok
---@return string | nil err
function M.open(pdf_path, opts)
  if type(pdf_path) ~= "string" or pdf_path == "" then
    return false, "nuxifier.viewer.sioyek.open: invalid pdf_path"
  end
  local avail, err = M.is_available()
  if not avail then
    return false, err
  end

  local cmd = M.build_open_cmd(pdf_path, opts)
  local ok_spawn, spawn_err = pcall(vim.system, cmd, { detach = true })
  if not ok_spawn then
    return false, "failed to launch sioyek: " .. tostring(spawn_err)
  end
  return true, nil
end

---Read a small `/proc/<pid>/...` file safely.
---@param path string
---@return string | nil
local function read_proc_file(path)
  local fd = vim.uv.fs_open(path, "r", 292) -- 0444
  if not fd then
    return nil
  end
  local data = vim.uv.fs_read(fd, 8192, 0)
  vim.uv.fs_close(fd)
  return data
end

---Check asynchronously whether a Sioyek instance already has `pdf_path` open via Linux `/proc`.
---@param pdf_path string
---@param on_result fun(running: boolean)
function M.is_running(pdf_path, on_result)
  if type(on_result) ~= "function" then
    return
  end
  if type(pdf_path) ~= "string" or pdf_path == "" or not M.has_display() then
    vim.schedule(function()
      on_result(false)
    end)
    return
  end

  local target = normalize_abs(pdf_path)
  local found = false
  local scan = vim.uv.fs_scandir("/proc")
  if scan then
    while true do
      local name, entry_type = vim.uv.fs_scandir_next(scan)
      if not name then
        break
      end
      if (entry_type == "directory" or entry_type == nil) and name:match("^%d+$") then
        local comm = read_proc_file("/proc/" .. name .. "/comm")
        if comm and vim.trim(comm) == "sioyek" then
          local cmdline = read_proc_file("/proc/" .. name .. "/cmdline") or ""
          for arg in cmdline:gmatch("[^%z]+") do
            if vim.startswith(arg, "/") and same_file_path(arg, target) then
              found = true
              break
            end
          end
          if found then
            break
          end
          -- Also check open file descriptors in case Sioyek opened `target` via --reuse-window.
          local fd_dir = "/proc/" .. name .. "/fd"
          local fd_scan = vim.uv.fs_scandir(fd_dir)
          if fd_scan then
            while true do
              local fd_name = vim.uv.fs_scandir_next(fd_scan)
              if not fd_name then
                break
              end
              local link = vim.uv.fs_readlink(fd_dir .. "/" .. fd_name)
              if type(link) == "string" and vim.startswith(link, "/") and same_file_path(link, target) then
                found = true
                break
              end
            end
          end
          if found then
            break
          end
        end
      end
    end
  end

  vim.schedule(function()
    on_result(found)
  end)
end

---Reload `pdf_path` in an open Sioyek window.
---@param pdf_path string
---@return boolean ok
---@return string | nil err
function M.reload(pdf_path)
  if type(pdf_path) ~= "string" or pdf_path == "" then
    return false, "nuxifier.viewer.sioyek.reload: invalid pdf_path"
  end
  local avail, err = M.is_available()
  if not avail then
    return false, err
  end
  local cmd = M.build_reload_cmd(pdf_path)
  local ok_spawn, spawn_err = pcall(vim.system, cmd, { detach = true })
  if not ok_spawn then
    return false, "failed to reload sioyek: " .. tostring(spawn_err)
  end
  return true, nil
end

---Jump Sioyek to `(tex_file, line, col)` via native SyncTeX forward search.
---@param pdf_path string
---@param tex_file string
---@param line integer
---@param col integer
---@return boolean ok
---@return string | nil err
function M.forward_sync(pdf_path, tex_file, line, col)
  if type(pdf_path) ~= "string" or pdf_path == "" then
    return false, "nuxifier.viewer.sioyek.forward_sync: invalid pdf_path"
  end
  if type(tex_file) ~= "string" or tex_file == "" then
    return false, "nuxifier.viewer.sioyek.forward_sync: invalid tex_file"
  end
  local avail, err = M.is_available()
  if not avail then
    return false, err
  end
  local cmd = M.build_forward_sync_cmd(pdf_path, tex_file, line, col)
  local ok_spawn, spawn_err = pcall(vim.system, cmd, { detach = true })
  if not ok_spawn then
    return false, "failed to run sioyek forward search: " .. tostring(spawn_err)
  end
  return true, nil
end

---Close the Sioyek window viewing `pdf_path`.
---@param pdf_path string
---@return boolean ok
---@return string | nil err
function M.close(pdf_path)
  if type(pdf_path) ~= "string" or pdf_path == "" then
    return false, "nuxifier.viewer.sioyek.close: invalid pdf_path"
  end
  local avail, err = M.is_available()
  if not avail then
    return false, err
  end
  local cmd = { "sioyek", "--reuse-window", "--execute-command", "quit", normalize_abs(pdf_path) }
  local ok_spawn, spawn_err = pcall(vim.system, cmd, { detach = true })
  if not ok_spawn then
    return false, "failed to close sioyek: " .. tostring(spawn_err)
  end
  return true, nil
end

return M
