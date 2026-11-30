---Project root and TeX engine detection.
---See DESIGN.md (Engine Detection, Module Boundaries) and TASKS.md (Slice 1).

local config = require("nuxifier.config")

---@alias NuxifierResolvedEngine "pdflatex" | "lualatex" | "xelatex"

---@class NuxifierMagicComments
---@field root string | nil
---@field program string | nil

---@class NuxifierProject
---@field root_dir string Absolute path to the project root directory.
---@field main_tex string Absolute path to the entrypoint .tex file.
---@field jobname string Base filename of main_tex without extension.
---@field engine NuxifierResolvedEngine Resolved TeX engine.
---@field project_hash string Deterministic SHA-256 prefix identifying this project.

local M = {}

local MAGIC_COMMENT_MAX_LINES = 20
local MAX_ROOT_CHAIN_DEPTH = 10
local MAX_UPWARD_SCAN_DEPTH = 10

---@type table<string, boolean>
local VALID_ENGINES = {
  pdflatex = true,
  lualatex = true,
  xelatex = true,
}

---@type table<string, integer>
local ROOT_NAME_PRIORITY = {
  ["main.tex"] = 1,
  ["root.tex"] = 2,
  ["master.tex"] = 3,
  ["paper.tex"] = 5,
  ["thesis.tex"] = 6,
  ["index.tex"] = 7,
}

---Normalize a path to a clean absolute path without trailing slash (except "/").
---@param path string
---@return string
local function normalize_abs(path)
  local abs = path
  if not vim.startswith(abs, "/") then
    abs = vim.fn.fnamemodify(abs, ":p")
  end
  return vim.fs.normalize(abs)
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

---Read file lines from an open buffer if loaded, otherwise from disk via vim.uv.
---@param abs_path string
---@return string[] | nil
local function read_lines(abs_path)
  local loaded = find_loaded_buf(abs_path)
  if loaded then
    return vim.api.nvim_buf_get_lines(loaded, 0, -1, false)
  end

  local fd = vim.uv.fs_open(abs_path, "r", 438)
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

  local lines = vim.split(data, "\n", { plain = true })
  for idx, line in ipairs(lines) do
    if line:sub(-1) == "\r" then
      lines[idx] = line:sub(1, -2)
    end
  end
  return lines
end

---Check whether a file exists either as a loaded buffer or as a regular file on disk.
---@param abs_path string
---@return boolean
local function file_exists(abs_path)
  if find_loaded_buf(abs_path) ~= nil then
    return true
  end
  local stat = vim.uv.fs_stat(abs_path)
  return stat ~= nil and stat.type == "file"
end

---Check whether lines contain an uncommented `\documentclass`.
---@param lines string[]
---@return boolean
local function has_documentclass(lines)
  for _, line in ipairs(lines) do
    local code = strip_tex_comment(line)
    if code:find("\\documentclass%f[%A]") then
      return true
    end
  end
  return false
end

---Collect all package names loaded via `\usepackage` or `\RequirePackage` in preamble lines.
---@param lines string[]
---@return table<string, boolean>
local function collect_preamble_packages(lines)
  local preamble_chunks = {}
  for _, line in ipairs(lines) do
    local code = strip_tex_comment(line)
    local doc_idx = code:find("\\begin%s*{%s*document%s*}")
    if doc_idx then
      if doc_idx > 1 then
        table.insert(preamble_chunks, code:sub(1, doc_idx - 1))
      end
      break
    end
    table.insert(preamble_chunks, code)
  end

  local text = table.concat(preamble_chunks, " ")
  local pkgs = {}
  local pos = 1
  local len = #text

  while pos <= len do
    local s, e = text:find("\\[uR][%a]+", pos)
    if not s then
      break
    end
    local cmd = text:sub(s, e)
    pos = e + 1
    if cmd == "\\usepackage" or cmd == "\\RequirePackage" then
      local p = pos
      while p <= len and text:sub(p, p):match("%s") do
        p = p + 1
      end
      if p <= len and text:sub(p, p) == "[" then
        local _, close_opt = text:find("%b[]", p)
        if close_opt then
          p = close_opt + 1
          while p <= len and text:sub(p, p):match("%s") do
            p = p + 1
          end
        end
      end
      if p <= len and text:sub(p, p) == "{" then
        local _, close_brace = text:find("%b{}", p)
        if close_brace then
          local inner = text:sub(p + 1, close_brace - 1)
          for pkg in inner:gmatch("[^,]+") do
            local trimmed = vim.trim(pkg)
            if trimmed ~= "" then
              pkgs[trimmed] = true
            end
          end
          pos = close_brace + 1
        end
      end
    end
  end

  return pkgs
end

---Check whether a candidate root file references `target_abs` via `\input`, `\include`, etc.
---@param candidate_dir string
---@param lines string[]
---@param target_abs string
---@return boolean
local function references_file(candidate_dir, lines, target_abs)
  local norm_target = normalize_abs(target_abs)
  local target_noext = norm_target:gsub("%.tex$", "")

  for _, line in ipairs(lines) do
    local code = strip_tex_comment(line)
    for cmd, raw_arg in code:gmatch("\\([%a]+)%s*(%b{})") do
      if cmd == "input" or cmd == "include" or cmd == "subfile" or cmd == "InputIfFileExists" then
        local arg = vim.trim(raw_arg:sub(2, -2))
        if arg ~= "" then
          local resolved = vim.startswith(arg, "/") and normalize_abs(arg)
            or normalize_abs(vim.fs.joinpath(candidate_dir, arg))
          local resolved_noext = resolved:gsub("%.tex$", "")
          if resolved == norm_target or resolved_noext == target_noext then
            return true
          end
        end
      end
    end
  end

  return false
end

---Check whether `dir` contains a repository or LaTeX root boundary marker.
---@param dir string
---@return boolean
local function has_project_boundary(dir)
  for _, marker in ipairs({ ".git", ".latexmkrc", "latexmkrc" }) do
    if vim.uv.fs_stat(vim.fs.joinpath(dir, marker)) ~= nil then
      return true
    end
  end
  return false
end

---Scan upward from `start_dir` for a `.tex` file containing `\documentclass`.
---@param buf_path string
---@return string | nil
local function scan_upward_for_root(buf_path)
  local home_dir = vim.env.HOME and normalize_abs(vim.env.HOME) or nil
  local dir = vim.fs.dirname(buf_path)
  local depth = 0

  while dir and dir ~= "" and depth <= MAX_UPWARD_SCAN_DEPTH do
    local seen = {}
    local tex_files = {}

    local handle = vim.uv.fs_scandir(dir)
    if handle then
      while true do
        local name, entry_type = vim.uv.fs_scandir_next(handle)
        if not name then
          break
        end
        if name:sub(-4):lower() == ".tex" and (entry_type == "file" or entry_type == "link" or entry_type == nil) then
          local full = normalize_abs(vim.fs.joinpath(dir, name))
          local st = vim.uv.fs_stat(full)
          if st and st.type == "file" and not seen[full] then
            seen[full] = true
            table.insert(tex_files, full)
          end
        end
      end
    end

    -- Also consider loaded unsaved .tex buffers located directly in `dir`.
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_is_loaded(b) then
        local bname = vim.api.nvim_buf_get_name(b)
        if bname ~= "" and bname:sub(-4):lower() == ".tex" then
          local full = normalize_abs(bname)
          if vim.fs.dirname(full) == dir and not seen[full] then
            seen[full] = true
            table.insert(tex_files, full)
          end
        end
      end
    end

    local dir_tex_name = vim.fs.basename(dir) .. ".tex"
    local candidates = {}
    for _, full in ipairs(tex_files) do
      local lines = read_lines(full)
      if lines and has_documentclass(lines) then
        local base = vim.fs.basename(full)
        local prio = ROOT_NAME_PRIORITY[base]
        if not prio then
          prio = (base == dir_tex_name) and 4 or 100
        end
        table.insert(candidates, {
          path = full,
          refs_current = references_file(dir, lines, buf_path),
          prio = prio,
        })
      end
    end

    if #candidates > 0 then
      table.sort(candidates, function(a, b)
        if a.refs_current ~= b.refs_current then
          return a.refs_current
        end
        if a.prio ~= b.prio then
          return a.prio < b.prio
        end
        return a.path < b.path
      end)
      return candidates[1].path
    end

    if has_project_boundary(dir) then
      break
    end

    local parent = vim.fs.dirname(dir)
    if not parent or parent == dir or parent == "/" or parent == "/tmp" or (home_dir and parent == home_dir) then
      break
    end

    dir = parent
    depth = depth + 1
  end

  return nil
end

---Resolve a `% !TEX root` chain starting from `start_path` and its lines.
---@param start_path string
---@param start_lines string[]
---@return string | nil resolved_main
---@return string | nil err
local function resolve_magic_root_chain(start_path, start_lines)
  local current_path = start_path
  local current_lines = start_lines
  local visited = { [start_path] = true }

  for _ = 1, MAX_ROOT_CHAIN_DEPTH do
    local mc = M.parse_magic_comments(current_lines)
    if not mc.root then
      return current_path, nil
    end

    local raw_root = mc.root
    local candidate = vim.startswith(raw_root, "/") and normalize_abs(raw_root)
      or normalize_abs(vim.fs.joinpath(vim.fs.dirname(current_path), raw_root))

    if not file_exists(candidate) and not candidate:lower():match("%.tex$") then
      local with_ext = candidate .. ".tex"
      if file_exists(with_ext) then
        candidate = with_ext
      end
    end

    if not file_exists(candidate) then
      return nil, "nuxifier.root.detect: % !TEX root target not found: " .. candidate
    end

    if visited[candidate] then
      return nil, "nuxifier.root.detect: cyclic % !TEX root reference involving " .. candidate
    end
    visited[candidate] = true

    local next_lines = read_lines(candidate)
    if not next_lines then
      return nil, "nuxifier.root.detect: failed to read % !TEX root target: " .. candidate
    end

    current_path = candidate
    current_lines = next_lines
  end

  return nil, "nuxifier.root.detect: % !TEX root chain exceeded maximum depth"
end

---Parse leading `% !TEX root` and `% !TEX program` directives from file lines.
---@param lines string[]
---@return NuxifierMagicComments
function M.parse_magic_comments(lines)
  ---@type NuxifierMagicComments
  local result = {
    root = nil,
    program = nil,
  }

  if type(lines) ~= "table" then
    return result
  end

  local limit = math.min(#lines, MAGIC_COMMENT_MAX_LINES)
  for i = 1, limit do
    local line = lines[i]
    if type(line) == "string" then
      line = line:gsub("\r$", "")
      local body = line:match("^%s*%%+%s*![Tt][Ee][Xx]%s+(.+)$")
      if body then
        local key, val = body:match("^([%a%-]+)%s*=%s*(.-)%s*$")
        if key and val and val ~= "" then
          local k = key:lower()
          if k == "root" and not result.root then
            if
              #val >= 2
              and ((val:sub(1, 1) == '"' and val:sub(-1) == '"') or (val:sub(1, 1) == "'" and val:sub(-1) == "'"))
            then
              val = val:sub(2, -2)
            end
            if val ~= "" then
              result.root = val
            end
          elseif (k == "program" or k == "ts-program") and not result.program then
            result.program = val:lower()
          end
        end
      end
    end
  end

  return result
end

---Resolve the TeX engine from config override, magic comments, or package heuristics.
---@param main_tex string
---@param lines string[] | nil
---@param cfg NuxifierConfig | nil
---@return NuxifierResolvedEngine
function M.detect_engine(main_tex, lines, cfg)
  local resolved_cfg = cfg or config.get()
  local configured_engine = resolved_cfg and resolved_cfg.compiler and resolved_cfg.compiler.engine
  if configured_engine and configured_engine ~= "auto" and VALID_ENGINES[configured_engine] then
    return configured_engine
  end

  local source_lines = lines
  if not source_lines and type(main_tex) == "string" and main_tex ~= "" then
    source_lines = read_lines(normalize_abs(main_tex))
  end

  if source_lines then
    local mc = M.parse_magic_comments(source_lines)
    if mc.program and VALID_ENGINES[mc.program] then
      return mc.program
    end

    local pkgs = collect_preamble_packages(source_lines)
    if pkgs["luacode"] or pkgs["luatexbase"] or pkgs["luatextra"] then
      return "lualatex"
    end
    if pkgs["xetex"] or pkgs["xeCJK"] then
      return "xelatex"
    end
    if pkgs["fontspec"] or pkgs["unicode-math"] or pkgs["polyglossia"] then
      if vim.fn.executable("lualatex") == 1 then
        return "lualatex"
      end
      return "xelatex"
    end
  end

  return "pdflatex"
end

---Compute a stable short hash for a (root_dir, main_tex) pair.
---@param root_dir string
---@param main_tex string
---@return string
function M.hash_project(root_dir, main_tex)
  local norm_root = normalize_abs(root_dir)
  local norm_main = normalize_abs(main_tex)
  local payload = string.format("%d:%s|%d:%s", #norm_root, norm_root, #norm_main, norm_main)
  return vim.fn.sha256(payload):sub(1, 16)
end

---Detect the project root, main .tex file, and engine for a buffer.
---@param bufnr integer | nil
---@param cfg NuxifierConfig | nil
---@return NuxifierProject | nil project
---@return string | nil err
function M.detect(bufnr, cfg)
  local target_buf = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  if not vim.api.nvim_buf_is_valid(target_buf) then
    return nil, "nuxifier.root.detect: invalid buffer handle"
  end

  local raw_name = vim.api.nvim_buf_get_name(target_buf)
  if raw_name == "" then
    return nil, "nuxifier.root.detect: buffer has no associated file path"
  end

  local buf_path = normalize_abs(raw_name)
  local buf_lines = vim.api.nvim_buf_get_lines(target_buf, 0, -1, false)
  local mc = M.parse_magic_comments(buf_lines)

  local main_tex = nil
  if mc.root then
    local resolved, err = resolve_magic_root_chain(buf_path, buf_lines)
    if not resolved then
      return nil, err
    end
    main_tex = resolved
  elseif has_documentclass(buf_lines) then
    main_tex = buf_path
  else
    main_tex = scan_upward_for_root(buf_path) or buf_path
  end

  local root_dir = vim.fs.dirname(main_tex)
  local basename = vim.fs.basename(main_tex)
  local jobname = basename:gsub("%.[^%.]+$", "")
  if jobname == "" then
    jobname = basename
  end

  local main_lines = (main_tex == buf_path) and buf_lines or read_lines(main_tex)
  local engine = M.detect_engine(main_tex, main_lines, cfg)
  local project_hash = M.hash_project(root_dir, main_tex)

  ---@type NuxifierProject
  local project = {
    root_dir = root_dir,
    main_tex = main_tex,
    jobname = jobname,
    engine = engine,
    project_hash = project_hash,
  }
  return project, nil
end

return M
