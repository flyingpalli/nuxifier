---Preamble analysis, recursive dependency hashing, and .fmt format dumping for pdfLaTeX.

local config = require("nuxifier.config")
local shadow = require("nuxifier.shadow")

---@class NuxifierPreamblePlan
---@field supported boolean True if a .fmt dump can be attempted for this document.
---@field reason string | nil Reason when supported is false (e.g. non-pdflatex engine, unsafe class).
---@field hash string | nil Deterministic SHA-256 hash of engine, dumped lines, and local dependencies.
---@field split_line integer 1-indexed line where the dynamic tail preamble or \begin{document} begins.
---@field document_line integer 1-indexed line of \begin{document}.
---@field dumped_lines string[] Lines included in the .fmt dump.
---@field tail_lines string[] Preamble lines executed dynamically on each compile.
---@field dependencies string[] Resolved local \input, \include, .sty, and .cls file paths.
---@field fmt_path string | nil Target .fmt path inside ws.fmt_dir.
---@field strategy "mylatexformat" | "native" | nil Preferred dump strategy for this plan.
---@field optimistic_split_line integer | nil Native fallback split line quarantining only hard-unsafe packages.
---@field conservative_split_line integer | nil Native fallback split line quarantining all unsafe_packages.
---@field has_user_endofdump boolean | nil True if the source preamble contains an explicit \endofdump command.

---@class NuxifierFormatResult
---@field ok boolean
---@field fmt_path string | nil
---@field cached boolean
---@field duration_ms number
---@field log_path string | nil
---@field err string | nil
---@field cancelled boolean | nil
---@field skip_padding boolean | nil
---@field effective_split_line integer | nil

local M = {}

local DIR_MODE = 448 -- 0700
local FILE_MODE = 420 -- 0644
local MAX_DEPENDENCY_FILES = 512
local VERSION_PROBE_TIMEOUT_MS = 2000

---Packages that reliably break native `\dump` (even when `optimistic_dump` is enabled).
---@type table<string, boolean>
local HARD_UNSAFE_SET = {
  biblatex = true,
  minted = true,
}

---@type table<string, table<string, string>>
local poisoned = {}

---@type table<string, table<string, string>>
local verified_fmts = {}

---@type table<string, table<string, { kind: "native", split_line: integer, fmt_path: string }>>
local smart_fallback_strategy = {}

---@type table<string, { sig: string, version: string }>
local engine_version_cache = {}

---@type table<string, { preamble_sig: string, dep_sigs: table<string, string>, plan: NuxifierPreamblePlan }>
local plan_cache = {}

---@type boolean | nil
local mylatexformat_available = nil

local tmp_dump_seq = 0

---Safely stop and close a libuv timer or handle.
---@param handle uv.uv_handle_t | nil
local function close_handle(handle)
  if not handle then
    return
  end
  if not handle:is_closing() then
    if handle.stop then
      pcall(handle.stop, handle)
    end
    pcall(handle.close, handle)
  end
end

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

---Check whether `child` equals `parent` or resides inside `parent`.
---@param parent string
---@param child string
---@return boolean
local function is_path_under(parent, child)
  local norm_parent = normalize_abs(parent)
  local norm_child = normalize_abs(child)
  if norm_child == norm_parent then
    return true
  end
  local prefix = norm_parent == "/" and "/" or (norm_parent .. "/")
  return vim.startswith(norm_child, prefix)
end

---Create a directory and any missing ancestors using vim.uv.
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
    if not ok and err_name ~= "EEXIST" then
      return false, "failed to create directory " .. missing[i] .. ": " .. tostring(err_msg)
    end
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
    local ok, err = rm_rf(vim.fs.joinpath(norm, name))
    if not ok then
      return false, err
    end
  end

  local ok, rmdir_err = vim.uv.fs_rmdir(norm)
  if not ok then
    return false, "failed to remove directory " .. norm .. ": " .. tostring(rmdir_err)
  end
  return true, nil
end

---Write text content asynchronously via vim.uv without blocking the UI thread.
---@param path string
---@param content string
---@param cb fun(ok: boolean, err: string | nil)
local function write_file_async(path, content, cb)
  local ok_dir, dir_err = mkdir_p(vim.fs.dirname(path))
  if not ok_dir then
    vim.schedule(function()
      cb(false, dir_err)
    end)
    return
  end

  vim.uv.fs_open(path, "w", FILE_MODE, function(open_err, fd)
    if open_err or not fd then
      vim.schedule(function()
        cb(false, "failed to open " .. path .. ": " .. tostring(open_err))
      end)
      return
    end

    local total = #content
    local offset = 0

    local function write_next()
      if offset >= total then
        vim.uv.fs_close(fd, function(close_err)
          vim.schedule(function()
            if close_err then
              cb(false, "failed to close " .. path .. ": " .. tostring(close_err))
            else
              cb(true, nil)
            end
          end)
        end)
        return
      end

      local slice = (offset == 0) and content or content:sub(offset + 1)
      vim.uv.fs_write(fd, slice, offset, function(write_err, written)
        if write_err or not written then
          vim.uv.fs_close(fd, function()
            vim.schedule(function()
              cb(false, "failed to write " .. path .. ": " .. tostring(write_err))
            end)
          end)
          return
        end
        offset = offset + written
        write_next()
      end)
    end

    write_next()
  end)
end

---Strip an unescaped TeX comment (`%...`) from a single line.
---@param line string
---@return string
local function strip_tex_comment(line)
  local i = 1
  local len = #line
  while i <= len do
    local pct = line:find("%", i, true)
    if not pct then
      return line
    end
    local bs = 0
    local j = pct - 1
    while j >= 1 and line:byte(j) == 92 do
      bs = bs + 1
      j = j - 1
    end
    if bs % 2 == 0 then
      return line:sub(1, pct - 1)
    end
    i = pct + 1
  end
  return line
end

---Hash an array of arbitrary strings safely via vim.fn.sha256 without NUL-byte E976 errors.
---@param chunks string[]
---@return string
local function sha256_chunks(chunks)
  local encoded = {}
  for _, chunk in ipairs(chunks) do
    local safe = tostring(chunk):gsub("\\", "\\\\"):gsub("%z", "\\x00")
    table.insert(encoded, string.format("%d:%s", #safe, safe))
  end
  return vim.fn.sha256(table.concat(encoded, "|"))
end

---Return the loaded Neovim buffer number for an absolute file path, if any.
---@param abs_path string
---@return integer | nil
local function find_loaded_buf(abs_path)
  local target = normalize_abs(abs_path)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
      local name = vim.api.nvim_buf_get_name(bufnr)
      if name ~= "" and normalize_abs(name) == target then
        return bufnr
      end
    end
  end
  return nil
end

---Read raw file bytes from disk via vim.uv.
---@param abs_path string
---@return string | nil
local function read_disk_bytes(abs_path)
  local fd = vim.uv.fs_open(abs_path, "r", FILE_MODE)
  if not fd then
    return nil
  end
  local stat = vim.uv.fs_fstat(fd)
  if not stat or stat.type ~= "file" then
    vim.uv.fs_close(fd)
    return nil
  end
  local data = ""
  if stat.size > 0 then
    data = vim.uv.fs_read(fd, stat.size, 0) or ""
  end
  vim.uv.fs_close(fd)
  return data
end

---Read file content preferring a dirty Neovim buffer, then disk, then an unmodified loaded buffer.
---@param abs_path string
---@return string | nil
local function read_content_prefer_buf(abs_path)
  local norm = normalize_abs(abs_path)
  local bufnr = find_loaded_buf(norm)
  if bufnr and vim.bo[bufnr].modified then
    local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    return table.concat(buf_lines, "\n") .. "\n"
  end

  local disk = read_disk_bytes(norm)
  if disk ~= nil then
    return disk
  end

  if bufnr then
    local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    return table.concat(buf_lines, "\n") .. "\n"
  end

  return nil
end

---Read file lines preferring a dirty Neovim buffer, then disk, then an unmodified loaded buffer.
---@param abs_path string
---@return string[] | nil
local function read_lines_prefer_buf(abs_path)
  local norm = normalize_abs(abs_path)
  local bufnr = find_loaded_buf(norm)
  if bufnr and vim.bo[bufnr].modified then
    return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  end

  local disk = read_disk_bytes(norm)
  if disk ~= nil then
    if disk == "" then
      return {}
    end
    local stripped = disk:gsub("\n$", "")
    local lines = vim.split(stripped, "\n", { plain = true })
    for idx, line in ipairs(lines) do
      if line:sub(-1) == "\r" then
        lines[idx] = line:sub(1, -2)
      end
    end
    return lines
  end

  if bufnr then
    return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  end

  return nil
end

---Check whether a file exists as a loaded buffer or as a regular file on disk.
---@param abs_path string
---@return boolean
local function file_exists_prefer_buf(abs_path)
  local norm = normalize_abs(abs_path)
  if find_loaded_buf(norm) ~= nil then
    return true
  end
  local st = vim.uv.fs_stat(norm)
  return st ~= nil and st.type == "file"
end

---Compute a file stat signature for cache invalidation.
---@param path string
---@return string | nil
local function stat_signature(path)
  local st = vim.uv.fs_stat(path)
  if not st or st.type ~= "file" then
    return nil
  end
  local sec = st.mtime and st.mtime.sec or 0
  local nsec = st.mtime and st.mtime.nsec or 0
  return string.format("%d:%d:%d", st.size or 0, sec, nsec)
end

---Return resolved engine executable path and its cached version first line.
---@param engine string
---@return string exepath
---@return string version_line
local function get_engine_metadata(engine)
  local exepath = vim.fn.exepath(engine)
  if exepath == "" then
    return "", ""
  end

  local norm_exe = normalize_abs(exepath)
  local sig = stat_signature(norm_exe) or ""
  local cached = engine_version_cache[norm_exe]
  if cached and cached.sig == sig then
    return norm_exe, cached.version
  end

  local version_line = ""
  local ok_sys, res = pcall(function()
    return vim.system({ norm_exe, "--version" }, { text = true }):wait(VERSION_PROBE_TIMEOUT_MS)
  end)
  if ok_sys and res then
    local out = (res.stdout and res.stdout ~= "" and res.stdout) or (res.stderr or "")
    version_line = vim.trim((vim.split(out, "\n", { plain = true })[1] or ""):gsub("\r$", ""))
  end

  engine_version_cache[norm_exe] = {
    sig = sig,
    version = version_line,
  }
  return norm_exe, version_line
end

---Asynchronously warm the cached `<engine> --version` metadata without blocking the UI thread.
---@param engine string
---@param on_done fun(exepath: string, version_line: string)
function M.warm_engine_version_async(engine, on_done)
  local exepath = vim.fn.exepath(engine)
  if exepath == "" then
    vim.schedule(function()
      on_done("", "")
    end)
    return
  end

  local norm_exe = normalize_abs(exepath)
  local sig = stat_signature(norm_exe) or ""
  local cached = engine_version_cache[norm_exe]
  if cached and cached.sig == sig then
    vim.schedule(function()
      on_done(norm_exe, cached.version)
    end)
    return
  end

  local done = false
  local timer = vim.uv.new_timer()
  local proc

  local function finish(version_line)
    if done then
      return
    end
    done = true
    close_handle(timer)
    timer = nil
    engine_version_cache[norm_exe] = {
      sig = sig,
      version = version_line,
    }
    vim.schedule(function()
      on_done(norm_exe, version_line)
    end)
  end

  local ok_spawn, obj = pcall(vim.system, { norm_exe, "--version" }, { text = true, detach = true }, function(res)
    local out = (res and res.stdout and res.stdout ~= "" and res.stdout) or (res and res.stderr or "")
    local first_line = vim.trim((vim.split(out, "\n", { plain = true })[1] or ""):gsub("\r$", ""))
    finish(first_line)
  end)

  if not ok_spawn then
    finish("")
    return
  end
  proc = obj

  if timer then
    timer:start(VERSION_PROBE_TIMEOUT_MS, 0, function()
      close_handle(timer)
      timer = nil
      if not done and proc and type(proc.pid) == "number" and proc.pid > 1 then
        pcall(vim.uv.kill, -proc.pid, "sigkill")
      end
      finish("")
    end)
  end
end

---Asynchronously probe whether `mylatexformat.ltx` is installed via `kpsewhich`.
---@param on_done fun(available: boolean)
local function check_mylatexformat_async(on_done)
  if mylatexformat_available ~= nil then
    vim.schedule(function()
      on_done(mylatexformat_available)
    end)
    return
  end

  if vim.fn.executable("kpsewhich") ~= 1 then
    mylatexformat_available = false
    vim.schedule(function()
      on_done(false)
    end)
    return
  end

  local ok_spawn = pcall(vim.system, { "kpsewhich", "mylatexformat.ltx" }, { text = true, timeout = 5000 }, function(res)
    local avail = (res and res.code == 0 and vim.trim(res.stdout or "") ~= "")
    mylatexformat_available = avail
    vim.schedule(function()
      on_done(avail)
    end)
  end)

  if not ok_spawn then
    mylatexformat_available = false
    vim.schedule(function()
      on_done(false)
    end)
  end
end

---Join comment-stripped lines `1 .. max_line` and return joined text plus 1-indexed line start offsets.
---@param lines string[]
---@param max_line integer
---@return string joined
---@return integer[] line_starts
local function join_code_with_offsets(lines, max_line)
  local parts = {}
  local line_starts = {}
  local offset = 1
  for i = 1, max_line do
    line_starts[i] = offset
    local clean = strip_tex_comment((lines[i] or ""):gsub("\r$", ""))
    parts[i] = clean
    offset = offset + #clean + 1
  end
  return table.concat(parts, "\n"), line_starts
end

---Map a 1-indexed byte offset in `joined` back to its 1-indexed line number.
---@param line_starts integer[]
---@param offset integer
---@return integer
local function offset_to_line(line_starts, offset)
  local lo = 1
  local hi = #line_starts
  local ans = 1
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if line_starts[mid] <= offset then
      ans = mid
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  return ans
end

---Parse optional `[...]` followed by mandatory `{...}` starting at byte `pos` in `text`.
---@param text string
---@param pos integer
---@return string | nil inner
---@return integer next_pos
local function parse_opt_and_brace_arg(text, pos)
  local len = #text
  local p = pos
  while p <= len and text:sub(p, p):match("%s") do
    p = p + 1
  end
  if p <= len and text:sub(p, p) == "[" then
    local _, close_opt = text:find("%b[]", p)
    if not close_opt then
      return nil, pos
    end
    p = close_opt + 1
    while p <= len and text:sub(p, p):match("%s") do
      p = p + 1
    end
  end
  if p <= len and text:sub(p, p) == "{" then
    local _, close_brace = text:find("%b{}", p)
    if close_brace then
      return text:sub(p + 1, close_brace - 1), close_brace + 1
    end
  end
  return nil, pos
end

---Check whether byte `idx` in `text` is preceded by an odd number of backslashes (making `\\cmd` escaped).
---@param text string
---@param idx integer
---@return boolean
local function is_escaped_backslash(text, idx)
  local bs = 0
  local j = idx - 1
  while j >= 1 and text:byte(j) == 92 do
    bs = bs + 1
    j = j - 1
  end
  return (bs % 2) == 1
end

---Extract the document class name from comment-stripped preamble text.
---@param text string
---@return string | nil
local function extract_documentclass(text)
  local pos = 1
  local len = #text
  while pos <= len do
    local s, e = text:find("\\documentclass%f[%A]", pos)
    if not s then
      return nil
    end
    if is_escaped_backslash(text, s) then
      pos = e + 1
    else
      local inner, next_pos = parse_opt_and_brace_arg(text, e + 1)
      if inner then
        local cls = vim.trim(inner):gsub("%.cls$", "")
        if cls ~= "" then
          return cls
        end
        pos = next_pos
      else
        pos = e + 1
      end
    end
  end
  return nil
end

---Find the 1-indexed line of the first uncommented `\begin{document}`.
---@param lines string[]
---@return integer | nil
local function find_document_line(lines)
  for i, line in ipairs(lines) do
    local code = strip_tex_comment((line or ""):gsub("\r$", ""))
    if code:find("\\begin%s*{%s*document%s*}") then
      return i
    end
  end
  return nil
end

---Check whether a line matches the configured explicit end-of-dump marker.
---@param line string
---@param marker string
---@return boolean
local function matches_marker(line, marker)
  local trimmed_marker = vim.trim(marker)
  if trimmed_marker == "" then
    return false
  end
  local trimmed_line = vim.trim((line or ""):gsub("\r$", ""))
  if trimmed_line == trimmed_marker then
    return true
  end
  return vim.startswith(trimmed_line, trimmed_marker .. " ") or vim.startswith(trimmed_line, trimmed_marker .. "\t")
end

local extract_dependency_refs
local resolve_dependency_target

---Check whether comment-stripped TeX text loads any package in `unsafe_set` or bibliography commands.
---@param text string
---@param unsafe_set table<string, boolean>
---@return boolean
local function text_has_unsafe_command(text, unsafe_set)
  local pos = 1
  local len = #text
  while pos <= len do
    local s, e = text:find("\\[%a]+", pos)
    if not s then
      break
    end
    local cmd = text:sub(s, e)
    pos = e + 1
    if not is_escaped_backslash(text, s) then
      if cmd == "\\usepackage" or cmd == "\\RequirePackage" or cmd == "\\RequirePackageWithOptions" then
        local inner, next_pos = parse_opt_and_brace_arg(text, pos)
        if inner then
          for raw_pkg in inner:gmatch("[^,]+") do
            local pkg = vim.trim(raw_pkg):gsub("%.sty$", "")
            if unsafe_set[pkg] then
              return true
            end
          end
          pos = next_pos
        end
      elseif cmd == "\\addbibresource" or cmd == "\\bibliography" then
        return true
      end
    end
  end
  return false
end

---Find the first line index in `1 .. (document_line - 1)` referencing an unsafe package or bibliography command.
---@param lines string[]
---@param document_line integer
---@param unsafe_packages string[]
---@param root_dir string | nil
---@return integer | nil
local function find_first_unsafe_line(lines, document_line, unsafe_packages, root_dir)
  local max_line = document_line - 1
  if max_line < 1 then
    return nil
  end

  local unsafe_set = {}
  for _, pkg in ipairs(unsafe_packages or {}) do
    local trimmed = vim.trim(pkg)
    if trimmed ~= "" then
      unsafe_set[trimmed] = true
    end
  end

  local norm_root = (type(root_dir) == "string" and root_dir ~= "") and normalize_abs(root_dir) or nil
  local dep_memo = {}
  local dep_walk_count = 0

  ---@param abs_path string
  ---@param visiting table<string, boolean>
  ---@return boolean
  local function dep_is_unsafe(abs_path, visiting)
    if dep_memo[abs_path] ~= nil then
      return dep_memo[abs_path]
    end
    if visiting[abs_path] or dep_walk_count >= MAX_DEPENDENCY_FILES then
      return false
    end
    visiting[abs_path] = true
    dep_walk_count = dep_walk_count + 1

    local dep_lines = read_lines_prefer_buf(abs_path)
    if not dep_lines or #dep_lines == 0 then
      visiting[abs_path] = nil
      dep_memo[abs_path] = false
      return false
    end

    local dep_joined = join_code_with_offsets(dep_lines, #dep_lines)
    if text_has_unsafe_command(dep_joined, unsafe_set) then
      visiting[abs_path] = nil
      dep_memo[abs_path] = true
      return true
    end

    if norm_root then
      local cur_dir = vim.fs.dirname(abs_path)
      for _, ref in ipairs(extract_dependency_refs(dep_lines)) do
        local resolved = resolve_dependency_target(norm_root, cur_dir, ref)
        if resolved and dep_is_unsafe(resolved, visiting) then
          visiting[abs_path] = nil
          dep_memo[abs_path] = true
          return true
        end
      end
    end

    visiting[abs_path] = nil
    dep_memo[abs_path] = false
    return false
  end

  local joined, line_starts = join_code_with_offsets(lines, max_line)
  local first_line = nil

  ---@param candidate_line integer
  local function record_line(candidate_line)
    if not first_line or candidate_line < first_line then
      first_line = candidate_line
    end
  end

  -- Check direct and transitive (\input / local .sty / .cls) unsafe packages and bibliography commands.
  local pos = 1
  local len = #joined
  while pos <= len do
    local s, e = joined:find("\\[%a]+", pos)
    if not s then
      break
    end
    local cmd = joined:sub(s, e)
    pos = e + 1
    if not is_escaped_backslash(joined, s) then
      if cmd == "\\usepackage" or cmd == "\\RequirePackage" or cmd == "\\RequirePackageWithOptions" then
        local inner, next_pos = parse_opt_and_brace_arg(joined, pos)
        if inner then
          local cmd_line = offset_to_line(line_starts, s)
          for raw_pkg in inner:gmatch("[^,]+") do
            local pkg = vim.trim(raw_pkg):gsub("%.sty$", "")
            if unsafe_set[pkg] then
              record_line(cmd_line)
              break
            elseif norm_root and pkg ~= "" then
              local resolved = resolve_dependency_target(norm_root, norm_root, { kind = "sty", target = pkg })
              if resolved and dep_is_unsafe(resolved, {}) then
                record_line(cmd_line)
                break
              end
            end
          end
          pos = next_pos
        end
      elseif cmd == "\\addbibresource" or cmd == "\\bibliography" then
        record_line(offset_to_line(line_starts, s))
      elseif norm_root and (cmd == "\\input" or cmd == "\\include" or cmd == "\\InputIfFileExists") then
        local cmd_line = offset_to_line(line_starts, s)
        local p = pos
        while p <= len and joined:sub(p, p):match("%s") do
          p = p + 1
        end
        local target_arg = nil
        if p <= len and joined:sub(p, p) == "{" then
          local _, close_brace = joined:find("%b{}", p)
          if close_brace then
            target_arg = vim.trim(joined:sub(p + 1, close_brace - 1))
            pos = close_brace + 1
          end
        elseif cmd == "\\input" and p <= len then
          if joined:sub(p, p) == '"' then
            local close_q = joined:find('"', p + 1, true)
            if close_q then
              target_arg = vim.trim(joined:sub(p + 1, close_q - 1))
              pos = close_q + 1
            end
          else
            local raw = joined:match("^([^%s{}\\]+)", p)
            if raw and raw ~= "" then
              target_arg = raw
              pos = p + #raw
            end
          end
        end
        if target_arg and target_arg ~= "" then
          local resolved = resolve_dependency_target(norm_root, norm_root, { kind = "tex", target = target_arg })
          if resolved and dep_is_unsafe(resolved, {}) then
            record_line(cmd_line)
          end
        end
      elseif norm_root and (cmd == "\\documentclass" or cmd == "\\LoadClass" or cmd == "\\LoadClassWithOptions") then
        local inner, next_pos = parse_opt_and_brace_arg(joined, pos)
        if inner then
          local cls = vim.trim(inner)
          if cls ~= "" then
            local resolved = resolve_dependency_target(norm_root, norm_root, { kind = "cls", target = cls })
            if resolved and dep_is_unsafe(resolved, {}) then
              record_line(offset_to_line(line_starts, s))
            end
          end
          pos = next_pos
        end
      end
    end
  end

  return first_line
end

---Find the first uncommented `\endofdump` command in lines `1 .. (document_line - 1)`.
---@param lines string[]
---@param document_line integer
---@return integer | nil
local function find_user_endofdump_line(lines, document_line)
  for i = 1, document_line - 1 do
    local code = strip_tex_comment((lines[i] or ""):gsub("\r$", ""))
    local s = code:find("\\endofdump%f[%A]")
    if s and not is_escaped_backslash(code, s) then
      return i
    end
  end
  return nil
end

---Count non-blank, non-comment TeX lines in `lines[1..limit]`.
---@param lines string[]
---@param limit integer | nil
---@return integer
local function count_non_comment_lines(lines, limit)
  local count = 0
  local n = limit or #lines
  for i = 1, math.min(#lines, n) do
    local code = vim.trim(strip_tex_comment((lines[i] or ""):gsub("\r$", "")))
    if code ~= "" then
      count = count + 1
    end
  end
  return count
end

---Filter `unsafe_packages` down to packages in `HARD_UNSAFE_SET`.
---@param unsafe_packages string[] | nil
---@return string[]
local function filter_hard_unsafe_packages(unsafe_packages)
  local out = {}
  for _, pkg in ipairs(unsafe_packages or {}) do
    local trimmed = vim.trim(pkg)
    if HARD_UNSAFE_SET[trimmed] then
      table.insert(out, trimmed)
    end
  end
  return out
end

---Perform pure-Lua structural preamble analysis without invoking external subprocesses.
---@param project NuxifierProject
---@param lines string[]
---@param cfg NuxifierConfig
---@return { supported: boolean, reason: string | nil, split_line: integer, document_line: integer, dumped_lines: string[], tail_lines: string[], strategy: "mylatexformat" | "native" | nil, optimistic_split_line: integer | nil, conservative_split_line: integer | nil, has_user_endofdump: boolean }
local function analyze_structure(project, lines, cfg)
  local preamble_cfg = cfg.preamble
  local src_lines = lines or {}
  local document_line = find_document_line(src_lines)

  ---@param reason string
  ---@param split_line integer | nil
  local function reject(reason, split_line)
    return {
      supported = false,
      reason = reason,
      split_line = split_line or document_line or 1,
      document_line = document_line or 0,
      dumped_lines = {},
      tail_lines = {},
      strategy = nil,
      optimistic_split_line = nil,
      conservative_split_line = nil,
      has_user_endofdump = false,
    }
  end

  if not preamble_cfg.enabled or preamble_cfg.mode == "off" then
    return reject("preamble precompilation is disabled in config")
  end

  if type(project) ~= "table" or project.engine ~= "pdflatex" then
    return reject("engine does not support pdftex -ini .fmt dumping")
  end

  if not document_line then
    return reject("no \\begin{document} found", 1)
  end

  if document_line <= 1 then
    return reject("no preamble lines precede \\begin{document}", 1)
  end

  -- Check \documentclass against preamble.unsafe_classes (including beamer and standalone).
  local joined_preamble = join_code_with_offsets(src_lines, document_line)
  local doc_class = extract_documentclass(joined_preamble)
  if doc_class then
    for _, unsafe_cls in ipairs(preamble_cfg.unsafe_classes or {}) do
      if doc_class == vim.trim(unsafe_cls) then
        return reject("unsafe document class for .fmt dumping: " .. doc_class, document_line)
      end
    end
  end

  local marker_line = nil
  local marker = preamble_cfg.marker or ""
  if marker ~= "" then
    for i = 1, document_line - 1 do
      if matches_marker(src_lines[i], marker) then
        marker_line = i
        break
      end
    end
  end

  local user_endofdump_line = find_user_endofdump_line(src_lines, document_line)
  local mode = preamble_cfg.mode or "smart"
  local split_line = document_line
  local dumped_end
  local strategy
  local optimistic_split_line = nil
  local conservative_split_line = nil
  local has_user_endofdump = false

  if mode == "auto" then
    strategy = "native"
    if marker_line then
      split_line = marker_line + 1
    else
      local unsafe_line = find_first_unsafe_line(src_lines, document_line, preamble_cfg.unsafe_packages, project.root_dir)
      if unsafe_line then
        split_line = unsafe_line
      end
    end
    dumped_end = split_line - 1
  elseif mode == "mylatexformat" then
    strategy = "mylatexformat"
    if user_endofdump_line then
      has_user_endofdump = true
      split_line = user_endofdump_line + 1
      dumped_end = user_endofdump_line - 1
    else
      split_line = document_line
      dumped_end = document_line - 1
    end
    conservative_split_line =
      find_first_unsafe_line(src_lines, document_line, preamble_cfg.unsafe_packages, project.root_dir)
      or document_line
  else
    -- mode == "smart": respect explicit user marker via native \dump; otherwise prefer mylatexformat
    -- with automatic fallback to optimistic and conservative native prefix-split dumps.
    if marker_line then
      strategy = "native"
      split_line = marker_line + 1
      dumped_end = split_line - 1
    else
      strategy = "mylatexformat"
      if user_endofdump_line then
        has_user_endofdump = true
        split_line = user_endofdump_line + 1
        dumped_end = user_endofdump_line - 1
      else
        split_line = document_line
        dumped_end = document_line - 1
      end
      conservative_split_line =
        find_first_unsafe_line(src_lines, document_line, preamble_cfg.unsafe_packages, project.root_dir)
        or document_line
      if preamble_cfg.optimistic_dump ~= false then
        local hard_unsafe = filter_hard_unsafe_packages(preamble_cfg.unsafe_packages)
        optimistic_split_line =
          find_first_unsafe_line(src_lines, document_line, hard_unsafe, project.root_dir)
          or document_line
      end
    end
  end

  local dumped_lines = {}
  for i = 1, dumped_end do
    table.insert(dumped_lines, src_lines[i])
  end

  local tail_lines = {}
  for i = split_line, document_line - 1 do
    table.insert(tail_lines, src_lines[i])
  end

  local non_comment_count = count_non_comment_lines(dumped_lines)
  local min_safe = preamble_cfg.min_safe_lines or 1
  if #dumped_lines == 0 or non_comment_count == 0 or non_comment_count < min_safe then
    return reject(
      string.format("fewer than min_safe_lines (%d) non-comment preamble lines before split", min_safe),
      split_line
    )
  end

  return {
    supported = true,
    reason = nil,
    split_line = split_line,
    document_line = document_line,
    dumped_lines = dumped_lines,
    tail_lines = tail_lines,
    strategy = strategy,
    optimistic_split_line = optimistic_split_line,
    conservative_split_line = conservative_split_line,
    has_user_endofdump = has_user_endofdump,
  }
end

---Extract local dependency reference candidates from TeX source lines.
---@param lines string[]
---@return { kind: "tex" | "sty" | "cls", target: string }[]
extract_dependency_refs = function(lines)
  local refs = {}
  if type(lines) ~= "table" or #lines == 0 then
    return refs
  end

  local joined = join_code_with_offsets(lines, #lines)
  local pos = 1
  local len = #joined

  while pos <= len do
    local s, e = joined:find("\\[%a]+", pos)
    if not s then
      break
    end
    local cmd = joined:sub(s, e)
    pos = e + 1

    if not is_escaped_backslash(joined, s) then
      if cmd == "\\input" or cmd == "\\include" or cmd == "\\InputIfFileExists" then
        local p = pos
        while p <= len and joined:sub(p, p):match("%s") do
          p = p + 1
        end
        if p <= len and joined:sub(p, p) == "{" then
          local _, close_brace = joined:find("%b{}", p)
          if close_brace then
            local arg = vim.trim(joined:sub(p + 1, close_brace - 1))
            if arg ~= "" then
              table.insert(refs, { kind = "tex", target = arg })
            end
            pos = close_brace + 1
          end
        elseif cmd == "\\input" and p <= len then
          -- Support plain TeX `\input filename` (or quoted `\input "file name"`).
          if joined:sub(p, p) == '"' then
            local close_q = joined:find('"', p + 1, true)
            if close_q then
              local arg = vim.trim(joined:sub(p + 1, close_q - 1))
              if arg ~= "" then
                table.insert(refs, { kind = "tex", target = arg })
              end
              pos = close_q + 1
            end
          else
            local raw = joined:match("^([^%s{}\\]+)", p)
            if raw and raw ~= "" then
              table.insert(refs, { kind = "tex", target = raw })
              pos = p + #raw
            end
          end
        end
      elseif cmd == "\\usepackage" or cmd == "\\RequirePackage" or cmd == "\\RequirePackageWithOptions" then
        local inner, next_pos = parse_opt_and_brace_arg(joined, pos)
        if inner then
          for raw_pkg in inner:gmatch("[^,]+") do
            local pkg = vim.trim(raw_pkg)
            if pkg ~= "" then
              table.insert(refs, { kind = "sty", target = pkg })
            end
          end
          pos = next_pos
        end
      elseif cmd == "\\documentclass" or cmd == "\\LoadClass" or cmd == "\\LoadClassWithOptions" then
        local inner, next_pos = parse_opt_and_brace_arg(joined, pos)
        if inner then
          local cls = vim.trim(inner)
          if cls ~= "" then
            table.insert(refs, { kind = "cls", target = cls })
          end
          pos = next_pos
        end
      end
    end
  end

  return refs
end

---Resolve a single dependency reference to an existing local file path.
---@param root_dir string
---@param current_dir string
---@param ref { kind: "tex" | "sty" | "cls", target: string }
---@return string | nil
resolve_dependency_target = function(root_dir, current_dir, ref)
  local target = vim.trim(ref.target or "")
  if target == "" then
    return nil
  end
  if
    #target >= 2
    and ((target:sub(1, 1) == '"' and target:sub(-1) == '"') or (target:sub(1, 1) == "'" and target:sub(-1) == "'"))
  then
    target = target:sub(2, -2)
  end
  if target == "" then
    return nil
  end

  local candidates = {}
  local function push_with_ext(base_path, ext)
    local norm = normalize_abs(base_path)
    if ext == ".tex" then
      table.insert(candidates, norm)
      if not norm:lower():match("%.tex$") then
        table.insert(candidates, norm .. ".tex")
      end
    else
      if norm:lower():sub(-#ext) == ext then
        table.insert(candidates, norm)
      else
        table.insert(candidates, norm .. ext)
      end
    end
  end

  local ext = (ref.kind == "sty" and ".sty") or (ref.kind == "cls" and ".cls") or ".tex"

  if vim.startswith(target, "/") then
    push_with_ext(target, ext)
  else
    push_with_ext(vim.fs.joinpath(root_dir, target), ext)
    if current_dir ~= root_dir then
      push_with_ext(vim.fs.joinpath(current_dir, target), ext)
    end
  end

  for _, candidate in ipairs(candidates) do
    local allowed = (ref.kind == "tex") or is_path_under(root_dir, candidate)
    if allowed and file_exists_prefer_buf(candidate) then
      return candidate
    end
  end

  return nil
end

---Resolve the target `.fmt` path inside `ws.fmt_dir` for a `(project, preamble_hash)` pair.
---@param ws NuxifierWorkspace
---@param project NuxifierProject
---@param preamble_hash string
---@param mode NuxifierPreambleMode | nil
---@return string
function M.resolve_fmt_path(ws, project, preamble_hash, mode)
  local bucket = (mode == "mylatexformat" or mode == "smart") and (preamble_hash .. "-mylatexformat")
    or preamble_hash
  return normalize_abs(vim.fs.joinpath(ws.fmt_dir, bucket, project.jobname .. ".fmt"))
end

---Resolve the active `.fmt` path for a concrete preamble plan (accounting for any recorded smart fallback).
---@param ws NuxifierWorkspace
---@param project NuxifierProject
---@param plan NuxifierPreamblePlan
---@param cfg NuxifierConfig | nil
---@return string
function M.resolve_active_fmt_path(ws, project, plan, cfg)
  if plan and plan.hash and project and project.project_hash then
    local proj_fb = smart_fallback_strategy[project.project_hash]
    local rec = proj_fb and proj_fb[plan.hash] or nil
    if rec and type(rec.fmt_path) == "string" and rec.fmt_path ~= "" then
      return rec.fmt_path
    end
  end
  local resolved_cfg = cfg or config.get()
  local mode = (plan and plan.strategy == "native") and "auto" or (resolved_cfg.preamble and resolved_cfg.preamble.mode)
  return M.resolve_fmt_path(ws, project, plan.hash, mode)
end

---Recursively collect local \input files and local .sty/.cls files referenced in the preamble.
---@param root_dir string
---@param preamble_lines string[]
---@return string[] dependencies
function M.collect_dependencies(root_dir, preamble_lines)
  if type(root_dir) ~= "string" or root_dir == "" or type(preamble_lines) ~= "table" then
    return {}
  end

  local norm_root = normalize_abs(root_dir)
  local visited = {}
  local visited_real = {}
  local dependencies = {}
  local queue = {
    { dir = norm_root, lines = preamble_lines },
  }

  local qhead = 1
  while qhead <= #queue and #dependencies < MAX_DEPENDENCY_FILES do
    local item = queue[qhead]
    qhead = qhead + 1

    local refs = extract_dependency_refs(item.lines)
    for _, ref in ipairs(refs) do
      local resolved = resolve_dependency_target(norm_root, item.dir, ref)
      if resolved and not visited[resolved] then
        local real = vim.uv.fs_realpath(resolved)
        local real_norm = real and normalize_abs(real) or nil
        if not (real_norm and visited_real[real_norm]) then
          visited[resolved] = true
          if real_norm then
            visited_real[real_norm] = true
          end
          table.insert(dependencies, resolved)
          if #dependencies >= MAX_DEPENDENCY_FILES then
            break
          end
          local dep_lines = read_lines_prefer_buf(resolved)
          if dep_lines and #dep_lines > 0 then
            table.insert(queue, {
              dir = vim.fs.dirname(resolved),
              lines = dep_lines,
            })
          end
        end
      end
    end
  end

  table.sort(dependencies)
  return dependencies
end

---Compute a cache hash from engine metadata, dumped preamble lines, and local dependency contents.
---@param engine NuxifierResolvedEngine
---@param dumped_lines string[]
---@param dependencies string[]
---@return string hash
function M.compute_hash(engine, dumped_lines, dependencies)
  local resolved_engine = tostring(engine or "pdflatex")
  local exepath, version_line = get_engine_metadata(resolved_engine)

  local chunks = {
    "nuxifier-fmt-v1",
    "engine",
    resolved_engine,
    "exepath",
    exepath,
    "version",
    version_line,
    "lines_count",
    tostring(#(dumped_lines or {})),
  }

  for _, line in ipairs(dumped_lines or {}) do
    table.insert(chunks, "L")
    table.insert(chunks, tostring(line))
  end

  local unique_deps = {}
  local seen = {}
  for _, dep in ipairs(dependencies or {}) do
    if type(dep) == "string" and dep ~= "" then
      local norm = normalize_abs(dep)
      if not seen[norm] then
        seen[norm] = true
        table.insert(unique_deps, norm)
      end
    end
  end
  table.sort(unique_deps)

  table.insert(chunks, "deps_count")
  table.insert(chunks, tostring(#unique_deps))
  for _, dep_path in ipairs(unique_deps) do
    local content = read_content_prefer_buf(dep_path)
    table.insert(chunks, "D")
    table.insert(chunks, dep_path)
    table.insert(chunks, content ~= nil and content or "<missing>")
  end

  return sha256_chunks(chunks)
end

---Compute a fast change signature for a dependency file (buffer tick if dirty, else disk stat).
---@param abs_path string
---@return string
local function dep_change_signature(abs_path)
  local norm = normalize_abs(abs_path)
  local bufnr = find_loaded_buf(norm)
  if bufnr and vim.bo[bufnr].modified then
    return "buf:" .. tostring(bufnr) .. ":" .. tostring(vim.api.nvim_buf_get_changedtick(bufnr))
  end
  local st = vim.uv.fs_stat(norm)
  if st and st.type == "file" then
    local sec = st.mtime and st.mtime.sec or 0
    local nsec = st.mtime and st.mtime.nsec or 0
    return string.format("disk:%d:%d:%d:%d", st.size or 0, sec, nsec, st.ino or 0)
  end
  if bufnr then
    return "cleanbuf:" .. tostring(bufnr) .. ":" .. tostring(vim.api.nvim_buf_get_changedtick(bufnr))
  end
  return "missing"
end

---Extract the raw preamble text (lines 1 .. document_line) for fast cache key comparison.
---@param lines string[]
---@return string
local function raw_preamble_signature(lines)
  local parts = {}
  for i = 1, #(lines or {}) do
    local line = lines[i] or ""
    parts[i] = line
    if line:find("\\begin", 1, true) and strip_tex_comment(line:gsub("\r$", "")):find("\\begin%s*{%s*document%s*}") then
      break
    end
  end
  return table.concat(parts, "\n")
end

---Build a cache key covering project and preamble configuration knobs.
---@param project NuxifierProject
---@param cfg NuxifierConfig
---@return string
local function make_plan_cache_key(project, cfg)
  local pcfg = cfg.preamble or {}
  local base_root = shadow.resolve_base_dir(cfg)
  return table.concat({
    tostring(project.project_hash or ""),
    tostring(project.root_dir or ""),
    tostring(project.jobname or ""),
    tostring(project.engine or ""),
    tostring(base_root),
    tostring(pcfg.enabled),
    tostring(pcfg.mode),
    tostring(pcfg.optimistic_dump ~= false),
    tostring(pcfg.marker or ""),
    tostring(pcfg.min_safe_lines or 1),
    table.concat(pcfg.unsafe_classes or {}, ","),
    table.concat(pcfg.unsafe_packages or {}, ","),
  }, "\0")
end

---Look up a valid cached preamble plan for `(project, lines, cfg)`.
---@param project NuxifierProject
---@param lines string[]
---@param cfg NuxifierConfig
---@return NuxifierPreamblePlan | nil
---@return string cache_key
---@return string preamble_sig
local function lookup_cached_plan(project, lines, cfg)
  local cache_key = make_plan_cache_key(project, cfg)
  local preamble_sig = raw_preamble_signature(lines)
  local cached = plan_cache[cache_key]
  if not cached or cached.preamble_sig ~= preamble_sig then
    return nil, cache_key, preamble_sig
  end
  for dep_path, old_sig in pairs(cached.dep_sigs) do
    if dep_change_signature(dep_path) ~= old_sig then
      return nil, cache_key, preamble_sig
    end
  end
  return vim.deepcopy(cached.plan), cache_key, preamble_sig
end

---Analyze a document preamble and compute a safe prefix-split dump plan.
---@param project NuxifierProject
---@param lines string[]
---@param cfg NuxifierConfig | nil
---@return NuxifierPreamblePlan
function M.analyze(project, lines, cfg)
  local resolved_cfg = cfg or config.get()
  local hit, cache_key, preamble_sig = lookup_cached_plan(project, lines, resolved_cfg)
  if hit then
    return hit
  end

  local structure = analyze_structure(project, lines, resolved_cfg)
  if not structure.supported then
    ---@type NuxifierPreamblePlan
    local unsup = {
      supported = false,
      reason = structure.reason,
      hash = nil,
      split_line = structure.split_line,
      document_line = structure.document_line,
      dumped_lines = {},
      tail_lines = {},
      dependencies = {},
      fmt_path = nil,
    }
    plan_cache[cache_key] = {
      preamble_sig = preamble_sig,
      dep_sigs = {},
      plan = vim.deepcopy(unsup),
    }
    return unsup
  end

  local dependencies = M.collect_dependencies(project.root_dir, structure.dumped_lines)
  local hash = M.compute_hash(project.engine, structure.dumped_lines, dependencies)
  local base_root = shadow.resolve_base_dir(resolved_cfg)
  local bucket = (structure.strategy == "mylatexformat") and (hash .. "-mylatexformat") or hash
  local fmt_path = normalize_abs(
    vim.fs.joinpath(base_root, project.project_hash, "fmt", bucket, project.jobname .. ".fmt")
  )

  ---@type NuxifierPreamblePlan
  local plan = {
    supported = true,
    reason = nil,
    hash = hash,
    split_line = structure.split_line,
    document_line = structure.document_line,
    dumped_lines = structure.dumped_lines,
    tail_lines = structure.tail_lines,
    dependencies = dependencies,
    fmt_path = fmt_path,
    strategy = structure.strategy,
    optimistic_split_line = structure.optimistic_split_line,
    conservative_split_line = structure.conservative_split_line,
    has_user_endofdump = structure.has_user_endofdump,
  }
  local dep_sigs = {}
  for _, dep in ipairs(dependencies) do
    dep_sigs[dep] = dep_change_signature(dep)
  end
  plan_cache[cache_key] = {
    preamble_sig = preamble_sig,
    dep_sigs = dep_sigs,
    plan = vim.deepcopy(plan),
  }
  return plan
end

---Asynchronously warm engine version metadata (if eligible) and compute a preamble plan.
---@param project NuxifierProject
---@param lines string[]
---@param cfg NuxifierConfig | nil
---@param on_done fun(plan: NuxifierPreamblePlan)
function M.analyze_async(project, lines, cfg, on_done)
  local resolved_cfg = cfg or config.get()
  local hit = lookup_cached_plan(project, lines, resolved_cfg)
  if hit then
    vim.schedule(function()
      on_done(hit)
    end)
    return
  end

  local structure = analyze_structure(project, lines, resolved_cfg)
  if not structure.supported then
    local unsupported_plan = {
      supported = false,
      reason = structure.reason,
      hash = nil,
      split_line = structure.split_line,
      document_line = structure.document_line,
      dumped_lines = {},
      tail_lines = {},
      dependencies = {},
      fmt_path = nil,
    }
    vim.schedule(function()
      on_done(unsupported_plan)
    end)
    return
  end

  M.warm_engine_version_async(project.engine, function()
    local plan = M.analyze(project, lines, resolved_cfg)
    on_done(plan)
  end)
end

---Produce shadow main.tex lines with lines 1..(split_line - 1) replaced by `%` padding lines.
---@param lines string[]
---@param plan NuxifierPreamblePlan
---@return string[]
function M.build_shadow_main(lines, plan)
  local src = lines or {}
  local out = {}
  if not plan or not plan.supported or type(plan.split_line) ~= "number" or plan.split_line <= 1 then
    for i = 1, #src do
      out[i] = src[i]
    end
    return out
  end

  local split = math.min(plan.split_line, #src + 1)
  for i = 1, split - 1 do
    out[i] = "%"
  end
  for i = split, #src do
    out[i] = src[i]
  end
  return out
end

---Produce shadow main.tex lines for a `mylatexformat` draft run, injecting `\endofdump<draft_prefix>` on line `split_line - 1`
---while keeping exact 1-to-1 line numbers for lines `split_line .. #lines`.
---@param lines string[]
---@param plan NuxifierPreamblePlan
---@param draft_prefix string
---@return string[] | nil
function M.build_mylatexformat_draft_main(lines, plan, draft_prefix)
  if
    type(lines) ~= "table"
    or not plan
    or not plan.supported
    or type(plan.split_line) ~= "number"
    or plan.split_line < 2
    or type(draft_prefix) ~= "string"
    or draft_prefix == ""
  then
    return nil
  end

  local split = math.min(plan.split_line, #lines + 1)
  if split < 2 then
    return nil
  end

  local out = {}
  for i = 1, split - 2 do
    out[i] = "%"
  end
  out[split - 1] = "\\endofdump" .. draft_prefix
  for i = split, #lines do
    out[i] = lines[i]
  end
  return out
end

---Ensure the planned .fmt file exists in ws.fmt_dir, dumping asynchronously via pdftex -ini if needed.
---@param project NuxifierProject
---@param ws NuxifierWorkspace
---@param plan NuxifierPreamblePlan
---@param cfg NuxifierConfig
---@param on_done fun(result: NuxifierFormatResult)
---@return { pid: integer | nil, exited: boolean, cancelled: boolean, kill: fun() } | nil
function M.ensure_format(project, ws, plan, cfg, on_done)
  local resolved_cfg = cfg or config.get()
  local t0 = vim.uv.hrtime()

  local function finish_immediate(result)
    vim.schedule(function()
      on_done(result)
    end)
    return nil
  end

  if not plan or not plan.supported or type(plan.hash) ~= "string" or plan.hash == "" then
    return finish_immediate({
      ok = false,
      fmt_path = nil,
      cached = false,
      duration_ms = 0,
      log_path = nil,
      err = (plan and plan.reason) or "preamble plan is not supported",
    })
  end

  if M.is_poisoned(project.project_hash, plan.hash) then
    return finish_immediate({
      ok = false,
      fmt_path = nil,
      cached = false,
      duration_ms = 0,
      log_path = nil,
      err = "preamble hash is poisoned for this session",
    })
  end

  local mode = resolved_cfg.preamble.mode
  local min_safe = (resolved_cfg.preamble and resolved_cfg.preamble.min_safe_lines) or 1
  local grace_ms = (resolved_cfg.compiler and resolved_cfg.compiler.cancel_grace_ms) or 150
  local timeout_ms = (resolved_cfg.preamble and resolved_cfg.preamble.dump_timeout_ms) or 20000

  local handle = {
    pid = nil,
    exited = false,
    cancelled = false,
    kill_initiated = false,
    timed_out = false,
    grace_timer = nil,
    timeout_timer = nil,
  }

  local function kill_process_group()
    close_handle(handle.timeout_timer)
    handle.timeout_timer = nil

    if handle.exited or handle.kill_initiated then
      return
    end

    local pid = handle.pid
    if type(pid) ~= "number" or pid <= 1 then
      return
    end
    handle.kill_initiated = true

    local ok_term, _, err_name = vim.uv.kill(-pid, "sigterm")
    if not ok_term and err_name == "ESRCH" then
      pcall(vim.uv.kill, pid, "sigterm")
    end

    if grace_ms <= 0 then
      if not handle.exited then
        local ok_kill, _, kerr = vim.uv.kill(-pid, "sigkill")
        if not ok_kill and kerr == "ESRCH" then
          pcall(vim.uv.kill, pid, "sigkill")
        end
      end
      return
    end

    local gtimer = vim.uv.new_timer()
    if not gtimer then
      return
    end
    handle.grace_timer = gtimer
    gtimer:start(grace_ms, 0, function()
      close_handle(gtimer)
      if handle.grace_timer == gtimer then
        handle.grace_timer = nil
      end
      if not handle.exited and type(handle.pid) == "number" and handle.pid > 1 then
        local ok_kill, _, kerr = vim.uv.kill(-handle.pid, "sigkill")
        if not ok_kill and kerr == "ESRCH" then
          pcall(vim.uv.kill, handle.pid, "sigkill")
        end
      end
    end)
  end

  handle.kill = function()
    handle.cancelled = true
    kill_process_group()
  end

  local finished = false
  local function complete(res)
    if finished then
      return
    end
    finished = true
    handle.exited = true
    close_handle(handle.grace_timer)
    handle.grace_timer = nil
    close_handle(handle.timeout_timer)
    handle.timeout_timer = nil
    res.duration_ms = (vim.uv.hrtime() - t0) / 1e6
    on_done(res)
  end

  ---@param split_line integer
  ---@return string[] | nil
  local function slice_dumped_prefix(split_line)
    if type(split_line) ~= "number" or split_line <= 1 then
      return nil
    end
    local src = plan.dumped_lines or {}
    local limit = math.min(split_line - 1, #src)
    if limit < 1 then
      return nil
    end
    local prefix = {}
    for i = 1, limit do
      prefix[i] = src[i]
    end
    if count_non_comment_lines(prefix) < min_safe then
      return nil
    end
    return prefix
  end

  ---@param attempt { kind: "mylatexformat" | "native", split_line: integer, dumped_lines: string[], fmt_path: string, is_fallback: boolean | nil }
  local function record_fallback_if_needed(attempt)
    if attempt.is_fallback and attempt.kind == "native" then
      smart_fallback_strategy[project.project_hash] = smart_fallback_strategy[project.project_hash] or {}
      smart_fallback_strategy[project.project_hash][plan.hash] = {
        kind = "native",
        split_line = attempt.split_line,
        fmt_path = attempt.fmt_path,
      }
    end
  end

  ---@param attempts { kind: "mylatexformat" | "native", split_line: integer, dumped_lines: string[], fmt_path: string, is_fallback: boolean | nil }[]
  local function run_attempts(attempts)
    if #attempts == 0 then
      local err_msg = "no valid preamble dump strategy available"
      M.mark_poisoned(project.project_hash, plan.hash, err_msg)
      complete({
        ok = false,
        fmt_path = nil,
        cached = false,
        duration_ms = 0,
        log_path = nil,
        err = err_msg,
      })
      return
    end

    local try_attempt

    ---@param idx integer
    try_attempt = function(idx)
      local attempt = attempts[idx]
      local is_last = (idx >= #attempts)
      local use_mylatexformat = (attempt.kind == "mylatexformat")
      local fmt_path = attempt.fmt_path
      local fmt_subdir = vim.fs.dirname(fmt_path)
      local log_path = vim.fs.joinpath(fmt_subdir, project.jobname .. ".log")
      local dump_filename = use_mylatexformat and "dump_mlf.tex" or "dump_preamble.tex"
      local dump_tex_final = vim.fs.joinpath(fmt_subdir, dump_filename)
      plan.fmt_path = fmt_path

      local function fail_attempt(err_msg, final_log)
        if not is_last and not handle.cancelled and not handle.timed_out then
          handle.exited = false
          handle.kill_initiated = false
          handle.pid = nil
          try_attempt(idx + 1)
          return
        end
        M.mark_poisoned(project.project_hash, plan.hash, err_msg)
        complete({
          ok = false,
          fmt_path = nil,
          cached = false,
          duration_ms = 0,
          log_path = final_log,
          err = err_msg,
        })
      end

      local function spawn_dump()
        if handle.cancelled then
          complete({
            ok = false,
            fmt_path = nil,
            cached = false,
            duration_ms = 0,
            log_path = nil,
            err = "cancelled",
            cancelled = true,
          })
          return
        end

        if vim.fn.executable("pdftex") ~= 1 then
          local err_msg = "pdftex executable not found in PATH"
          M.mark_poisoned(project.project_hash, plan.hash, err_msg)
          complete({
            ok = false,
            fmt_path = nil,
            cached = false,
            duration_ms = 0,
            log_path = nil,
            err = err_msg,
          })
          return
        end

        local ok_dir, dir_err = mkdir_p(fmt_subdir)
        if not ok_dir then
          fail_attempt(tostring(dir_err), nil)
          return
        end

        -- Dump in a staging subdir with the real -jobname so partial/failed dumps never leak into fmt_path.
        tmp_dump_seq = tmp_dump_seq + 1
        local stage_dir = vim.fs.joinpath(fmt_subdir, string.format(".dump.tmp.%d.%d", vim.fn.getpid(), tmp_dump_seq))
        local ok_stage, stage_err = mkdir_p(stage_dir)
        if not ok_stage then
          fail_attempt(tostring(stage_err), nil)
          return
        end

        local stage_dump_tex = vim.fs.joinpath(stage_dir, dump_filename)
        local stage_fmt = vim.fs.joinpath(stage_dir, project.jobname .. ".fmt")
        local stage_log = vim.fs.joinpath(stage_dir, project.jobname .. ".log")

        local function run_initex()
          if handle.cancelled then
            rm_rf(stage_dir)
            complete({
              ok = false,
              fmt_path = nil,
              cached = false,
              duration_ms = 0,
              log_path = nil,
              err = "cancelled",
              cancelled = true,
            })
            return
          end

          local cmd = {
            "pdftex",
            "-ini",
            "-interaction=nonstopmode",
            "-halt-on-error",
          }
          if resolved_cfg.compiler and resolved_cfg.compiler.shell_escape then
            table.insert(cmd, "-shell-escape")
          end
          table.insert(cmd, "-jobname=" .. project.jobname)
          table.insert(cmd, "&pdflatex")
          if use_mylatexformat then
            table.insert(cmd, "mylatexformat.ltx")
            table.insert(cmd, dump_filename)
          else
            table.insert(cmd, dump_filename)
          end

          local env = shadow.build_env(ws)
          local ok_spawn, proc_or_err = pcall(vim.system, cmd, {
            cwd = stage_dir,
            env = env,
            text = true,
            detach = true,
          }, function(res)
            handle.exited = true
            close_handle(handle.grace_timer)
            handle.grace_timer = nil
            close_handle(handle.timeout_timer)
            handle.timeout_timer = nil

            vim.schedule(function()
              -- Preserve dump source and log for diagnostics even on failure.
              if vim.uv.fs_stat(stage_dump_tex) ~= nil then
                vim.uv.fs_rename(stage_dump_tex, dump_tex_final)
              end
              local final_log = nil
              if vim.uv.fs_stat(stage_log) ~= nil then
                if vim.uv.fs_rename(stage_log, log_path) then
                  final_log = log_path
                end
              end

              if handle.cancelled then
                rm_rf(stage_dir)
                complete({
                  ok = false,
                  fmt_path = nil,
                  cached = false,
                  duration_ms = 0,
                  log_path = final_log,
                  err = "cancelled",
                  cancelled = true,
                })
                return
              end

              if handle.timed_out then
                rm_rf(stage_dir)
                local err_msg = string.format("pdftex -ini timed out after %d ms", timeout_ms)
                M.mark_poisoned(project.project_hash, plan.hash, err_msg)
                complete({
                  ok = false,
                  fmt_path = nil,
                  cached = false,
                  duration_ms = 0,
                  log_path = final_log,
                  err = err_msg,
                })
                return
              end

              local code = (res and res.code ~= nil) and res.code or -1
              local st_fmt = vim.uv.fs_stat(stage_fmt)
              if code ~= 0 or not st_fmt or st_fmt.type ~= "file" or st_fmt.size <= 0 then
                rm_rf(stage_dir)
                fail_attempt(string.format("pdftex -ini failed with exit code %d", code), final_log)
                return
              end

              local ren_ok, ren_err = vim.uv.fs_rename(stage_fmt, fmt_path)
              rm_rf(stage_dir)
              if not ren_ok then
                fail_attempt("failed to promote .fmt file: " .. tostring(ren_err), final_log)
                return
              end

              record_fallback_if_needed(attempt)
              complete({
                ok = true,
                fmt_path = fmt_path,
                cached = false,
                duration_ms = 0,
                log_path = final_log,
                err = nil,
                skip_padding = use_mylatexformat,
                effective_split_line = attempt.split_line,
              })
            end)
          end)

          if not ok_spawn then
            rm_rf(stage_dir)
            local err_msg = "failed to spawn pdftex -ini: " .. tostring(proc_or_err)
            vim.schedule(function()
              fail_attempt(err_msg, nil)
            end)
            return
          end

          handle.pid = proc_or_err.pid

          if type(timeout_ms) == "number" and timeout_ms > 0 then
            local ttimer = vim.uv.new_timer()
            if ttimer then
              handle.timeout_timer = ttimer
              ttimer:start(timeout_ms, 0, function()
                close_handle(ttimer)
                if handle.timeout_timer == ttimer then
                  handle.timeout_timer = nil
                end
                if not handle.exited then
                  handle.timed_out = true
                  kill_process_group()
                end
              end)
            end
          end

          if handle.cancelled and not handle.exited then
            kill_process_group()
          end
        end

        local dump_content
        if use_mylatexformat then
          dump_content = table.concat(attempt.dumped_lines or {}, "\n") .. "\n\\endofdump\n\\begin{document}\n\\end{document}\n"
        else
          dump_content = table.concat(attempt.dumped_lines or {}, "\n") .. "\n\\dump\n"
        end

        write_file_async(stage_dump_tex, dump_content, function(write_ok, write_err)
          if not write_ok then
            rm_rf(stage_dir)
            fail_attempt(tostring(write_err), nil)
            return
          end
          run_initex()
        end)
      end

      vim.uv.fs_stat(fmt_path, function(st_err, st)
        vim.schedule(function()
          if handle.cancelled then
            complete({
              ok = false,
              fmt_path = nil,
              cached = false,
              duration_ms = 0,
              log_path = nil,
              err = "cancelled",
              cancelled = true,
            })
            return
          end

          if not st_err and st and st.type == "file" and st.size > 0 then
            local log_st = vim.uv.fs_stat(log_path)
            record_fallback_if_needed(attempt)
            complete({
              ok = true,
              fmt_path = fmt_path,
              cached = true,
              duration_ms = 0,
              log_path = (log_st and log_st.type == "file") and log_path or nil,
              err = nil,
              skip_padding = use_mylatexformat,
              effective_split_line = attempt.split_line,
            })
            return
          end

          spawn_dump()
        end)
      end)
    end

    try_attempt(1)
  end

  local prefer_mlf = (plan.strategy == "mylatexformat")
    or (plan.strategy == nil and (mode == "mylatexformat" or mode == "smart"))

  if not prefer_mlf then
    run_attempts({
      {
        kind = "native",
        split_line = plan.split_line,
        dumped_lines = plan.dumped_lines or {},
        fmt_path = M.resolve_fmt_path(ws, project, plan.hash, "auto"),
      },
    })
    return handle
  end

  -- Reuse a previously chosen native fallback strategy for this (project, hash) during the session.
  local proj_fb = smart_fallback_strategy[project.project_hash]
  local recorded_fb = proj_fb and proj_fb[plan.hash] or nil
  if recorded_fb and recorded_fb.kind == "native" then
    local fb_lines = slice_dumped_prefix(recorded_fb.split_line)
    if fb_lines then
      run_attempts({
        {
          kind = "native",
          split_line = recorded_fb.split_line,
          dumped_lines = fb_lines,
          fmt_path = recorded_fb.fmt_path,
          is_fallback = true,
        },
      })
      return handle
    end
  end

  local mlf_fmt_path = M.resolve_fmt_path(ws, project, plan.hash, "mylatexformat")
  local function build_mlf_and_fallback_attempts(avail)
    local attempts = {}
    if avail then
      table.insert(attempts, {
        kind = "mylatexformat",
        split_line = plan.split_line,
        dumped_lines = plan.dumped_lines or {},
        fmt_path = mlf_fmt_path,
      })
    end

    local seen_splits = {}
    ---@param sp integer | nil
    local function push_native_split(sp)
      if type(sp) ~= "number" or seen_splits[sp] then
        return
      end
      local prefix = slice_dumped_prefix(sp)
      if not prefix then
        return
      end
      seen_splits[sp] = true
      local fb_bucket = plan.hash .. "-native-" .. tostring(sp)
      table.insert(attempts, {
        kind = "native",
        split_line = sp,
        dumped_lines = prefix,
        fmt_path = normalize_abs(vim.fs.joinpath(ws.fmt_dir, fb_bucket, project.jobname .. ".fmt")),
        is_fallback = true,
      })
    end

    if mode == "smart" or not avail then
      if mode == "smart" and resolved_cfg.preamble.optimistic_dump ~= false then
        push_native_split(plan.optimistic_split_line)
      end
      push_native_split(plan.conservative_split_line)
      if #attempts == 0 then
        table.insert(attempts, {
          kind = "native",
          split_line = plan.split_line,
          dumped_lines = plan.dumped_lines or {},
          fmt_path = M.resolve_fmt_path(ws, project, plan.hash, "auto"),
          is_fallback = true,
        })
      end
    end
    return attempts
  end

  -- Fast path: if mylatexformat .fmt is already cached on disk, skip kpsewhich probe completely.
  vim.uv.fs_stat(mlf_fmt_path, function(st_err, st)
    vim.schedule(function()
      if handle.cancelled then
        complete({
          ok = false,
          fmt_path = nil,
          cached = false,
          duration_ms = 0,
          log_path = nil,
          err = "cancelled",
          cancelled = true,
        })
        return
      end
      if not st_err and st and st.type == "file" and st.size > 0 then
        local log_path = vim.fs.joinpath(vim.fs.dirname(mlf_fmt_path), project.jobname .. ".log")
        local log_st = vim.uv.fs_stat(log_path)
        plan.fmt_path = mlf_fmt_path
        complete({
          ok = true,
          fmt_path = mlf_fmt_path,
          cached = true,
          duration_ms = 0,
          log_path = (log_st and log_st.type == "file") and log_path or nil,
          err = nil,
          skip_padding = true,
          effective_split_line = plan.split_line,
        })
        return
      end

      check_mylatexformat_async(function(avail)
        run_attempts(build_mlf_and_fallback_attempts(avail))
      end)
    end)
  end)

  return handle
end

---Return whether a preamble hash has been poisoned after a dump or format-load failure.
---@param project_hash string
---@param preamble_hash string
---@return boolean
function M.is_poisoned(project_hash, preamble_hash)
  if type(project_hash) ~= "string" or type(preamble_hash) ~= "string" then
    return false
  end
  local proj_map = poisoned[project_hash]
  return proj_map ~= nil and proj_map[preamble_hash] ~= nil
end

---Mark a preamble hash as poisoned for the current session so builds fall back safely.
---@param project_hash string
---@param preamble_hash string
---@param reason string | nil
function M.mark_poisoned(project_hash, preamble_hash, reason)
  if type(project_hash) ~= "string" or project_hash == "" then
    return
  end
  if type(preamble_hash) ~= "string" or preamble_hash == "" then
    return
  end
  poisoned[project_hash] = poisoned[project_hash] or {}
  poisoned[project_hash][preamble_hash] = (type(reason) == "string" and reason ~= "") and reason
    or "preamble format dump or compile failed"
  if verified_fmts[project_hash] then
    verified_fmts[project_hash][preamble_hash] = nil
  end
end

---Clear poisoned preamble entries for a project (called by :NuxifierRebuildPreamble).
---@param project_hash string
function M.clear_poison(project_hash)
  plan_cache = {}
  if project_hash == nil then
    poisoned = {}
    verified_fmts = {}
    smart_fallback_strategy = {}
    return
  end
  poisoned[project_hash] = nil
  verified_fmts[project_hash] = nil
  smart_fallback_strategy[project_hash] = nil
end

---Record that a specific `.fmt` file succeeded in a full compile pass for this session.
---@param project_hash string
---@param preamble_hash string
---@param fmt_path string
function M.mark_verified(project_hash, preamble_hash, fmt_path)
  if type(project_hash) ~= "string" or type(preamble_hash) ~= "string" or type(fmt_path) ~= "string" then
    return
  end
  local sig = stat_signature(fmt_path)
  if not sig then
    return
  end
  verified_fmts[project_hash] = verified_fmts[project_hash] or {}
  verified_fmts[project_hash][preamble_hash] = sig
end

---Return whether a `.fmt` file has already passed verification and matches its verified file stat.
---@param project_hash string
---@param preamble_hash string
---@param fmt_path string
---@return boolean
function M.is_verified(project_hash, preamble_hash, fmt_path)
  if type(project_hash) ~= "string" or type(preamble_hash) ~= "string" or type(fmt_path) ~= "string" then
    return false
  end
  local proj_map = verified_fmts[project_hash]
  if not proj_map or not proj_map[preamble_hash] then
    return false
  end
  local current_sig = stat_signature(fmt_path)
  return current_sig ~= nil and current_sig == proj_map[preamble_hash]
end

---Remove all cached `.fmt` artifacts inside `ws.fmt_dir` and recreate an empty `ws.fmt_dir`.
---@param ws NuxifierWorkspace
---@return boolean ok
---@return string | nil err
function M.clear_cache(ws)
  plan_cache = {}
  smart_fallback_strategy = {}
  if type(ws) ~= "table" or type(ws.fmt_dir) ~= "string" or ws.fmt_dir == "" then
    return false, "nuxifier.preamble.clear_cache: invalid workspace"
  end
  if type(ws.base_dir) == "string" and ws.base_dir ~= "" and not is_path_under(ws.base_dir, ws.fmt_dir) then
    return false, "nuxifier.preamble.clear_cache: fmt_dir outside workspace base_dir"
  end

  local ok_rm, rm_err = rm_rf(ws.fmt_dir)
  if not ok_rm then
    return false, "nuxifier.preamble.clear_cache: " .. tostring(rm_err)
  end
  local ok_mk, mk_err = mkdir_p(ws.fmt_dir)
  if not ok_mk then
    return false, "nuxifier.preamble.clear_cache: " .. tostring(mk_err)
  end
  return true, nil
end

---Reset in-memory poison and verification caches (intended for tests).
---@param clear_version_cache boolean | nil
function M.reset(clear_version_cache)
  poisoned = {}
  verified_fmts = {}
  plan_cache = {}
  smart_fallback_strategy = {}
  if clear_version_cache then
    engine_version_cache = {}
    mylatexformat_available = nil
  end
end

return M
