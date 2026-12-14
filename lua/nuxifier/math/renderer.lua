---Async LaTeX formula renderer with persistent `latex -ipc` + `dvipng --follow` daemon pair,
---`pdf_oneshot` (`pdflatex`/`lualatex`/`xelatex` + `pdftocairo`) fallback, and in-memory LRU PNG cache.

local config = require("nuxifier.config")
local sanitize = require("nuxifier.math.sanitize")
local shadow = require("nuxifier.shadow")

---@class NuxifierMathRenderRequest
---@field prepared NuxifierPreparedFormula
---@field backend "auto" | "dvi_ipc" | "pdf_oneshot" | nil
---@field dpi integer | nil
---@field fg_hex string | nil 6-digit hex RGB without `#` (e.g. "cdd6f4").
---@field bg_hex string | nil Optional solid background 6-digit hex RGB, or nil for transparent.
---@field ws NuxifierWorkspace | nil Optional pre-ensured shadow workspace.
---@field pre_dvi { lines: string[], hash: string, macro_arities: table<string, integer> } | nil Optional precomputed dvi_ipc preamble.

---@class NuxifierMathRenderResult
---@field ok boolean
---@field png_bytes string | nil
---@field width_px integer | nil
---@field height_px integer | nil
---@field backend "dvi_ipc" | "pdf_oneshot" | "cache" | nil
---@field used_fallback_expr boolean | nil
---@field duration_ms number
---@field err string | nil
---@field cancelled boolean | nil

local M = {}

local DIR_MODE = 448 -- 0700
local FILE_MODE = 420 -- 0644
local PNG_SIGNATURE = "\137PNG\r\n\26\n"
local PNG_IEND_TRAILER = "\0\0\0\0IEND\174\66\96\130"
local MAX_DAEMON_PAGES = 450
local IPC_STEP_TIMEOUT_MS = 1500
local IPC_BOOT_TIMEOUT_MS = 10000
local ONESHOT_TIMEOUT_MS = 10000
local LRU_CAPACITY = 64

---@type table<string, boolean>
local DVI_UNSAFE_PACKAGES = {
  hyperref = true,
  cleveref = true,
  biblatex = true,
  natbib = true,
  cite = true,
  geometry = true,
  fancyhdr = true,
  titlesec = true,
  minted = true,
  listings = true,
  tikz = true,
  pgfplots = true,
  ["tikz-cd"] = true,
  tcolorbox = true,
  forest = true,
  microtype = true,
  pdfpages = true,
  bookmark = true,
  caption = true,
  subcaption = true,
  subfig = true,
  float = true,
  fontspec = true,
  ["unicode-math"] = true,
  polyglossia = true,
  luacode = true,
  xeCJK = true,
  beamerarticle = true,
}

---@type table<string, boolean>
local PDF_FILTERED_PACKAGES = {
  hyperref = true,
  cleveref = true,
  biblatex = true,
  geometry = true,
  fancyhdr = true,
  titlesec = true,
  minted = true,
  pdfpages = true,
  bookmark = true,
}

---@type table<string, boolean>
local DROPPED_PREAMBLE_CMDS = {
  usetikzlibrary = true,
  tikzset = true,
  tikzstyle = true,
  pgfplotsset = true,
  usepgfplotslibrary = true,
  tcbuselibrary = true,
  tcbset = true,
  hypersetup = true,
  pdfstringdefDisableCommands = true,
  addbibresource = true,
  bibliography = true,
  bibliographystyle = true,
  DeclareCiteCommand = true,
  crefname = true,
  Crefname = true,
  geometry = true,
  newgeometry = true,
  restoregeometry = true,
  pagestyle = true,
  thispagestyle = true,
  fancyhf = true,
  fancyhead = true,
  fancyfoot = true,
  setminted = true,
  lstset = true,
  usetheme = true,
  usecolortheme = true,
  usefonttheme = true,
  useinnertheme = true,
  useoutertheme = true,
  setbeamertemplate = true,
  setbeamercolor = true,
  setbeamerfont = true,
  title = true,
  author = true,
  date = true,
  maketitle = true,
  thanks = true,
  affil = true,
  affiliation = true,
  email = true,
  keywords = true,
  subjclass = true,
}

---LRU cache list and lookup table.
---@type { keys: string[], map: table<string, { png_bytes: string, width_px: integer, height_px: integer }> }
local lru = {
  keys = {},
  map = {},
}

---Per-project renderer state (active daemon, single-flight queue, poisoned dvi_ipc hashes).
---@type table<string, table>
local project_workers = {}

---@type table<string, boolean>
local executable_cache = {}

---@type table<string, { main_sig: string, deps: table<string, string>, result: { lines: string[], hash: string, macro_arities: table<string, integer> } }>
local preamble_cache = {}

local oneshot_seq = 0

---@param bin string
---@return boolean
local function has_executable(bin)
  if executable_cache[bin] == nil then
    executable_cache[bin] = vim.fn.executable(bin) == 1
  end
  return executable_cache[bin]
end

---Compute a fast change signature for an absolute path (buffer changedtick if loaded, else stat mtime/size).
---@param abs_path string
---@return string
local function file_change_sig(abs_path)
  local target = vim.fs.normalize(abs_path)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
      local bname = vim.api.nvim_buf_get_name(bufnr)
      if bname ~= "" and vim.fs.normalize(bname) == target then
        return "buf:" .. tostring(bufnr) .. ":" .. tostring(vim.api.nvim_buf_get_changedtick(bufnr))
      end
    end
  end
  local st = vim.uv.fs_stat(target)
  if not st then
    return "missing"
  end
  local sec = st.mtime and st.mtime.sec or 0
  local nsec = st.mtime and st.mtime.nsec or 0
  return string.format("disk:%d:%d:%d", st.size or 0, sec, nsec)
end

---Safely stop and close a libuv handle.
---@param handle any
local function close_handle(handle)
  if not handle then
    return
  end
  local ok_closing, is_closing = pcall(function()
    return handle:is_closing()
  end)
  if ok_closing and not is_closing then
    if handle.read_stop then
      pcall(handle.read_stop, handle)
    end
    if handle.stop then
      pcall(handle.stop, handle)
    end
    pcall(handle.close, handle)
  end
end

---Terminate a detached child process group cleanly via SIGTERM -> SIGKILL.
---@param pid integer | nil
---@param handle any
local function kill_process_group(pid, handle)
  if type(pid) == "number" and pid > 1 then
    local killed_pg = pcall(vim.uv.kill, -pid, "sigterm")
    if not killed_pg then
      pcall(vim.uv.kill, pid, "sigterm")
    end
    local grace = vim.uv.new_timer()
    if grace then
      grace:start(120, 0, function()
        close_handle(grace)
        if type(pid) == "number" and pid > 1 then
          pcall(vim.uv.kill, -pid, "sigkill")
          pcall(vim.uv.kill, pid, "sigkill")
        end
      end)
    end
  end
  close_handle(handle)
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

---Create a directory and missing parents using vim.uv.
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
    return false, "not a directory: " .. norm
  end
  local missing = {}
  local cur = norm
  while cur and cur ~= "" do
    local st = vim.uv.fs_stat(cur)
    if st then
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
      return false, tostring(err_msg)
    end
  end
  return true, nil
end

---Write raw string content synchronously to a file in `/dev/shm`.
---@param path string
---@param content string
---@return boolean ok
---@return string | nil err
local function write_file_sync(path, content)
  local ok_dir, dir_err = mkdir_p(vim.fs.dirname(path))
  if not ok_dir then
    return false, dir_err
  end
  local fd, open_err = vim.uv.fs_open(path, "w", FILE_MODE)
  if not fd then
    return false, tostring(open_err)
  end
  if #content > 0 then
    local written, werr = vim.uv.fs_write(fd, content, 0)
    if not written then
      vim.uv.fs_close(fd)
      return false, tostring(werr)
    end
  end
  vim.uv.fs_close(fd)
  return true, nil
end

---Read raw file bytes from disk if complete.
---@param path string
---@return string | nil
local function read_file_sync(path)
  local fd = vim.uv.fs_open(path, "r", FILE_MODE)
  if not fd then
    return nil
  end
  local st = vim.uv.fs_fstat(fd)
  if not st or st.type ~= "file" or st.size <= 0 then
    vim.uv.fs_close(fd)
    return nil
  end
  local bytes = vim.uv.fs_read(fd, st.size, 0)
  vim.uv.fs_close(fd)
  return bytes
end

---Parse width and height in pixels from PNG bytes and verify PNG header + IEND trailer.
---@param png_bytes string | nil
---@return integer | nil width_px
---@return integer | nil height_px
function M.parse_png_dimensions(png_bytes)
  if type(png_bytes) ~= "string" or #png_bytes < 36 then
    return nil, nil
  end
  if png_bytes:sub(1, 8) ~= PNG_SIGNATURE then
    return nil, nil
  end
  if png_bytes:sub(13, 16) ~= "IHDR" then
    return nil, nil
  end
  if png_bytes:sub(-12) ~= PNG_IEND_TRAILER then
    return nil, nil
  end
  local b1, b2, b3, b4 = png_bytes:byte(17, 20)
  local h1, h2, h3, h4 = png_bytes:byte(21, 24)
  local w = ((b1 * 256 + b2) * 256 + b3) * 256 + b4
  local h = ((h1 * 256 + h2) * 256 + h3) * 256 + h4
  if w <= 0 or h <= 0 then
    return nil, nil
  end
  return w, h
end

---Convert a 6-digit hex color string (e.g. `"cdd6f4"`) to `dvipng` `"rgb R G B"` floats `[0..1]`.
---@param hex string
---@return string dvipng_rgb
---@return string upper_hex
local function hex_to_dvipng_rgb(hex)
  local clean = tostring(hex or "e6e9ef"):gsub("^#", "")
  if not clean:match("^%x%x%x%x%x%x$") then
    clean = "e6e9ef"
  end
  local r = tonumber(clean:sub(1, 2), 16) / 255.0
  local g = tonumber(clean:sub(3, 4), 16) / 255.0
  local b = tonumber(clean:sub(5, 6), 16) / 255.0
  return string.format("rgb %.4f %.4f %.4f", r, g, b), clean:upper()
end

---Insert or promote an entry in the LRU PNG cache.
---@param key string
---@param val { png_bytes: string, width_px: integer, height_px: integer }
local function lru_put(key, val)
  if lru.map[key] then
    for idx, k in ipairs(lru.keys) do
      if k == key then
        table.remove(lru.keys, idx)
        break
      end
    end
  elseif #lru.keys >= LRU_CAPACITY then
    local oldest = table.remove(lru.keys, 1)
    if oldest then
      lru.map[oldest] = nil
    end
  end
  table.insert(lru.keys, key)
  lru.map[key] = val
end

---Fetch an entry from the LRU PNG cache and mark it recently used.
---@param key string
---@return { png_bytes: string, width_px: integer, height_px: integer } | nil
local function lru_get(key)
  local hit = lru.map[key]
  if not hit then
    return nil
  end
  for idx, k in ipairs(lru.keys) do
    if k == key then
      table.remove(lru.keys, idx)
      table.insert(lru.keys, key)
      break
    end
  end
  return hit
end

---Check whether 1-indexed byte `idx` in `text` is preceded by an odd number of backslashes.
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

---Strip unescaped `%...` comment from a single TeX line.
---@param line string
---@return string
local function strip_tex_comment(line)
  local clean = (line or ""):gsub("\r$", "")
  local i = 1
  while i <= #clean do
    local pct = clean:find("%", i, true)
    if not pct then
      return clean
    end
    if not is_escaped_backslash(clean, pct) then
      return clean:sub(1, pct - 1)
    end
    i = pct + 1
  end
  return clean
end

---Extract raw preamble slice signature (lines before `\begin{document}`) without full parsing.
---@param main_lines string[]
---@return string
local function raw_preamble_signature(main_lines)
  local parts = {}
  for idx = 1, #main_lines do
    local line = main_lines[idx] or ""
    if line:find("\\begin", 1, true) and strip_tex_comment(line):find("\\begin%s*{%s*document%s*}") then
      break
    end
    parts[#parts + 1] = line
  end
  return table.concat(parts, "\n")
end

---Read lines of an absolute path, preferring a loaded dirty Neovim buffer over disk.
---@param abs_path string
---@return string[] | nil
local function read_lines_prefer_buf(abs_path)
  local target = normalize_abs(abs_path)
  local fallback_buf = nil
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
      local bname = vim.api.nvim_buf_get_name(bufnr)
      if bname ~= "" and normalize_abs(bname) == target then
        if vim.bo[bufnr].modified then
          return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
        end
        fallback_buf = bufnr
        break
      end
    end
  end

  local bytes = read_file_sync(target)
  if bytes ~= nil then
    if bytes == "" then
      return {}
    end
    local stripped = bytes:gsub("\n$", "")
    local lines = vim.split(stripped, "\n", { plain = true })
    for idx, l in ipairs(lines) do
      lines[idx] = l:gsub("\r$", "")
    end
    return lines
  end

  if fallback_buf then
    return vim.api.nvim_buf_get_lines(fallback_buf, 0, -1, false)
  end
  return nil
end

---Resolve a local `\input{target}` path inside `cur_dir` or `root_dir`.
---@param root_dir string
---@param cur_dir string
---@param raw_target string
---@return string | nil
local function resolve_local_input(root_dir, cur_dir, raw_target)
  local trimmed = vim.trim(raw_target or ""):gsub('^"', ""):gsub('"$', "")
  if trimmed == "" then
    return nil
  end
  local suffixes = trimmed:match("%.[%a]+$") and { "" } or { "", ".tex" }
  local bases = { cur_dir, root_dir }
  for _, base in ipairs(bases) do
    for _, suf in ipairs(suffixes) do
      local cand = normalize_abs(vim.fs.joinpath(base, trimmed .. suf))
      if vim.uv.fs_stat(cand) ~= nil then
        return cand
      end
      -- Also check loaded unsaved buffers
      for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
          local name = vim.api.nvim_buf_get_name(bufnr)
          if name ~= "" and normalize_abs(name) == cand then
            return cand
          end
        end
      end
    end
  end
  return nil
end

---Filter and inline preamble lines for isolated math rendering (`"dvi_ipc"` or `"pdf_oneshot"`).
---@param project NuxifierProject
---@param backend_mode "dvi_ipc" | "pdf_oneshot"
---@return { lines: string[], hash: string, macro_arities: table<string, integer> }
function M.extract_math_preamble(project, backend_mode)
  local blocked_pkgs = (backend_mode == "dvi_ipc") and DVI_UNSAFE_PACKAGES or PDF_FILTERED_PACKAGES
  local root_dir = normalize_abs(project.root_dir)
  local main_norm = normalize_abs(project.main_tex)
  local main_lines = read_lines_prefer_buf(main_norm) or {}

  local cache_key = main_norm .. "|" .. tostring(backend_mode) .. "|" .. tostring(project.engine or "pdflatex")
  local main_sig = raw_preamble_signature(main_lines)
  local cached = preamble_cache[cache_key]
  if cached and cached.main_sig == main_sig then
    local deps_valid = true
    for dep_path, dep_sig in pairs(cached.deps) do
      if file_change_sig(dep_path) ~= dep_sig then
        deps_valid = false
        break
      end
    end
    if deps_valid then
      return cached.result
    end
  end

  local out = {
    "\\documentclass[12pt]{article}",
  }
  local all_raw_preamble = {}
  local visited = {}
  local dep_sigs = {}
  local saw_amsmath = false
  local saw_amssymb = false
  local saw_xcolor = false

  ---@param file_lines string[]
  ---@param cur_dir string
  ---@param is_main boolean
  ---@param depth integer
  local function walk_lines(file_lines, cur_dir, is_main, depth)
    if depth > 8 then
      return
    end
    local idx = 1
    while idx <= #file_lines do
      local code = strip_tex_comment(file_lines[idx] or "")
      if is_main and code:find("\\begin%s*{%s*document%s*}") then
        break
      end
      table.insert(all_raw_preamble, code)

      local trimmed = vim.trim(code)
      if trimmed == "" then
        idx = idx + 1
      elseif trimmed:find("^\\documentclass%f[%A]") then
        -- Skip original \documentclass (already normalized to 12pt article above).
        -- Also skip multi-line optional `[...]` if unclosed on this line.
        if trimmed:find("%[") and not trimmed:find("%]") then
          while idx < #file_lines do
            idx = idx + 1
            if strip_tex_comment(file_lines[idx] or ""):find("%]") then
              break
            end
          end
        end
        idx = idx + 1
      else
        -- Check `\input{...}` -> inline recursively so filtered packages inside preamble subfiles are cleaned too.
        local input_target = trimmed:match("^\\input%s*{([^}]+)}%s*$")
        if input_target then
          local resolved = resolve_local_input(root_dir, cur_dir, input_target)
          if resolved and not visited[resolved] then
            visited[resolved] = true
            dep_sigs[resolved] = file_change_sig(resolved)
            local sub_lines = read_lines_prefer_buf(resolved)
            if sub_lines then
              walk_lines(sub_lines, vim.fs.dirname(resolved), false, depth + 1)
            end
          end
          idx = idx + 1
        else
          -- Check `\usepackage[opt]{pkg1,pkg2}`
          local opt_part, pkg_list = trimmed:match("^\\usepackage%s*(%b[])%s*{([^}]+)}")
          if not pkg_list then
            pkg_list = trimmed:match("^\\usepackage%s*{([^}]+)}")
          end

          if pkg_list then
            local kept = {}
            for raw_pkg in pkg_list:gmatch("[^,]+") do
              local p = vim.trim(raw_pkg):gsub("%.sty$", "")
              if p ~= "" and not blocked_pkgs[p] then
                table.insert(kept, p)
                if p == "amsmath" or p == "mathtools" then
                  saw_amsmath = true
                elseif p == "amssymb" then
                  saw_amssymb = true
                elseif p == "xcolor" then
                  saw_xcolor = true
                end
              end
            end
            if #kept > 0 then
              if opt_part and #kept == 1 then
                table.insert(out, "\\usepackage" .. opt_part .. "{" .. kept[1] .. "}")
              else
                table.insert(out, "\\usepackage{" .. table.concat(kept, ",") .. "}")
              end
            end
            idx = idx + 1
          else
            -- Check leading command name against dropped setup commands
            local lead_cmd = trimmed:match("^\\([%a]+)%f[%A]")
            if lead_cmd and DROPPED_PREAMBLE_CMDS[lead_cmd] then
              -- Skip multi-line balanced `{...}` arguments belonging to dropped command (e.g. `\hypersetup{\n ... \n}`).
              local depth_brace = 0
              for b = 1, #code do
                local ch = code:sub(b, b)
                if ch == "{" and not is_escaped_backslash(code, b) then
                  depth_brace = depth_brace + 1
                elseif ch == "}" and not is_escaped_backslash(code, b) then
                  depth_brace = depth_brace - 1
                end
              end
              while depth_brace > 0 and idx < #file_lines do
                idx = idx + 1
                local nxt = strip_tex_comment(file_lines[idx] or "")
                for b = 1, #nxt do
                  local ch = nxt:sub(b, b)
                  if ch == "{" and not is_escaped_backslash(nxt, b) then
                    depth_brace = depth_brace + 1
                  elseif ch == "}" and not is_escaped_backslash(nxt, b) then
                    depth_brace = depth_brace - 1
                  end
                end
              end
              idx = idx + 1
            elseif trimmed:find("\\headrulewidth") or trimmed:find("\\footrulewidth") then
              idx = idx + 1
            else
              table.insert(out, code)
              idx = idx + 1
            end
          end
        end
      end
    end
  end

  local has_preamble = false
  for _, raw_l in ipairs(main_lines) do
    local c = strip_tex_comment(raw_l or "")
    if c:find("\\begin%s*{%s*document%s*}") or c:find("\\documentclass%f[%A]") then
      has_preamble = true
      break
    end
  end

  if has_preamble then
    walk_lines(main_lines, vim.fs.dirname(normalize_abs(project.main_tex)), true, 0)
  end

  if not saw_amsmath then
    table.insert(out, "\\usepackage{amsmath}")
  end
  if not saw_amssymb and backend_mode == "dvi_ipc" then
    table.insert(out, "\\usepackage{amssymb}")
  end
  if not saw_xcolor then
    table.insert(out, "\\usepackage{xcolor}")
  end
  table.insert(out, sanitize.PLACEHOLDER_TEX_DEF)
  table.insert(out, "\\pagestyle{empty}")
  table.insert(out, "\\nofiles")

  local joined = table.concat(out, "\n")
  local hash = vim.fn.sha256(backend_mode .. "|" .. tostring(project.engine or "pdflatex") .. "|" .. joined)
  local arities = sanitize.extract_macro_arities(all_raw_preamble)

  local result = {
    lines = out,
    hash = hash,
    macro_arities = arities,
  }
  preamble_cache[cache_key] = {
    main_sig = main_sig,
    deps = dep_sigs,
    result = result,
  }
  return result
end

---Convert a key-value env table into `{ "KEY=VAL", ... }` merged over current environment for `vim.uv.spawn`.
---@param extra_env table<string, string>
---@return string[]
local function build_uv_spawn_env(extra_env)
  local merged = vim.fn.environ()
  for k, v in pairs(extra_env or {}) do
    merged[k] = v
  end
  local list = {}
  for k, v in pairs(merged) do
    table.insert(list, tostring(k) .. "=" .. tostring(v))
  end
  return list
end

---Shut down an active `dvi_ipc` daemon pair for a worker state record.
---@param worker table
local function stop_daemon(worker)
  local d = worker.daemon
  if not d then
    return
  end
  worker.daemon = nil
  d.dead = true

  close_handle(d.boot_timer)
  close_handle(d.step_timer)
  close_handle(d.poll_timer)
  close_handle(d.fs_event)

  if d.tex_stdin then
    pcall(function()
      if not d.tex_stdin:is_closing() then
        d.tex_stdin:write("QUIT\n")
      end
    end)
    close_handle(d.tex_stdin)
  end
  close_handle(d.tex_stdout)
  close_handle(d.tex_stderr)
  close_handle(d.png_stdout)
  close_handle(d.png_stderr)

  kill_process_group(d.tex_pid, d.tex_proc)
  kill_process_group(d.png_pid, d.png_proc)
end

---Boot a fresh persistent `latex -ipc` + `dvipng --follow` daemon pair.
---@param worker table
---@param ws NuxifierWorkspace
---@param math_dir string
---@param pre { lines: string[], hash: string }
---@param dpi integer
---@param fg_hex string
---@param bg_hex string | nil
---@param on_ready fun(ok: boolean, err: string | nil)
local function start_daemon(worker, ws, math_dir, pre, dpi, fg_hex, bg_hex, on_ready)
  stop_daemon(worker)

  local ok_dir, dir_err = mkdir_p(math_dir)
  if not ok_dir then
    vim.schedule(function()
      on_ready(false, dir_err)
    end)
    return
  end

  -- Clean stale page PNGs and old driver.dvi before booting.
  local scan = vim.uv.fs_scandir(math_dir)
  if scan then
    while true do
      local name = vim.uv.fs_scandir_next(scan)
      if not name then
        break
      end
      if name:match("^p%d+%.png$") or name:match("^math_driver%.") then
        pcall(vim.uv.fs_unlink, vim.fs.joinpath(math_dir, name))
      end
    end
  end

  local snippet_path = vim.fs.joinpath(math_dir, "snippet.tex")
  local ok_snip, snip_err = write_file_sync(snippet_path, "$\\phantom{x}$\n")
  if not ok_snip then
    vim.schedule(function()
      on_ready(false, snip_err)
    end)
    return
  end

  local driver_lines = vim.deepcopy(pre.lines)
  vim.list_extend(driver_lines, {
    "\\begin{document}",
    "\\makeatletter",
    "\\def\\nuxquit{QUIT }",
    "\\immediate\\write16{NUXIFIER_READY}",
    "\\loop",
    "  \\errorstopmode",
    "  \\read-1 to \\nuxtrig",
    "  \\ifx\\nuxtrig\\nuxquit\\else",
    "    \\nonstopmode",
    "    \\begingroup",
    "      \\setbox0=\\hbox{\\input{snippet.tex}\\unskip}",
    "      \\dimen0=\\ht0 \\advance\\dimen0 by \\dp0",
    "      \\ifdim\\dimen0>0pt",
    "        \\ifdim\\wd0>0pt",
    "          \\shipout\\vbox{\\kern2pt\\hbox{\\kern2pt\\box0\\kern2pt}\\kern2pt}",
    "          \\immediate\\write16{NUXIFIER_SHIPPED:\\the\\c@page}",
    "          \\global\\advance\\c@page by 1\\relax",
    "        \\else",
    "          \\immediate\\write16{NUXIFIER_EMPTY}",
    "        \\fi",
    "      \\else",
    "        \\immediate\\write16{NUXIFIER_EMPTY}",
    "      \\fi",
    "    \\endgroup",
    "\\repeat",
    "\\makeatother",
    "\\end{document}",
  })

  local driver_path = vim.fs.joinpath(math_dir, "math_driver.tex")
  local ok_drv, drv_err = write_file_sync(driver_path, table.concat(driver_lines, "\n") .. "\n")
  if not ok_drv then
    vim.schedule(function()
      on_ready(false, drv_err)
    end)
    return
  end

  local tex_stdin = vim.uv.new_pipe(false)
  local tex_stdout = vim.uv.new_pipe(false)
  local tex_stderr = vim.uv.new_pipe(false)
  local env_list = build_uv_spawn_env(shadow.build_env(ws))

  local d = {
    hash = pre.hash,
    dpi = dpi,
    fg_hex = fg_hex,
    bg_hex = bg_hex or "",
    math_dir = math_dir,
    snippet_path = snippet_path,
    tex_stdin = tex_stdin,
    tex_stdout = tex_stdout,
    tex_stderr = tex_stderr,
    tex_proc = nil,
    tex_pid = nil,
    png_stdout = nil,
    png_stderr = nil,
    png_proc = nil,
    png_pid = nil,
    fs_event = nil,
    boot_timer = vim.uv.new_timer(),
    step_timer = nil,
    poll_timer = nil,
    out_buf = "",
    phase = "boot_ready",
    page_count = 0,
    on_step = nil,
    dead = false,
  }
  worker.daemon = d

  local boot_settled = false
  local function settle_boot(ok, err)
    if boot_settled then
      return
    end
    boot_settled = true
    close_handle(d.boot_timer)
    d.boot_timer = nil
    if not ok then
      stop_daemon(worker)
    end
    vim.schedule(function()
      on_ready(ok, err)
    end)
  end

  if d.boot_timer then
    d.boot_timer:start(IPC_BOOT_TIMEOUT_MS, 0, function()
      settle_boot(false, "dvi_ipc boot timed out")
    end)
  end

  local function spawn_dvipng_companion()
    local fg_rgb = hex_to_dvipng_rgb(fg_hex)
    local bg_arg = "Transparent"
    if type(bg_hex) == "string" and bg_hex ~= "" then
      bg_arg = (hex_to_dvipng_rgb(bg_hex))
    end

    local png_stdout = vim.uv.new_pipe(false)
    local png_stderr = vim.uv.new_pipe(false)
    d.png_stdout = png_stdout
    d.png_stderr = png_stderr

    local png_handle, png_pid = vim.uv.spawn("dvipng", {
      args = {
        "--follow",
        "-q",
        "-T",
        "tight",
        "-D",
        tostring(dpi),
        "-bg",
        bg_arg,
        "-fg",
        fg_rgb,
        "-o",
        "p%d.png",
        "math_driver.dvi",
      },
      cwd = math_dir,
      env = env_list,
      detached = true,
      stdio = { nil, png_stdout, png_stderr },
    }, function()
      d.dead = true
    end)

    if not png_handle then
      settle_boot(false, "failed to spawn dvipng --follow")
      return
    end
    d.png_proc = png_handle
    d.png_pid = png_pid
    png_stdout:read_start(function() end)
    png_stderr:read_start(function() end)

    -- Wait for warmup `p1.png` to finish writing so dvipng fonts are warm and synced.
    local p1_path = vim.fs.joinpath(math_dir, "p1.png")
    local wait_timer = vim.uv.new_timer()
    d.poll_timer = wait_timer
    local ticks = 0
    wait_timer:start(4, 4, function()
      if d.dead then
        close_handle(wait_timer)
        d.poll_timer = nil
        settle_boot(false, "dvipng exited during warmup")
        return
      end
      ticks = ticks + 1
      local bytes = read_file_sync(p1_path)
      local w = M.parse_png_dimensions(bytes)
      if w then
        close_handle(wait_timer)
        d.poll_timer = nil
        pcall(vim.uv.fs_unlink, p1_path)
        d.phase = "idle"
        d.page_count = 1
        settle_boot(true, nil)
      elseif ticks > 500 then
        close_handle(wait_timer)
        d.poll_timer = nil
        settle_boot(false, "dvipng p1.png warmup timed out")
      end
    end)
  end

  local tex_handle, tex_pid = vim.uv.spawn("latex", {
    args = { "-ipc", "math_driver.tex" },
    cwd = math_dir,
    env = env_list,
    detached = true,
    stdio = { tex_stdin, tex_stdout, tex_stderr },
  }, function()
    d.dead = true
    if d.phase == "boot_ready" or d.phase == "boot_p1" then
      settle_boot(false, "latex -ipc exited during boot")
    elseif d.on_step then
      local cb = d.on_step
      d.on_step = nil
      vim.schedule(function()
        cb(false, nil, true, "latex -ipc exited unexpectedly")
      end)
    end
  end)

  if not tex_handle then
    settle_boot(false, "failed to spawn latex -ipc")
    return
  end

  d.tex_proc = tex_handle
  d.tex_pid = tex_pid
  tex_stderr:read_start(function() end)

  tex_stdout:read_start(function(read_err, chunk)
    if read_err or not chunk or d.dead then
      return
    end
    d.out_buf = d.out_buf .. chunk

    if d.phase == "boot_ready" then
      if d.out_buf:find("NUXIFIER_READY", 1, true) then
        d.out_buf = ""
        d.phase = "boot_p1"
        tex_stdin:write("GO\n")
      end
    elseif d.phase == "boot_p1" then
      if d.out_buf:find("NUXIFIER_SHIPPED:1", 1, true) then
        d.out_buf = ""
        d.phase = "boot_dvipng"
        spawn_dvipng_companion()
      elseif d.out_buf:find("NUXIFIER_EMPTY", 1, true) then
        settle_boot(false, "warmup page 1 produced empty box")
      end
    elseif d.phase == "running" and d.on_step then
      local shipped_page = d.out_buf:match("NUXIFIER_SHIPPED:(%d+)")
      local is_empty = d.out_buf:find("NUXIFIER_EMPTY", 1, true) ~= nil
      if shipped_page or is_empty then
        local bang_msg = d.out_buf:match("\n(! [^\r\n]+)") or d.out_buf:match("^(! [^\r\n]+)")
        local had_tex_err = bang_msg ~= nil
        d.out_buf = ""
        local cb = d.on_step
        d.on_step = nil
        d.phase = "idle"
        local pnum = shipped_page and tonumber(shipped_page) or nil
        if pnum then
          d.page_count = pnum
        end
        cb(true, pnum, had_tex_err, bang_msg)
      end
    end
  end)
end

---Execute a single TeX expression on an active `dvi_ipc` daemon and wait for `p<page>.png`.
---@param worker table
---@param tex_expr string
---@param cb fun(ok: boolean, png_bytes: string | nil, width_px: integer | nil, height_px: integer | nil, had_tex_err: boolean, err: string | nil)
local function run_dvi_ipc_step(worker, tex_expr, cb)
  local d = worker.daemon
  if not d or d.dead or d.phase ~= "idle" then
    vim.schedule(function()
      cb(false, nil, nil, nil, false, "daemon not idle")
    end)
    return
  end

  local ok_w, w_err = write_file_sync(d.snippet_path, tex_expr .. "\n")
  if not ok_w then
    vim.schedule(function()
      cb(false, nil, nil, nil, false, w_err)
    end)
    return
  end

  local settled = false
  local function finish(ok, bytes, w, h, had_err, err_msg)
    if settled then
      return
    end
    settled = true
    close_handle(d.step_timer)
    d.step_timer = nil
    close_handle(d.poll_timer)
    d.poll_timer = nil
    close_handle(d.fs_event)
    d.fs_event = nil
    vim.schedule(function()
      cb(ok, bytes, w, h, had_err, err_msg)
    end)
  end

  d.step_timer = vim.uv.new_timer()
  if d.step_timer then
    d.step_timer:start(IPC_STEP_TIMEOUT_MS, 0, function()
      stop_daemon(worker)
      finish(false, nil, nil, nil, false, "dvi_ipc step timed out")
    end)
  end

  d.out_buf = ""
  d.phase = "running"
  d.on_step = function(step_ok, page_num, had_tex_err, step_err)
    if not step_ok or not page_num then
      finish(false, nil, nil, nil, had_tex_err, step_err or "empty formula box")
      return
    end

    local png_path = vim.fs.joinpath(d.math_dir, string.format("p%d.png", page_num))

    local function try_read_png()
      if settled then
        return true
      end
      local bytes = read_file_sync(png_path)
      local w, h = M.parse_png_dimensions(bytes)
      if w and h and bytes then
        pcall(vim.uv.fs_unlink, png_path)
        finish(true, bytes, w, h, had_tex_err, step_err)
        return true
      end
      return false
    end

    if try_read_png() then
      return
    end

    -- Combine libuv fs_event (Linux inotify) with a fast 2 ms fallback timer so PNG completion wakes immediately.
    local fse = vim.uv.new_fs_event()
    d.fs_event = fse
    if fse then
      pcall(function()
        fse:start(d.math_dir, {}, function(_, fname)
          if not fname or fname == string.format("p%d.png", page_num) then
            try_read_png()
          end
        end)
      end)
    end

    local poll = vim.uv.new_timer()
    d.poll_timer = poll
    if poll then
      poll:start(2, 2, function()
        if d.dead then
          finish(false, nil, nil, nil, had_tex_err, "dvipng exited")
          return
        end
        try_read_png()
      end)
    end
  end

  d.tex_stdin:write("GO\n")
end

---Execute a one-shot PDF + `pdftocairo` (or `pdftoppm`) render for `lualatex`, `xelatex`, `tikzcd`, or fallback.
---@param project NuxifierProject
---@param ws NuxifierWorkspace
---@param math_dir string
---@param pre { lines: string[], hash: string }
---@param tex_expr string
---@param dpi integer
---@param fg_hex string
---@param bg_hex string | nil
---@param cb fun(ok: boolean, png_bytes: string | nil, width_px: integer | nil, height_px: integer | nil, err: string | nil)
local function run_pdf_oneshot(project, ws, math_dir, pre, tex_expr, dpi, fg_hex, bg_hex, cb)
  local ok_dir, dir_err = mkdir_p(math_dir)
  if not ok_dir then
    vim.schedule(function()
      cb(false, nil, nil, nil, dir_err)
    end)
    return
  end

  oneshot_seq = oneshot_seq + 1
  local job = string.format("oneshot_%d", oneshot_seq)
  local _, upper_fg = hex_to_dvipng_rgb(fg_hex)
  local has_bg = type(bg_hex) == "string" and bg_hex ~= ""
  local _, upper_bg = hex_to_dvipng_rgb(bg_hex or "1e1e2e")

  local doc = vim.deepcopy(pre.lines)
  table.insert(doc, string.format("\\definecolor{nuxfg}{HTML}{%s}", upper_fg))
  if has_bg then
    table.insert(doc, string.format("\\definecolor{nuxbg}{HTML}{%s}", upper_bg))
  end

  vim.list_extend(doc, {
    "\\begin{document}",
    "\\setbox0=\\hbox{\\color{nuxfg}" .. tex_expr .. "\\unskip}",
    "\\dimen0=\\ht0 \\advance\\dimen0 by \\dp0",
    "\\ifdim\\dimen0>0pt",
    "  \\advance\\dimen0 by 6pt",
    "  \\dimen2=\\wd0 \\advance\\dimen2 by 6pt",
    has_bg and "  \\pagecolor{nuxbg}" or "",
    "  \\ifdefined\\pagewidth",
    "    \\pagewidth=\\dimen2 \\pageheight=\\dimen0 \\horigin=0pt \\vorigin=0pt",
    "    \\shipout\\vbox to \\dimen0{\\vfill\\hbox to \\dimen2{\\hfill\\box0\\hfill}\\vfill}",
    "  \\else",
    "    \\pdfpagewidth=\\dimen2 \\pdfpageheight=\\dimen0",
    "    \\ifdefined\\pdfhorigin",
    "      \\pdfhorigin=0pt \\pdfvorigin=0pt",
    "      \\shipout\\vbox to \\dimen0{\\vfill\\hbox to \\dimen2{\\hfill\\box0\\hfill}\\vfill}",
    "    \\else",
    "      \\shipout\\vbox{\\kern-1in\\moveleft1in\\vbox to \\dimen0{\\vfill\\hbox to \\dimen2{\\hfill\\box0\\hfill}\\vfill}}",
    "    \\fi",
    "  \\fi",
    "\\fi",
    "\\end{document}",
  })

  local tex_file = vim.fs.joinpath(math_dir, job .. ".tex")
  local pdf_file = vim.fs.joinpath(math_dir, job .. ".pdf")
  local out_base = vim.fs.joinpath(math_dir, job .. "_out")
  local png_file = out_base .. ".png"

  local function cleanup_oneshot()
    for _, ext in ipairs({ ".tex", ".pdf", ".log", ".aux", "_out.png" }) do
      pcall(vim.uv.fs_unlink, vim.fs.joinpath(math_dir, job .. ext))
    end
  end

  local ok_w, w_err = write_file_sync(tex_file, table.concat(doc, "\n") .. "\n")
  if not ok_w then
    vim.schedule(function()
      cb(false, nil, nil, nil, w_err)
    end)
    return
  end

  local engine = project.engine or "pdflatex"
  if vim.fn.executable(engine) ~= 1 then
    engine = "pdflatex"
  end

  local env = shadow.build_env(ws)
  vim.system(
    { engine, "-interaction=nonstopmode", "-halt-on-error", job .. ".tex" },
    { cwd = math_dir, env = env, text = true, timeout = ONESHOT_TIMEOUT_MS, detach = true },
    function(tex_res)
      if not tex_res or tex_res.code ~= 0 or vim.uv.fs_stat(pdf_file) == nil then
        cleanup_oneshot()
        vim.schedule(function()
          cb(false, nil, nil, nil, "oneshot TeX compile failed")
        end)
        return
      end

      local raster_cmd
      if vim.fn.executable("pdftocairo") == 1 then
        raster_cmd = { "pdftocairo", "-png", "-singlefile", "-r", tostring(dpi) }
        if not has_bg then
          table.insert(raster_cmd, 4, "-transp")
        end
        table.insert(raster_cmd, pdf_file)
        table.insert(raster_cmd, out_base)
      elseif vim.fn.executable("pdftoppm") == 1 then
        raster_cmd = { "pdftoppm", "-png", "-singlefile", "-r", tostring(dpi), pdf_file, out_base }
      else
        cleanup_oneshot()
        vim.schedule(function()
          cb(false, nil, nil, nil, "neither pdftocairo nor pdftoppm found in PATH")
        end)
        return
      end

      vim.system(raster_cmd, { cwd = math_dir, text = true, timeout = ONESHOT_TIMEOUT_MS, detach = true }, function(r_res)
        if not r_res or r_res.code ~= 0 then
          cleanup_oneshot()
          vim.schedule(function()
            cb(false, nil, nil, nil, "PDF-to-PNG rasterizer failed")
          end)
          return
        end
        local bytes = read_file_sync(png_file)
        local w, h = M.parse_png_dimensions(bytes)
        cleanup_oneshot()
        vim.schedule(function()
          if w and h and bytes then
            cb(true, bytes, w, h, nil)
          else
            cb(false, nil, nil, nil, "invalid PNG output from rasterizer")
          end
        end)
      end)
    end
  )
end

---Ensure per-project worker table exists.
---@param hash string
---@return table
local function ensure_worker(hash)
  if not project_workers[hash] then
    project_workers[hash] = {
      busy = false,
      pending = nil,
      daemon = nil,
      poisoned_dvi = {},
    }
  end
  return project_workers[hash]
end

---Render a prepared formula asynchronously (coalescing queued requests per project and checking LRU cache).
---@param project NuxifierProject
---@param req NuxifierMathRenderRequest
---@param cb fun(res: NuxifierMathRenderResult)
function M.render(project, req, cb)
  local t0 = vim.uv.hrtime()
  local prep = req and req.prepared
  if not prep or prep.is_empty or type(prep.tex_expr) ~= "string" or prep.tex_expr == "" then
    vim.schedule(function()
      cb({
        ok = false,
        duration_ms = 0,
        err = "empty formula",
      })
    end)
    return
  end

  local cfg = config.get()
  local ws, ws_err = req.ws, nil
  if not ws then
    ws, ws_err = shadow.ensure(project, cfg)
  end
  if not ws then
    vim.schedule(function()
      cb({
        ok = false,
        duration_ms = (vim.uv.hrtime() - t0) / 1e6,
        err = ws_err or "failed to initialize shadow workspace",
      })
    end)
    return
  end

  local worker = ensure_worker(project.project_hash)
  local dpi = tonumber(req.dpi) or 220
  local fg_hex = (req.fg_hex or "e6e9ef"):gsub("^#", ""):lower()
  local bg_hex = req.bg_hex and req.bg_hex:gsub("^#", ""):lower() or nil

  -- Choose backend: dvi_ipc when engine == pdflatex, latex & dvipng exist, and formula doesn't require PDF.
  local requested_backend = req.backend or "auto"
  local can_dvi = (project.engine == "pdflatex" or project.engine == nil)
    and not prep.requires_pdf
    and has_executable("latex")
    and has_executable("dvipng")

  local use_dvi = (requested_backend == "dvi_ipc") or (requested_backend == "auto" and can_dvi)
  local backend_mode = use_dvi and "dvi_ipc" or "pdf_oneshot"
  local pre = (backend_mode == "dvi_ipc" and req.pre_dvi) or M.extract_math_preamble(project, backend_mode)

  if use_dvi and worker.poisoned_dvi[pre.hash] and requested_backend == "auto" then
    use_dvi = false
    backend_mode = "pdf_oneshot"
    pre = M.extract_math_preamble(project, "pdf_oneshot")
  end

  local cache_key = vim.fn.sha256(
    table.concat({
      pre.hash,
      backend_mode,
      tostring(dpi),
      fg_hex,
      bg_hex or "transp",
      prep.tex_expr,
    }, "|")
  )

  local hit = lru_get(cache_key)
  if hit then
    vim.schedule(function()
      cb({
        ok = true,
        png_bytes = hit.png_bytes,
        width_px = hit.width_px,
        height_px = hit.height_px,
        backend = "cache",
        used_fallback_expr = false,
        duration_ms = (vim.uv.hrtime() - t0) / 1e6,
      })
    end)
    return
  end

  -- Single-flight queue: if a render is currently executing for this project, supersede any older pending request.
  if worker.busy then
    if worker.pending and worker.pending.cb then
      local cancelled_cb = worker.pending.cb
      vim.schedule(function()
        cancelled_cb({
          ok = false,
          cancelled = true,
          duration_ms = 0,
          err = "superseded by newer formula edit",
        })
      end)
    end
    worker.pending = {
      project = project,
      req = req,
      cb = cb,
    }
    return
  end

  worker.busy = true
  local math_dir = vim.fs.joinpath(ws.base_dir, "math")

  local function drain_next(result)
    worker.busy = false
    local next_item = worker.pending
    worker.pending = nil
    vim.schedule(function()
      cb(result)
    end)
    if next_item then
      M.render(next_item.project, next_item.req, next_item.cb)
    end
  end

  local function execute_pdf_fallback()
    local pdf_pre = (backend_mode == "pdf_oneshot") and pre or M.extract_math_preamble(project, "pdf_oneshot")
    run_pdf_oneshot(project, ws, math_dir, pdf_pre, prep.tex_expr, dpi, fg_hex, bg_hex, function(ok, bytes, w, h, err)
      if ok and bytes and w and h then
        lru_put(cache_key, { png_bytes = bytes, width_px = w, height_px = h })
        drain_next({
          ok = true,
          png_bytes = bytes,
          width_px = w,
          height_px = h,
          backend = "pdf_oneshot",
          used_fallback_expr = false,
          duration_ms = (vim.uv.hrtime() - t0) / 1e6,
        })
        return
      end

      if prep.fallback_tex_expr then
        run_pdf_oneshot(
          project,
          ws,
          math_dir,
          pdf_pre,
          prep.fallback_tex_expr,
          dpi,
          fg_hex,
          bg_hex,
          function(ok2, b2, w2, h2, err2)
            if ok2 and b2 and w2 and h2 then
              drain_next({
                ok = true,
                png_bytes = b2,
                width_px = w2,
                height_px = h2,
                backend = "pdf_oneshot",
                used_fallback_expr = true,
                duration_ms = (vim.uv.hrtime() - t0) / 1e6,
              })
            else
              drain_next({
                ok = false,
                backend = "pdf_oneshot",
                duration_ms = (vim.uv.hrtime() - t0) / 1e6,
                err = err2 or err or "pdf_oneshot render failed",
              })
            end
          end
        )
        return
      end

      drain_next({
        ok = false,
        backend = "pdf_oneshot",
        duration_ms = (vim.uv.hrtime() - t0) / 1e6,
        err = err or "pdf_oneshot render failed",
      })
    end)
  end

  if not use_dvi then
    execute_pdf_fallback()
    return
  end

  local function run_on_ready_daemon()
    run_dvi_ipc_step(worker, prep.tex_expr, function(ok, bytes, w, h, had_tex_err, step_err)
      if ok and bytes and w and h and not had_tex_err then
        lru_put(cache_key, { png_bytes = bytes, width_px = w, height_px = h })
        drain_next({
          ok = true,
          png_bytes = bytes,
          width_px = w,
          height_px = h,
          backend = "dvi_ipc",
          used_fallback_expr = false,
          duration_ms = (vim.uv.hrtime() - t0) / 1e6,
        })
        return
      end

      -- If TeX reported an error (e.g. undefined trailing macro `\vareps`) and a stripped fallback exists, retry immediately!
      if prep.fallback_tex_expr and worker.daemon and not worker.daemon.dead and worker.daemon.phase == "idle" then
        run_dvi_ipc_step(worker, prep.fallback_tex_expr, function(ok2, b2, w2, h2, had_err2, err2)
          if ok2 and b2 and w2 and h2 and not had_err2 then
            drain_next({
              ok = true,
              png_bytes = b2,
              width_px = w2,
              height_px = h2,
              backend = "dvi_ipc",
              used_fallback_expr = true,
              duration_ms = (vim.uv.hrtime() - t0) / 1e6,
            })
          else
            drain_next({
              ok = false,
              backend = "dvi_ipc",
              duration_ms = (vim.uv.hrtime() - t0) / 1e6,
              err = err2 or step_err or "TeX error in formula",
            })
          end
        end)
        return
      end

      drain_next({
        ok = false,
        backend = "dvi_ipc",
        duration_ms = (vim.uv.hrtime() - t0) / 1e6,
        err = step_err or "TeX error in formula",
      })
    end)
  end

  local d = worker.daemon
  local needs_boot = (not d)
    or d.dead
    or d.phase ~= "idle"
    or d.hash ~= pre.hash
    or d.dpi ~= dpi
    or d.fg_hex ~= fg_hex
    or d.bg_hex ~= (bg_hex or "")
    or d.page_count >= MAX_DAEMON_PAGES

  if not needs_boot then
    run_on_ready_daemon()
    return
  end

  start_daemon(worker, ws, math_dir, pre, dpi, fg_hex, bg_hex, function(boot_ok, boot_err)
    if boot_ok then
      run_on_ready_daemon()
    elseif requested_backend == "auto" then
      worker.poisoned_dvi[pre.hash] = true
      execute_pdf_fallback()
    else
      drain_next({
        ok = false,
        backend = "dvi_ipc",
        duration_ms = (vim.uv.hrtime() - t0) / 1e6,
        err = boot_err or "failed to start dvi_ipc daemon",
      })
    end
  end)
end

---Stop any running math worker daemons for `project_hash`.
---@param project_hash string
function M.stop(project_hash)
  local w = project_workers[project_hash]
  if not w then
    return
  end
  stop_daemon(w)
  if w.pending and w.pending.cb then
    local cancelled_cb = w.pending.cb
    w.pending = nil
    vim.schedule(function()
      cancelled_cb({
        ok = false,
        cancelled = true,
        duration_ms = 0,
        err = "stopped",
      })
    end)
  end
  w.busy = false
end

---Stop all running math worker daemons across all projects and clear cache.
function M.shutdown()
  for hash, w in pairs(project_workers) do
    stop_daemon(w)
    w.pending = nil
    w.busy = false
    project_workers[hash] = nil
  end
  lru.keys = {}
  lru.map = {}
  preamble_cache = {}
  executable_cache = {}
end

---Clear LRU cache (e.g. on ColorScheme or manual preamble rebuild).
function M.clear_cache()
  lru.keys = {}
  lru.map = {}
  preamble_cache = {}
end

return M
