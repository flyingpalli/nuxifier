---RAM-backed shadow workspace and kpathsea environment builder.

local config = require("nuxifier.config")

---@class NuxifierWorkspace
---@field project_hash string
---@field root_dir string Real project root directory.
---@field base_dir string Shadow root directory for this project.
---@field src_dir string Mirrored directory for unsaved buffers and synthetic entrypoints.
---@field build_dir string TeX -output-directory for aux, log, bcf, bbl, and staging pdf.
---@field fmt_dir string Cache directory for precompiled .fmt files.
---@field live_dir string Atomic preview directory read by the PDF viewer.
---@field using_shm boolean True when base_dir resides under /dev/shm.
---@field shadowed_files table<string, string> Map of real absolute path to shadow absolute path.

local M = {}

local DIR_MODE = 448 -- 0700 (owner-only inside shared /dev/shm)
local FILE_MODE = 420 -- 0644
local WS_CACHE_TTL_NS = 10 * 1e9

---@type table<string, { base_dir: string, using_shm: boolean, expires_ns: integer }>
local ws_ensure_cache = {}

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

---Return the relative path of `child` inside `parent`, or nil if `child` is not strictly under `parent`.
---@param parent string
---@param child string
---@return string | nil
local function relative_under(parent, child)
  local norm_parent = normalize_abs(parent)
  local norm_child = normalize_abs(child)
  local prefix = norm_parent == "/" and "/" or (norm_parent .. "/")
  if not vim.startswith(norm_child, prefix) then
    return nil
  end
  local rel = norm_child:sub(#prefix + 1)
  if rel == "" then
    return nil
  end
  return rel
end

---Create a directory and all missing parent directories using vim.uv.
---@param dir string
---@return boolean ok
---@return string | nil err
local function mkdir_p(dir)
  local norm = normalize_abs(dir)
  local stat = vim.uv.fs_stat(norm)
  if stat then
    if stat.type == "directory" then
      return true, nil
    end
    return false, "path exists and is not a directory: " .. norm
  end

  local missing = {}
  local cur = norm
  while cur and cur ~= "" do
    local st = vim.uv.fs_stat(cur)
    if st then
      if st.type ~= "directory" then
        return false, "ancestor path is not a directory: " .. cur
      end
      break
    end
    table.insert(missing, cur)
    local parent = vim.fs.dirname(cur)
    if not parent or parent == cur then
      break
    end
    cur = parent
  end

  for i = #missing, 1, -1 do
    local ok, err_msg, err_name = vim.uv.fs_mkdir(missing[i], DIR_MODE)
    if not ok then
      if err_name == "EEXIST" then
        local st = vim.uv.fs_stat(missing[i])
        if not st or st.type ~= "directory" then
          return false, "failed to create directory " .. missing[i] .. ": " .. tostring(err_msg)
        end
      else
        return false, "failed to create directory " .. missing[i] .. ": " .. tostring(err_msg)
      end
    end
  end

  return true, nil
end

---Write text content to a file using vim.uv.
---@param path string
---@param content string
---@return boolean ok
---@return string | nil err
local function write_file_sync(path, content)
  local parent = vim.fs.dirname(path)
  local ok_dir, err_dir = mkdir_p(parent)
  if not ok_dir then
    return false, err_dir
  end

  local fd, open_err = vim.uv.fs_open(path, "w", FILE_MODE)
  if not fd then
    return false, "failed to open " .. path .. ": " .. tostring(open_err)
  end

  local write_ok, write_err = true, nil
  if #content > 0 then
    local bytes, werr = vim.uv.fs_write(fd, content, 0)
    if not bytes then
      write_ok = false
      write_err = "failed to write " .. path .. ": " .. tostring(werr)
    end
  end

  local close_ok, close_err = vim.uv.fs_close(fd)
  if not write_ok then
    return false, write_err
  end
  if not close_ok then
    return false, "failed to close " .. path .. ": " .. tostring(close_err)
  end

  return true, nil
end

---Recursively remove a file or directory tree using vim.uv (never follows symlinks).
---@param path string
---@return boolean ok
---@return string | nil err
local function rm_rf(path)
  local norm = normalize_abs(path)
  if norm == "/" or norm == "" then
    return false, "refusing to remove root path"
  end

  local stat = vim.uv.fs_lstat(norm)
  if not stat then
    return true, nil
  end

  if stat.type ~= "directory" then
    local ok, err = vim.uv.fs_unlink(norm)
    if not ok then
      return false, "failed to remove " .. norm .. ": " .. tostring(err)
    end
    return true, nil
  end

  local handle, scan_err = vim.uv.fs_scandir(norm)
  if not handle then
    return false, "failed to scan " .. norm .. ": " .. tostring(scan_err)
  end

  while true do
    local name = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    local child = vim.fs.joinpath(norm, name)
    local ok, err = rm_rf(child)
    if not ok then
      return false, err
    end
  end

  local ok, rmdir_err, rmdir_name = vim.uv.fs_rmdir(norm)
  if not ok and rmdir_name == "ENOTEMPTY" then
    local retry_scan = vim.uv.fs_scandir(norm)
    if retry_scan then
      while true do
        local cname = vim.uv.fs_scandir_next(retry_scan)
        if not cname then
          break
        end
        rm_rf(vim.fs.joinpath(norm, cname))
      end
    end
    ok, rmdir_err = vim.uv.fs_rmdir(norm)
  end
  if not ok then
    return false, "failed to remove directory " .. norm .. ": " .. tostring(rmdir_err)
  end
  return true, nil
end

---Remove empty parent directories starting at `dir` and stopping before `stop_dir`.
---@param dir string
---@param stop_dir string
local function prune_empty_parents(dir, stop_dir)
  local norm_stop = normalize_abs(stop_dir)
  local cur = normalize_abs(dir)
  while cur ~= norm_stop and relative_under(norm_stop, cur) ~= nil do
    local ok = vim.uv.fs_rmdir(cur)
    if not ok then
      break
    end
    cur = vim.fs.dirname(cur)
  end
end

---Choose /dev/shm or the fallback cache directory based on availability and free space.
---@param cfg NuxifierConfig | nil
---@return string base_root
---@return boolean using_shm
function M.resolve_base_dir(cfg)
  local resolved_cfg = cfg or config.get()
  local shadow_cfg = resolved_cfg.shadow
  local fallback = normalize_abs(shadow_cfg.fallback_dir or vim.fs.joinpath(vim.fn.stdpath("cache"), "nuxifier"))

  if not shadow_cfg.prefer_shm then
    return fallback, false
  end

  local shm_dir = normalize_abs(shadow_cfg.shm_dir)
  local probe = nil
  local stat = vim.uv.fs_stat(shm_dir)
  if stat then
    if stat.type == "directory" and vim.uv.fs_access(shm_dir, "RWX") then
      probe = shm_dir
    end
  else
    local parent = vim.fs.dirname(shm_dir)
    if parent and parent ~= shm_dir then
      local pstat = vim.uv.fs_stat(parent)
      if pstat and pstat.type == "directory" and vim.uv.fs_access(parent, "RWX") then
        probe = parent
      end
    end
  end

  if not probe then
    return fallback, false
  end

  local fs_info = vim.uv.fs_statfs(probe)
  if not fs_info or not fs_info.bavail or not fs_info.bsize then
    return fallback, false
  end

  local free_mb = math.floor((fs_info.bavail * fs_info.bsize) / (1024 * 1024))
  if free_mb < shadow_cfg.min_shm_free_mb then
    return fallback, false
  end

  return shm_dir, true
end

---Create or reuse the shadow directory tree for a project.
---@param project NuxifierProject
---@param cfg NuxifierConfig | nil
---@return NuxifierWorkspace | nil ws
---@return string | nil err
function M.ensure(project, cfg)
  if type(project) ~= "table" or type(project.project_hash) ~= "string" or project.project_hash == "" then
    return nil, "nuxifier.shadow.ensure: invalid project.project_hash"
  end
  if type(project.root_dir) ~= "string" or project.root_dir == "" then
    return nil, "nuxifier.shadow.ensure: invalid project.root_dir"
  end

  local base_root, using_shm = M.resolve_base_dir(cfg)
  local base_dir = normalize_abs(vim.fs.joinpath(base_root, project.project_hash))
  local src_dir = vim.fs.joinpath(base_dir, "src")
  local build_dir = vim.fs.joinpath(base_dir, "build")
  local fmt_dir = vim.fs.joinpath(base_dir, "fmt")
  local live_dir = vim.fs.joinpath(base_dir, "live")

  local now = vim.uv.hrtime()
  local cached = ws_ensure_cache[base_dir]
  if not (cached and cached.using_shm == using_shm and now < cached.expires_ns and vim.uv.fs_stat(live_dir) ~= nil) then
    for _, dir in ipairs({ base_dir, src_dir, build_dir, fmt_dir, live_dir }) do
      local ok, err = mkdir_p(dir)
      if not ok then
        ws_ensure_cache[base_dir] = nil
        return nil, "nuxifier.shadow.ensure: " .. tostring(err)
      end
    end
    ws_ensure_cache[base_dir] = {
      base_dir = base_dir,
      using_shm = using_shm,
      expires_ns = now + WS_CACHE_TTL_NS,
    }
  end

  ---@type NuxifierWorkspace
  local ws = {
    project_hash = project.project_hash,
    root_dir = normalize_abs(project.root_dir),
    base_dir = base_dir,
    src_dir = src_dir,
    build_dir = build_dir,
    fmt_dir = fmt_dir,
    live_dir = live_dir,
    using_shm = using_shm,
    shadowed_files = {},
    synced_ticks = {},
  }
  return ws, nil
end

---Read lines for `abs_path` directly from a loaded Neovim buffer if available (no disk I/O).
---@param abs_path string
---@return string[] | nil lines
---@return boolean is_dirty
---@return integer | nil bufnr
function M.get_loaded_buffer_lines(abs_path)
  if type(abs_path) ~= "string" or abs_path == "" then
    return nil, false, nil
  end
  local target = normalize_abs(abs_path)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].buftype == "" then
      local raw = vim.api.nvim_buf_get_name(bufnr)
      if raw ~= "" and normalize_abs(raw) == target then
        local dirty = vim.bo[bufnr].modified == true
        if dirty then
          return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), true, bufnr
        end
        return nil, false, bufnr
      end
    end
  end
  return nil, false, nil
end

---Flush unsaved Neovim buffers belonging to the project into ws.src_dir.
---@param ws NuxifierWorkspace
---@param bufnrs integer[] | nil
---@param opts { skip_write_paths?: table<string, boolean> } | nil
---@return table<string, string> shadowed_files
---@return string | nil err
function M.sync_buffers(ws, bufnrs, opts)
  if vim.uv.fs_stat(ws.src_dir) == nil then
    local ok_src, err_src = mkdir_p(ws.src_dir)
    if not ok_src then
      return {}, "nuxifier.shadow.sync_buffers: " .. tostring(err_src)
    end
  end

  local prev_shadowed = ws.shadowed_files or {}
  local prev_ticks = ws.synced_ticks or {}
  local skip_write = type(opts) == "table" and opts.skip_write_paths or nil
  ---@type table<string, string>
  local new_shadowed = {}
  ---@type table<string, integer>
  local new_ticks = {}
  local targets = bufnrs or vim.api.nvim_list_bufs()

  for _, bufnr in ipairs(targets) do
    if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].buftype == "" then
      local raw_name = vim.api.nvim_buf_get_name(bufnr)
      if raw_name ~= "" then
        local real_path = normalize_abs(raw_name)
        local rel = relative_under(ws.root_dir, real_path)
        if rel then
          local shadow_path = normalize_abs(vim.fs.joinpath(ws.src_dir, rel))
          if vim.bo[bufnr].modified then
            local tick = vim.api.nvim_buf_get_changedtick(bufnr)
            local already_synced = (prev_ticks[real_path] == tick)
              and (prev_shadowed[real_path] == shadow_path)
              and (vim.uv.fs_stat(shadow_path) ~= nil)
            if not already_synced and not (skip_write and skip_write[real_path]) then
              local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
              local content = table.concat(lines, "\n") .. "\n"
              local ok_w, err_w = write_file_sync(shadow_path, content)
              if not ok_w then
                ws_ensure_cache[ws.base_dir] = nil
                return new_shadowed, "nuxifier.shadow.sync_buffers: " .. tostring(err_w)
              end
              new_ticks[real_path] = tick
            elseif already_synced then
              new_ticks[real_path] = tick
            end
            new_shadowed[real_path] = shadow_path
          else
            if prev_shadowed[real_path] or vim.uv.fs_stat(shadow_path) ~= nil then
              pcall(vim.uv.fs_unlink, shadow_path)
              prune_empty_parents(vim.fs.dirname(shadow_path), ws.src_dir)
            end
          end
        end
      end
    end
  end

  -- Remove any previously shadowed files whose buffers are no longer modified or loaded.
  for prev_real, prev_shadow in pairs(prev_shadowed) do
    if not new_shadowed[prev_real] then
      if vim.uv.fs_stat(prev_shadow) ~= nil then
        vim.uv.fs_unlink(prev_shadow)
        prune_empty_parents(vim.fs.dirname(prev_shadow), ws.src_dir)
      end
    end
  end

  ws.shadowed_files = new_shadowed
  ws.synced_ticks = new_ticks
  return new_shadowed, nil
end

---Write a synthetic TeX entrypoint inside ws.src_dir (for stripped preamble or partial builds).
---@param ws NuxifierWorkspace
---@param relpath string Relative path within ws.src_dir.
---@param lines string[]
---@return string | nil written_path
---@return string | nil err
function M.write_entrypoint(ws, relpath, lines)
  if type(relpath) ~= "string" or relpath == "" then
    return nil, "nuxifier.shadow.write_entrypoint: relpath must be a non-empty string"
  end
  if vim.startswith(relpath, "/") then
    return nil, "nuxifier.shadow.write_entrypoint: relpath must be relative: " .. relpath
  end

  local target = normalize_abs(vim.fs.joinpath(ws.src_dir, relpath))
  if not relative_under(ws.src_dir, target) then
    return nil, "nuxifier.shadow.write_entrypoint: relpath escapes src_dir: " .. relpath
  end

  local content = (#lines > 0) and (table.concat(lines, "\n") .. "\n") or ""
  local ok, err = write_file_sync(target, content)
  if not ok then
    return nil, "nuxifier.shadow.write_entrypoint: " .. tostring(err)
  end
  return target, nil
end

---Construct TEXINPUTS, BIBINPUTS, and BSTINPUTS for shadow-over-project resolution.
---@param ws NuxifierWorkspace
---@return table<string, string> env
function M.build_env(ws)
  local prefix = ws.src_dir .. "//:" .. ws.root_dir .. "//:"
  ---@param var_name string
  ---@return string
  local function with_existing(var_name)
    local existing = vim.env[var_name]
    if type(existing) == "string" and existing ~= "" then
      local has_default_slot = vim.startswith(existing, ":")
        or vim.endswith(existing, ":")
        or existing:find("::", 1, true) ~= nil
      if has_default_slot then
        return prefix .. existing
      end
      return prefix .. existing .. ":"
    end
    return prefix
  end

  local env = {
    TEXINPUTS = with_existing("TEXINPUTS"),
    BIBINPUTS = with_existing("BIBINPUTS"),
    BSTINPUTS = with_existing("BSTINPUTS"),
    -- Pin PDF metadata timestamps and /ID so byte-identical rebuilds skip redundant viewer reloads
    -- without setting FORCE_SOURCE_DATE=1 (which would overwrite \today with January 1, 1970).
    SOURCE_DATE_EPOCH = (type(vim.env.SOURCE_DATE_EPOCH) == "string" and vim.env.SOURCE_DATE_EPOCH ~= "")
        and vim.env.SOURCE_DATE_EPOCH
      or "0",
  }
  if type(vim.env.FORCE_SOURCE_DATE) == "string" and vim.env.FORCE_SOURCE_DATE ~= "" then
    env.FORCE_SOURCE_DATE = vim.env.FORCE_SOURCE_DATE
  end
  return env
end

---Ensure matching subdirectories exist under ws.build_dir for \include targets.
---@param ws NuxifierWorkspace
---@param relpaths string[]
---@return boolean ok
---@return string | nil err
function M.ensure_include_dirs(ws, relpaths)
  local ok_root, err_root = mkdir_p(ws.build_dir)
  if not ok_root then
    return false, "nuxifier.shadow.ensure_include_dirs: " .. tostring(err_root)
  end

  for _, raw in ipairs(relpaths or {}) do
    if type(raw) == "string" then
      local trimmed = vim.trim(raw)
      if trimmed ~= "" then
        local is_dir_hint = trimmed:sub(-1) == "/"
        local rel = trimmed
        if vim.startswith(rel, "/") then
          local converted = relative_under(ws.root_dir, rel)
          if not converted then
            return false, "nuxifier.shadow.ensure_include_dirs: path outside project root: " .. raw
          end
          rel = converted
        end

        local norm_rel = vim.fs.normalize(rel)
        if norm_rel == ".." or vim.startswith(norm_rel, "../") or norm_rel:find("/../", 1, true) then
          return false, "nuxifier.shadow.ensure_include_dirs: path escapes build_dir: " .. raw
        end

        local subdir = is_dir_hint and norm_rel or vim.fs.dirname(norm_rel)
        if subdir and subdir ~= "" and subdir ~= "." then
          local target = normalize_abs(vim.fs.joinpath(ws.build_dir, subdir))
          if not relative_under(ws.build_dir, target) then
            return false, "nuxifier.shadow.ensure_include_dirs: resolved dir escapes build_dir: " .. raw
          end
          local ok, err = mkdir_p(target)
          if not ok then
            return false, "nuxifier.shadow.ensure_include_dirs: " .. tostring(err)
          end
        end
      end
    end
  end

  return true, nil
end

---Remove transient files (and optionally cached .fmt files) from the shadow workspace.
---@param ws NuxifierWorkspace
---@param remove_fmt boolean | nil
---@return boolean ok
---@return string | nil err
function M.cleanup(ws, remove_fmt)
  if type(ws) ~= "table" or type(ws.base_dir) ~= "string" or ws.base_dir == "" then
    return false, "nuxifier.shadow.cleanup: invalid workspace"
  end

  local dirs = {
    ws.src_dir,
    ws.build_dir,
    vim.fs.joinpath(ws.base_dir, "build_a"),
    vim.fs.joinpath(ws.base_dir, "build_b"),
    vim.fs.joinpath(ws.base_dir, "warm"),
    vim.fs.joinpath(ws.base_dir, "draft_ipc"),
    ws.live_dir,
  }
  if remove_fmt then
    table.insert(dirs, ws.fmt_dir)
    table.insert(dirs, ws.base_dir)
  end

  for _, dir in ipairs(dirs) do
    if type(dir) == "string" and dir ~= "" then
      local norm_dir = normalize_abs(dir)
      local norm_base = normalize_abs(ws.base_dir)
      if norm_dir == norm_base or relative_under(norm_base, norm_dir) ~= nil then
        local ok, err = rm_rf(norm_dir)
        if not ok then
          return false, "nuxifier.shadow.cleanup: " .. tostring(err)
        end
      end
    end
  end

  ws_ensure_cache[normalize_abs(ws.base_dir)] = nil
  ws.shadowed_files = {}
  ws.synced_ticks = {}
  return true, nil
end

return M
