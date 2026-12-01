---Async TeX log parser, vim.diagnostic publisher, and document outline extractor.
---See DESIGN.md (Async TeX Log Parsing) and TASKS.md (Slice 4).

local config = require("nuxifier.config")

---@class NuxifierDiagnosticItem
---@field file string Real absolute path to the affected source file.
---@field lnum integer 0-indexed line number for vim.diagnostic.
---@field col integer 0-indexed column number for vim.diagnostic.
---@field severity integer vim.diagnostic.severity value.
---@field message string Human-readable diagnostic message.
---@field source string Diagnostic source name ("nuxifier", "biber", or "bibtex").

---@class NuxifierOutlineItem
---@field kind "chapter" | "section" | "subsection" | "subsubsection" | "frame" | "label"
---@field text string Heading title or label name.
---@field file string Absolute path to the source file.
---@field lnum integer 1-indexed line number.

---@class NuxifierDiagnosticCounts
---@field errors integer
---@field warnings integer

local M = {}

local FILE_MODE = 438 -- 0666
local READ_CHUNK_SIZE = 65536
local TEX_WRAP_COL = 79
local MAX_OUTLINE_FILES = 512

local diagnostic_ns = nil
---@type table<string, table<integer, boolean>>
local published_bufs_by_key = {}

---@type table<string, boolean>
local KNOWN_FILE_EXTS = {
  tex = true,
  sty = true,
  cls = true,
  clo = true,
  def = true,
  cfg = true,
  fd = true,
  aux = true,
  bbl = true,
  bcf = true,
  blg = true,
  toc = true,
  lof = true,
  lot = true,
  out = true,
  nav = true,
  snm = true,
  vrb = true,
  ldf = true,
  ltx = true,
  dtx = true,
  ins = true,
  bib = true,
  tikz = true,
  pgf = true,
  log = true,
  inc = true,
}

---@type table<string, boolean>
local AUX_FILE_EXTS = {
  aux = true,
  bbl = true,
  bcf = true,
  blg = true,
  toc = true,
  lof = true,
  lot = true,
  out = true,
  nav = true,
  snm = true,
  vrb = true,
  fd = true,
  clo = true,
  def = true,
  cfg = true,
}

---@type table<string, boolean>
local VERBATIM_ENVS = {
  verbatim = true,
  ["verbatim*"] = true,
  lstlisting = true,
  minted = true,
  comment = true,
}

---@type table<string, string>
local OUTLINE_SECTION_CMDS = {
  chapter = "chapter",
  section = "section",
  subsection = "subsection",
  subsubsection = "subsubsection",
}

---@type table<string, boolean>
local OUTLINE_INCLUDE_CMDS = {
  input = true,
  include = true,
  subfile = true,
  InputIfFileExists = true,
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

---Escape a literal string for Lua pattern matching.
---@param str string
---@return string
local function escape_lua_pattern(str)
  return (str:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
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

---Check whether a file exists as a loaded buffer or regular file on disk.
---@param abs_path string
---@return boolean
local function file_exists(abs_path)
  if find_loaded_buf(abs_path) ~= nil then
    return true
  end
  local st = vim.uv.fs_stat(abs_path)
  return st ~= nil and st.type == "file"
end

---Read lines from a loaded buffer if available, otherwise from disk via vim.uv.
---@param abs_path string
---@return string[] | nil
local function read_lines(abs_path)
  local loaded = find_loaded_buf(abs_path)
  if loaded then
    return vim.api.nvim_buf_get_lines(loaded, 0, -1, false)
  end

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

  if data == "" then
    return {}
  end
  local stripped = data:gsub("\n$", "")
  local lines = vim.split(stripped, "\n", { plain = true })
  for idx, line in ipairs(lines) do
    if line:sub(-1) == "\r" then
      lines[idx] = line:sub(1, -2)
    end
  end
  return lines
end

---Strip an unescaped TeX comment (`%...`) from a line.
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

---Replace inline `\verb|...|` and `\verb*|...|` spans with spaces to prevent false command hits.
---@param line string
---@return string
local function strip_verb_spans(line)
  local out = {}
  local pos = 1
  local len = #line
  while pos <= len do
    local s, e = line:find("\\verb%*?", pos)
    if not s then
      table.insert(out, line:sub(pos))
      break
    end
    local prev_bs = 0
    local j = s - 1
    while j >= 1 and line:byte(j) == 92 do
      prev_bs = prev_bs + 1
      j = j - 1
    end
    local delim_idx = e + 1
    local delim = delim_idx <= len and line:sub(delim_idx, delim_idx) or ""
    if prev_bs % 2 == 0 and delim ~= "" and not delim:match("[%a%s]") then
      local close_idx = line:find(delim, delim_idx + 1, true)
      if close_idx then
        if s > pos then
          table.insert(out, line:sub(pos, s - 1))
        end
        table.insert(out, " ")
        pos = close_idx + 1
      else
        table.insert(out, line:sub(pos, e))
        pos = e + 1
      end
    else
      table.insert(out, line:sub(pos, e))
      pos = e + 1
    end
  end
  return table.concat(out)
end

---Extract lowercase file extension (without leading dot), or nil.
---@param path string
---@return string | nil
local function get_ext(path)
  local ext = path:match("%.([%a%d]+)$")
  return ext and ext:lower() or nil
end

---Check whether a path resides in a standard system TeX distribution directory.
---@param path string
---@return boolean
local function is_system_tex_path(path)
  return vim.startswith(path, "/usr/share/texlive/")
    or vim.startswith(path, "/usr/local/texlive/")
    or vim.startswith(path, "/usr/share/texmf/")
    or vim.startswith(path, "/var/lib/texmf/")
    or vim.startswith(path, "/etc/texmf/")
end

---Check whether a token immediately following `(` in a TeX log looks like a file path.
---@param token string
---@return boolean
local function looks_like_log_filepath(token)
  if type(token) ~= "string" or token == "" then
    return false
  end
  if token:match("^%d+/%d+/%d+$") then
    return false
  end
  if vim.startswith(token, "/") or vim.startswith(token, "./") or vim.startswith(token, "../") then
    return #token > 1 and not token:match("^/[%s%)]*$")
  end
  local ext = get_ext(token)
  if ext and KNOWN_FILE_EXTS[ext] then
    return true
  end
  if token:find("/", 1, true) and token:match("^[%w%._%-%+/~]+$") and not token:match("^%d+/%d+$") then
    return true
  end
  return false
end

---Check whether a raw path before `:line:` looks like a `-file-line-error` source path.
---@param raw_path string
---@return boolean
local function looks_like_error_path(raw_path)
  if type(raw_path) ~= "string" or raw_path == "" then
    return false
  end
  local trimmed = vim.trim(raw_path)
  if trimmed == "" then
    return false
  end
  if trimmed:match("^LaTeX") or trimmed:match("^Package%s") or trimmed:match("^Class%s") then
    return false
  end
  if trimmed:match("^Overfull%s") or trimmed:match("^Underfull%s") then
    return false
  end
  if trimmed:match("^INFO%s%-") or trimmed:match("^WARN%s%-") or trimmed:match("^ERROR%s%-") or trimmed:match("^FATAL%s%-") then
    return false
  end
  if trimmed:match("^%d+$") or trimmed:match("^%d+:%d+$") then
    return false
  end
  if vim.startswith(trimmed, '"') and trimmed:sub(-1) == '"' and #trimmed >= 2 then
    trimmed = trimmed:sub(2, -2)
  end
  if vim.startswith(trimmed, "/") or vim.startswith(trimmed, "./") or vim.startswith(trimmed, "../") then
    return true
  end
  local ext = get_ext(trimmed)
  if ext and KNOWN_FILE_EXTS[ext] then
    return true
  end
  if trimmed:find("/", 1, true) then
    return true
  end
  return false
end

---Check whether a raw line starts a standalone log entry that must not be glued onto a 79-col line.
---@param line string
---@return boolean
local function is_standalone_log_start(line)
  if line == "" then
    return true
  end
  if line:match("^LaTeX Warning:") or line:match("^LaTeX Font Warning:") then
    return true
  end
  if line:match("^Package%s+[%w%-%._]+%s+Warning:") or line:match("^Class%s+[%w%-%._]+%s+Warning:") then
    return true
  end
  if line:match("^Overfull%s+\\[hv]box%s") or line:match("^Underfull%s+\\[hv]box%s") then
    return true
  end
  if line:match("^!%s") or line:match("^l%.%d+%s") then
    return true
  end
  if line:match("^%[%]\\") or line:match("^%(see the transcript") then
    return true
  end
  if line:match("^%[%d+%]") or line:match("^%[%d+{") then
    return true
  end
  if line:match("^INFO%s+%-%s+") or line:match("^WARN%s+%-%s+") or line:match("^ERROR%s+%-%s+") or line:match("^FATAL%s+%-%s+") then
    return true
  end
  if line:match("^Warning%-%-") then
    return true
  end
  return false
end

---Unwrap pdfTeX 79-column wrapped log lines back into logical lines.
---@param log_text string
---@return string[]
local function unwrap_tex_lines(log_text)
  local normalized = log_text:gsub("\r\n", "\n"):gsub("\r", "\n")
  local raw = vim.split(normalized, "\n", { plain = true })
  local logical = {}
  local i = 1
  local n = #raw

  while i <= n do
    local buf = raw[i]
    local last_len = #buf
    while last_len == TEX_WRAP_COL and i < n do
      local next_line = raw[i + 1]
      if is_standalone_log_start(next_line) then
        break
      end
      local tail_ch = buf:sub(-1)
      if
        (tail_ch == ")" or tail_ch == "]")
        and (next_line:match("^/[^:]+:%d+:%s+") or next_line:match("^%./[^:]+:%d+:%s+"))
      then
        break
      end
      buf = buf .. next_line
      last_len = #next_line
      i = i + 1
    end
    table.insert(logical, buf)
    i = i + 1
  end

  return logical
end

---Build a reverse lookup map from normalized shadow path -> normalized real path.
---@param ws NuxifierWorkspace | nil
---@return table<string, string>
local function build_shadow_reverse_map(ws)
  local rev = {}
  if ws and type(ws.shadowed_files) == "table" then
    for real_p, shadow_p in pairs(ws.shadowed_files) do
      if type(real_p) == "string" and type(shadow_p) == "string" and real_p ~= "" and shadow_p ~= "" then
        rev[normalize_abs(shadow_p)] = normalize_abs(real_p)
      end
    end
  end
  return rev
end

---Translate a reported TeX/Biber file path and 1-indexed line number to real project coordinates.
---@param raw_file string | nil
---@param line_1idx integer | nil
---@param ws NuxifierWorkspace | nil
---@param build_meta NuxifierSyncMeta | nil
---@param primary_file string | nil
---@param shadow_rev table<string, string> | nil
---@return string real_file
---@return integer real_line_1idx
local function translate_location(raw_file, line_1idx, ws, build_meta, primary_file, shadow_rev)
  local rev = shadow_rev or build_shadow_reverse_map(ws)
  local line = math.max(1, tonumber(line_1idx) or 1)
  local has_explicit_line = line_1idx ~= nil

  local norm_synth = (build_meta and type(build_meta.synthetic_file) == "string" and build_meta.synthetic_file ~= "")
      and normalize_abs(build_meta.synthetic_file)
    or nil
  local norm_override = (build_meta and type(build_meta.source_override) == "string" and build_meta.source_override ~= "")
      and normalize_abs(build_meta.source_override)
    or nil
  local offset = (build_meta and type(build_meta.line_offset) == "number") and build_meta.line_offset or 0

  local cleaned = type(raw_file) == "string" and vim.trim(raw_file) or ""
  if #cleaned >= 2 and cleaned:sub(1, 1) == '"' and cleaned:sub(-1) == '"' then
    cleaned = cleaned:sub(2, -2)
  end

  if cleaned == "" then
    local fallback = norm_override
      or primary_file
      or (ws and ws.root_dir and normalize_abs(vim.fs.joinpath(ws.root_dir, "main.tex")))
      or ""
    return fallback, line
  end

  local candidate = nil
  if vim.startswith(cleaned, "/") then
    candidate = normalize_abs(cleaned)
  else
    local rel = cleaned:gsub("^%./", "")
    if norm_synth then
      if ws and ws.src_dir and normalize_abs(vim.fs.joinpath(ws.src_dir, rel)) == norm_synth then
        candidate = norm_synth
      elseif vim.fs.basename(norm_synth) == rel then
        candidate = norm_synth
      end
    end

    if not candidate and ws and ws.src_dir then
      local in_src = normalize_abs(vim.fs.joinpath(ws.src_dir, rel))
      if rev[in_src] then
        candidate = in_src
      end
    end

    if not candidate and ws and ws.root_dir then
      candidate = normalize_abs(vim.fs.joinpath(ws.root_dir, rel))
    elseif not candidate then
      candidate = normalize_abs(rel)
    end
  end

  -- Partial build synthetic file -> real source_override + line_offset subtraction.
  if build_meta then
    if norm_synth and candidate == norm_synth then
      local target = norm_override or candidate
      if ws and ws.src_dir and ws.root_dir then
        local rel_src = relative_under(ws.src_dir, target)
        if rel_src then
          target = normalize_abs(vim.fs.joinpath(ws.root_dir, rel_src))
        end
      end
      local real_line = has_explicit_line and math.max(1, line - offset) or 1
      return target, real_line
    end
  end

  -- Shadow src_dir -> real root_dir translation.
  if rev[candidate] then
    candidate = rev[candidate]
  elseif ws and ws.src_dir and ws.root_dir then
    local rel_src = relative_under(ws.src_dir, candidate)
    if rel_src then
      candidate = normalize_abs(vim.fs.joinpath(ws.root_dir, rel_src))
    end
  end

  -- When partial mode is configured without a synthetic_file path, apply offset if targeting source_override.
  if build_meta and not norm_synth and build_meta.mode == "partial" and norm_override and candidate == norm_override then
    line = has_explicit_line and math.max(1, line - offset) or 1
  end

  -- Resolve missing `.tex` extension when TeX omits it on disk.
  if get_ext(candidate) == nil and not file_exists(candidate) and file_exists(candidate .. ".tex") then
    candidate = candidate .. ".tex"
  end

  return candidate, line
end

---Resolve a `.bib` reference from Biber/BibTeX output into a real project file path.
---@param raw_bib string | nil
---@param ws NuxifierWorkspace | nil
---@param last_bib_file string | nil
---@param shadow_rev table<string, string>
---@return string | nil
local function resolve_bib_path(raw_bib, ws, last_bib_file, shadow_rev)
  if type(raw_bib) ~= "string" or vim.trim(raw_bib) == "" then
    return nil
  end
  local cleaned = vim.trim(raw_bib)
  if #cleaned >= 2 and ((cleaned:sub(1, 1) == "'" and cleaned:sub(-1) == "'") or (cleaned:sub(1, 1) == '"' and cleaned:sub(-1) == '"')) then
    cleaned = cleaned:sub(2, -2)
  end

  -- Biber temp copy names look like `/tmp/biber_tmp_XXXX/refs.bib_12345.utf8`.
  local stripped_tmp = cleaned:match("([^/]+%.bib)_%d+%.utf8$")
  if stripped_tmp then
    if last_bib_file and vim.fs.basename(last_bib_file) == stripped_tmp then
      local real_bib = translate_location(last_bib_file, 1, ws, nil, nil, shadow_rev)
      return real_bib
    end
    cleaned = stripped_tmp
  end

  local real_path = translate_location(cleaned, 1, ws, nil, nil, shadow_rev)
  if not file_exists(real_path) and not real_path:lower():match("%.bib$") and file_exists(real_path .. ".bib") then
    real_path = real_path .. ".bib"
  end
  return real_path
end

---Extract an unquoted file path containing spaces after `(` when terminated by a known TeX extension.
---@param line string
---@param start_idx integer 1-indexed byte immediately after `(`
---@return string | nil path
---@return integer next_idx
local function match_spaced_log_filepath(line, start_idx)
  local segment = line:match("^([^%(%)%[%]%{%}]+)", start_idx)
  if not segment or not segment:find("%s") then
    return nil, start_idx
  end
  if
    not (
      vim.startswith(segment, "/")
      or vim.startswith(segment, "./")
      or vim.startswith(segment, "../")
      or segment:find("/", 1, true)
    )
  then
    return nil, start_idx
  end

  local best_end = nil
  local search_pos = 1
  local seg_len = #segment
  while search_pos <= seg_len do
    local dot_s, dot_e, ext = segment:find("%.([%a%d]+)", search_pos)
    if not dot_s then
      break
    end
    local after_ch = (dot_e < seg_len) and segment:sub(dot_e + 1, dot_e + 1) or ""
    if (after_ch == "" or after_ch:match("%s")) and KNOWN_FILE_EXTS[ext:lower()] then
      best_end = dot_e
    end
    search_pos = dot_s + 1
  end

  if best_end then
    local candidate = segment:sub(1, best_end)
    if looks_like_log_filepath(candidate) then
      return candidate, start_idx + best_end
    end
  end

  return nil, start_idx
end

---Update the TeX `( ... )` file stack for a non-diagnostic log line.
---@param line string
---@param stack { is_file: boolean, path: string | nil }[]
---@param state { primary_file: string | nil }
---@param ws NuxifierWorkspace | nil
---@param build_meta NuxifierSyncMeta | nil
---@param shadow_rev table<string, string>
local function update_file_stack(line, stack, state, ws, build_meta, shadow_rev)
  if line == "" then
    return
  end
  if line:match("^This is pdfTeX") or line:match("^This is LuaHBTeX") or line:match("^This is LuaTeX") or line:match("^This is XeTeX") then
    return
  end
  if line:match("^%[%]%s*\\") or line:match("^Transcript written on ") then
    return
  end
  if
    line:match("^l%.%d+%s")
    or line:match("^<argument>")
    or line:match("^<recently read>")
    or line:match("^<inserted text>")
    or line:match("^<to be read again>")
    or line:match("^<output>")
    or line:match("^<everypar>")
    or line:match("^<*>")
  then
    return
  end

  local i = 1
  local len = #line
  while i <= len do
    local ch = line:sub(i, i)
    if ch == "(" then
      local next_ch = (i < len) and line:sub(i + 1, i + 1) or ""
      local token = nil
      local advance = i + 1

      if next_ch == '"' then
        local close_q = line:find('"', i + 2, true)
        if close_q then
          local inner = line:sub(i + 2, close_q - 1)
          if looks_like_log_filepath(inner) then
            token = inner
            advance = close_q + 1
          end
        end
      else
        local spaced_tok, spaced_next = match_spaced_log_filepath(line, i + 1)
        if spaced_tok then
          token = spaced_tok
          advance = spaced_next
        else
          local s_tok, e_tok = line:find("[^%s%(%)%[%]%{%}]+", i + 1)
          if s_tok == i + 1 then
            local cand = line:sub(s_tok, e_tok)
            if looks_like_log_filepath(cand) then
              token = cand
              advance = e_tok + 1
            end
          end
        end
      end

      if token then
        table.insert(stack, { is_file = true, path = token })
        if not state.primary_file then
          local ext = get_ext(token)
          if not is_system_tex_path(token) and (ext == nil or not AUX_FILE_EXTS[ext]) then
            local real_p = translate_location(token, 1, ws, build_meta, nil, shadow_rev)
            state.primary_file = real_p
          end
        end
        i = advance
      else
        table.insert(stack, { is_file = false, path = nil })
        i = i + 1
      end
    elseif ch == ")" then
      if #stack > 0 then
        table.remove(stack)
      end
      i = i + 1
    else
      i = i + 1
    end
  end
end

---Resolve the current active source file from the TeX file stack.
---@param stack { is_file: boolean, path: string | nil }[]
---@param primary_file string | nil
---@return string | nil
local function current_stack_file(stack, primary_file)
  -- Prefer topmost non-system, non-auxiliary source file on the stack.
  for idx = #stack, 1, -1 do
    local entry = stack[idx]
    if entry.is_file and entry.path then
      local ext = get_ext(entry.path)
      if not is_system_tex_path(entry.path) and (ext == nil or not AUX_FILE_EXTS[ext]) then
        return entry.path
      end
    end
  end

  -- Fallback: topmost non-auxiliary file.
  for idx = #stack, 1, -1 do
    local entry = stack[idx]
    if entry.is_file and entry.path then
      local ext = get_ext(entry.path)
      if ext == nil or not AUX_FILE_EXTS[ext] then
        return entry.path
      end
    end
  end

  return primary_file
end

---Extract an input line number from a LaTeX/package/class warning message.
---@param msg string
---@return integer | nil
local function extract_warning_line(msg)
  local l = msg:match("on input line%s+(%d+)")
    or msg:match("at lines%s+(%d+)%-%-%d+")
    or msg:match("at line%s+(%d+)")
    or msg:match("detected at line%s+(%d+)")
  return l and tonumber(l) or nil
end

---Return the dedicated vim.diagnostic namespace for nuxifier.nvim.
---@return integer
function M.namespace()
  if not diagnostic_ns then
    diagnostic_ns = vim.api.nvim_create_namespace("nuxifier_diagnostics")
  end
  return diagnostic_ns
end

---Parse raw TeX/Biber log text into diagnostics mapped back to real project file paths.
---@param log_text string
---@param ws NuxifierWorkspace
---@param build_meta NuxifierSyncMeta | nil
---@param cfg NuxifierConfig | nil
---@return NuxifierDiagnosticItem[]
function M.parse_log_text(log_text, ws, build_meta, cfg)
  if type(log_text) ~= "string" or log_text == "" then
    return {}
  end

  local resolved_cfg = cfg or config.get()
  local diag_cfg = resolved_cfg.diagnostics or {}
  local show_warnings = diag_cfg.show_warnings ~= false
  local show_hbox = diag_cfg.show_hbox_warnings == true

  local shadow_rev = build_shadow_reverse_map(ws)
  local lines = unwrap_tex_lines(log_text)
  local stack = {}
  local state = { primary_file = nil }
  local last_bib_file = nil

  ---@type NuxifierDiagnosticItem[]
  local items = {}
  local seen = {}
  local tex_error_count = 0
  local last_error_key = nil
  local pending_fatal = nil

  ---@param file string
  ---@param line_1idx integer
  ---@param severity integer
  ---@param message string
  ---@param source string
  local function add_item(file, line_1idx, severity, message, source)
    local clean_msg = vim.trim((message or ""):gsub("%s+", " "))
    if clean_msg == "" then
      return
    end
    local lnum = math.max(0, (tonumber(line_1idx) or 1) - 1)
    local key = string.format("%s|%d|%d|%s|%s", file, lnum, severity, source, clean_msg)
    if seen[key] then
      return
    end
    seen[key] = true
    table.insert(items, {
      file = file,
      lnum = lnum,
      col = 0,
      severity = severity,
      message = clean_msg,
      source = source,
    })
    if severity == vim.diagnostic.severity.ERROR and source == "nuxifier" then
      tex_error_count = tex_error_count + 1
      last_error_key = string.format("%s|%d", file, lnum)
    end
  end

  local i = 1
  local n = #lines
  while i <= n do
    local line = lines[i]
    local handled = false

    -- 1. Biber informational datasource tracking and WARN/ERROR/FATAL lines.
    local biber_level, biber_body = line:match("^([A-Z]+)%s+%-%s+(.+)$")
    if biber_level == "INFO" or biber_level == "WARN" or biber_level == "ERROR" or biber_level == "FATAL" then
      handled = true
      if biber_level == "INFO" then
        local ds = biber_body:match("Found BibTeX data source '([^']+)'")
          or biber_body:match("Looking for bibtex file '([^']+)'")
        if ds then
          last_bib_file = resolve_bib_path(ds, ws, last_bib_file, shadow_rev) or last_bib_file
        end
      elseif biber_level == "WARN" then
        if show_warnings then
          local raw_f = biber_body:match("in file '([^']+)'") or biber_body:match("file '([^']+)'")
          local lnum_str = biber_body:match("line%s+(%d+)")
          local target_file
          local real_line
          if raw_f then
            target_file = resolve_bib_path(raw_f, ws, last_bib_file, shadow_rev)
            real_line = tonumber(lnum_str) or 1
          else
            target_file, real_line = translate_location(
              state.primary_file or last_bib_file,
              lnum_str and tonumber(lnum_str) or nil,
              ws,
              build_meta,
              state.primary_file,
              shadow_rev
            )
          end
          add_item(target_file or "", real_line, vim.diagnostic.severity.WARN, biber_body, "biber")
        end
      else
        local sub_file, sub_line = biber_body:match("BibTeX subsystem:%s*([^,]+),%s*line%s+(%d+)")
        local raw_f = sub_file
          or biber_body:match("in file '([^']+)'")
          or biber_body:match("file '([^']+)'")
          or biber_body:match("Cannot find '([^']+)'")
        local lnum_str = sub_line or biber_body:match("line%s+(%d+)")
        local target_file
        local real_line
        if raw_f then
          target_file = resolve_bib_path(raw_f, ws, last_bib_file, shadow_rev)
          real_line = tonumber(lnum_str) or 1
        else
          target_file, real_line = translate_location(
            state.primary_file or last_bib_file,
            lnum_str and tonumber(lnum_str) or nil,
            ws,
            build_meta,
            state.primary_file,
            shadow_rev
          )
        end
        add_item(target_file or "", real_line, vim.diagnostic.severity.ERROR, biber_body, "biber")
      end
    end

    -- 2. BibTeX diagnostics.
    if not handled then
      local bt_db = line:match("^Database file #%d+:%s*(.+)$")
      if bt_db then
        handled = true
        last_bib_file = resolve_bib_path(bt_db, ws, last_bib_file, shadow_rev) or last_bib_file
      end
    end

    if not handled then
      local bt_warn = line:match("^Warning%-%-(.+)$")
      if bt_warn then
        handled = true
        if show_warnings then
          local target_file, real_line = translate_location(
            state.primary_file or last_bib_file,
            nil,
            ws,
            build_meta,
            state.primary_file,
            shadow_rev
          )
          add_item(target_file, real_line, vim.diagnostic.severity.WARN, bt_warn, "bibtex")
        end
      end
    end

    if not handled then
      local bt_msg, bt_line, bt_file = line:match("^(.+)%-%-%-line%s+(%d+)%s+of%s+file%s+(.+)$")
      if bt_msg and bt_line and bt_file then
        handled = true
        local target_file = resolve_bib_path(bt_file, ws, last_bib_file, shadow_rev)
          or translate_location(bt_file, tonumber(bt_line), ws, build_meta, state.primary_file, shadow_rev)
        add_item(target_file, tonumber(bt_line) or 1, vim.diagnostic.severity.ERROR, bt_msg, "bibtex")
      elseif i < n then
        local next_bt_line, next_bt_file = lines[i + 1]:match("^%-%-%-line%s+(%d+)%s+of%s+file%s+(.+)$")
        if next_bt_line and next_bt_file and vim.trim(line) ~= "" then
          handled = true
          local target_file = resolve_bib_path(next_bt_file, ws, last_bib_file, shadow_rev)
            or translate_location(next_bt_file, tonumber(next_bt_line), ws, build_meta, state.primary_file, shadow_rev)
          add_item(target_file, tonumber(next_bt_line) or 1, vim.diagnostic.severity.ERROR, line, "bibtex")
          i = i + 1
        end
      end
    end

    if not handled then
      local bt_read_msg = line:match("^(.+%-%-%-while reading file%s+.+)$")
      if bt_read_msg then
        handled = true
        local target_file, real_line = translate_location(
          state.primary_file or last_bib_file,
          nil,
          ws,
          build_meta,
          state.primary_file,
          shadow_rev
        )
        add_item(target_file, real_line, vim.diagnostic.severity.ERROR, bt_read_msg, "bibtex")
      end
    end

    -- 3. TeX `-file-line-error` entries: `<file>:<line>: <message>`.
    if not handled then
      local raw_path, line_str, err_msg = line:match("^(.-):(%d+):%s*(.+)$")
      if raw_path and line_str and err_msg and looks_like_error_path(raw_path) then
        handled = true
        local trimmed_msg = vim.trim(err_msg)
        local real_file, real_line =
          translate_location(raw_path, tonumber(line_str), ws, build_meta, state.primary_file, shadow_rev)
        if trimmed_msg:find("==> Fatal error occurred", 1, true) then
          pending_fatal = { file = real_file, line = real_line, msg = trimmed_msg }
        elseif trimmed_msg == "Emergency stop." and tex_error_count > 0 then
          -- Suppress redundant Emergency stop after an explicit error.
          local _ = last_error_key
        else
          add_item(real_file, real_line, vim.diagnostic.severity.ERROR, trimmed_msg, "nuxifier")
        end
      end
    end

    -- 4. Classic TeX `! <error>` fallback (e.g. without -file-line-error).
    if not handled then
      local bang_msg = line:match("^!%s+(.+)$")
      if bang_msg then
        handled = true
        local trimmed_msg = vim.trim(bang_msg)
        local active = current_stack_file(stack, state.primary_file)
        if trimmed_msg:find("==> Fatal error occurred", 1, true) then
          local real_file, real_line = translate_location(active, nil, ws, build_meta, state.primary_file, shadow_rev)
          pending_fatal = { file = real_file, line = real_line, msg = trimmed_msg }
        elseif trimmed_msg == "Emergency stop." and tex_error_count > 0 then
          -- Skip redundant Emergency stop.
          local _ = active
        else
          local found_line = nil
          local look_limit = math.min(n, i + 10)
          for j = i + 1, look_limit do
            local candidate_line = lines[j]
            if candidate_line == "" or candidate_line:match("^!%s") then
              break
            end
            local l_num = candidate_line:match("^l%.(%d+)%s*")
            if l_num then
              found_line = tonumber(l_num)
              break
            end
          end
          local real_file, real_line =
            translate_location(active, found_line, ws, build_meta, state.primary_file, shadow_rev)
          local key = string.format("%s|%d", real_file, math.max(0, real_line - 1))
          if key ~= last_error_key then
            add_item(real_file, real_line, vim.diagnostic.severity.ERROR, trimmed_msg, "nuxifier")
          end
        end
      end
    end

    -- 5. LaTeX / Font / Package / Class warnings (with multi-line continuation merging).
    if not handled then
      local warn_prefix = nil
      local cont_pattern = nil

      local pkg_name = line:match("^Package%s+([%w%-%._]+)%s+Warning:%s*")
      local cls_name = line:match("^Class%s+([%w%-%._]+)%s+Warning:%s*")
      if pkg_name then
        warn_prefix = "package"
        cont_pattern = "^%(" .. escape_lua_pattern(pkg_name) .. "%)%s*(.*)$"
      elseif cls_name then
        warn_prefix = "class"
        cont_pattern = "^%(" .. escape_lua_pattern(cls_name) .. "%)%s*(.*)$"
      elseif line:match("^LaTeX Font Warning:%s*") then
        warn_prefix = "font"
        cont_pattern = "^%(Font%)%s*(.*)$"
      elseif line:match("^LaTeX Warning:%s*") then
        warn_prefix = "latex"
        cont_pattern = "^%s%s+(.+)$"
      end

      if warn_prefix then
        handled = true
        local parts = { vim.trim(line) }
        while i < n do
          local nxt = lines[i + 1]
          if nxt == "" or is_standalone_log_start(nxt) then
            break
          end
          local cont_text = cont_pattern and nxt:match(cont_pattern) or nil
          if cont_text then
            local trimmed_cont = vim.trim(cont_text)
            if trimmed_cont ~= "" then
              table.insert(parts, trimmed_cont)
            end
            i = i + 1
          else
            break
          end
        end

        if show_warnings then
          local full_msg = table.concat(parts, " ")
          local warn_line = extract_warning_line(full_msg)
          local active = current_stack_file(stack, state.primary_file)
          local real_file, real_line =
            translate_location(active, warn_line, ws, build_meta, state.primary_file, shadow_rev)
          add_item(real_file, real_line, vim.diagnostic.severity.WARN, full_msg, "nuxifier")
        end
      end
    end

    -- 6. Overfull / Underfull hbox and vbox warnings.
    if not handled then
      local box_msg = line:match("^(Overfull%s+\\[hv]box%s+.+)$") or line:match("^(Underfull%s+\\[hv]box%s+.+)$")
      if box_msg then
        handled = true
        if show_hbox then
          local box_line = extract_warning_line(box_msg)
          local active = current_stack_file(stack, state.primary_file)
          local real_file, real_line =
            translate_location(active, box_line, ws, build_meta, state.primary_file, shadow_rev)
          add_item(real_file, real_line, vim.diagnostic.severity.WARN, box_msg, "nuxifier")
        end
      end
    end

    -- 7. Update TeX `( ... )` file stack for normal stream lines.
    if not handled then
      update_file_stack(line, stack, state, ws, build_meta, shadow_rev)
    end

    i = i + 1
  end

  if pending_fatal and tex_error_count == 0 then
    add_item(pending_fatal.file, pending_fatal.line, vim.diagnostic.severity.ERROR, pending_fatal.msg, "nuxifier")
  end

  return items
end

---Read and parse a TeX .log file asynchronously without blocking the Neovim UI thread.
---@param log_path string
---@param ws NuxifierWorkspace
---@param build_meta NuxifierSyncMeta | nil
---@param cfg NuxifierConfig | nil
---@param on_done fun(items: NuxifierDiagnosticItem[], err: string | nil)
function M.parse_log_async(log_path, ws, build_meta, cfg, on_done)
  if type(on_done) ~= "function" then
    error("nuxifier.parser.parse_log_async: on_done callback is required", 2)
  end
  if type(log_path) ~= "string" or log_path == "" then
    vim.schedule(function()
      on_done({}, "nuxifier.parser.parse_log_async: log_path must be a non-empty string")
    end)
    return
  end

  vim.uv.fs_open(log_path, "r", FILE_MODE, function(open_err, fd)
    if open_err or not fd then
      vim.schedule(function()
        on_done({}, tostring(open_err or "failed to open log file"))
      end)
      return
    end

    vim.uv.fs_fstat(fd, function(stat_err, stat)
      if stat_err or not stat or stat.type ~= "file" then
        vim.uv.fs_close(fd, function()
          vim.schedule(function()
            on_done({}, tostring(stat_err or "log path is not a regular file"))
          end)
        end)
        return
      end

      if stat.size == 0 then
        vim.uv.fs_close(fd, function()
          vim.schedule(function()
            on_done({}, nil)
          end)
        end)
        return
      end

      local chunks = {}
      local offset = 0
      local total = stat.size

      local function read_next()
        local to_read = math.min(READ_CHUNK_SIZE, total - offset)
        if to_read <= 0 then
          vim.uv.fs_close(fd, function()
            local content = table.concat(chunks)
            vim.schedule(function()
              local items = M.parse_log_text(content, ws, build_meta, cfg)
              on_done(items, nil)
            end)
          end)
          return
        end

        vim.uv.fs_read(fd, to_read, offset, function(read_err, chunk)
          if read_err then
            vim.uv.fs_close(fd, function()
              vim.schedule(function()
                on_done({}, tostring(read_err))
              end)
            end)
            return
          end
          if not chunk or #chunk == 0 then
            vim.uv.fs_close(fd, function()
              local content = table.concat(chunks)
              vim.schedule(function()
                local items = M.parse_log_text(content, ws, build_meta, cfg)
                on_done(items, nil)
              end)
            end)
            return
          end
          table.insert(chunks, chunk)
          offset = offset + #chunk
          read_next()
        end)
      end

      read_next()
    end)
  end)
end

---Publish parsed diagnostics to loaded buffers belonging to root_dir.
---@param items NuxifierDiagnosticItem[]
---@param root_dir string
---@return NuxifierDiagnosticCounts
function M.publish_diagnostics(items, root_dir)
  local list = type(items) == "table" and items or {}
  local cfg = config.get()
  local diag_enabled = not (cfg.diagnostics and cfg.diagnostics.enabled == false)

  ---@type NuxifierDiagnosticCounts
  local counts = {
    errors = 0,
    warnings = 0,
  }

  ---@type table<string, vim.Diagnostic[]>
  local by_file = {}
  for _, item in ipairs(list) do
    if type(item) == "table" and type(item.file) == "string" and item.file ~= "" then
      local sev = item.severity or vim.diagnostic.severity.ERROR
      if sev == vim.diagnostic.severity.ERROR then
        counts.errors = counts.errors + 1
      elseif sev == vim.diagnostic.severity.WARN then
        counts.warnings = counts.warnings + 1
      end

      local norm_file = normalize_abs(item.file)
      by_file[norm_file] = by_file[norm_file] or {}
      table.insert(by_file[norm_file], {
        lnum = math.max(0, tonumber(item.lnum) or 0),
        col = math.max(0, tonumber(item.col) or 0),
        severity = sev,
        message = tostring(item.message or ""),
        source = tostring(item.source or "nuxifier"),
      })
    end
  end

  local ns = M.namespace()
  if cfg.diagnostics then
    pcall(vim.diagnostic.config, { update_in_insert = cfg.diagnostics.update_in_insert == true }, ns)
  end

  local norm_root = (type(root_dir) == "string" and root_dir ~= "") and normalize_abs(root_dir) or nil
  local track_key = norm_root or "__all__"
  local prev_published = published_bufs_by_key[track_key] or {}
  local next_published = {}

  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) then
      local raw_name = vim.api.nvim_buf_get_name(bufnr)
      local buf_path = raw_name ~= "" and normalize_abs(raw_name) or nil
      local in_project = prev_published[bufnr] == true
        or (buf_path ~= nil and ((norm_root ~= nil and is_path_under(norm_root, buf_path)) or (by_file[buf_path] ~= nil)))
      if in_project then
        local buf_diags = (diag_enabled and buf_path ~= nil and vim.api.nvim_buf_is_loaded(bufnr))
            and by_file[buf_path]
          or nil
        if buf_diags and #buf_diags > 0 then
          local line_count = math.max(1, vim.api.nvim_buf_line_count(bufnr))
          local clamped = {}
          for _, d in ipairs(buf_diags) do
            table.insert(clamped, {
              lnum = math.min(d.lnum, line_count - 1),
              col = d.col,
              severity = d.severity,
              message = d.message,
              source = d.source,
            })
          end
          vim.diagnostic.set(ns, bufnr, clamped)
          next_published[bufnr] = true
        else
          vim.diagnostic.reset(ns, bufnr)
        end
      end
    end
  end

  published_bufs_by_key[track_key] = next_published
  return counts
end

---Publish cached diagnostics for a single newly opened project buffer.
---@param bufnr integer
---@param items NuxifierDiagnosticItem[] | nil
---@param root_dir string | nil
function M.refresh_buffer_diagnostics(bufnr, items, root_dir)
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return
  end
  local raw_name = vim.api.nvim_buf_get_name(bufnr)
  if raw_name == "" then
    return
  end

  local cfg = config.get()
  local ns = M.namespace()
  if cfg.diagnostics then
    pcall(vim.diagnostic.config, { update_in_insert = cfg.diagnostics.update_in_insert == true }, ns)
  end
  if cfg.diagnostics and cfg.diagnostics.enabled == false then
    vim.diagnostic.reset(ns, bufnr)
    return
  end

  local target_path = normalize_abs(raw_name)
  local matched = {}
  for _, item in ipairs(items or {}) do
    if type(item) == "table" and type(item.file) == "string" and item.file ~= "" then
      if normalize_abs(item.file) == target_path then
        table.insert(matched, item)
      end
    end
  end

  if #matched == 0 then
    return
  end

  local line_count = math.max(1, vim.api.nvim_buf_line_count(bufnr))
  local clamped = {}
  for _, d in ipairs(matched) do
    table.insert(clamped, {
      lnum = math.min(math.max(0, tonumber(d.lnum) or 0), line_count - 1),
      col = math.max(0, tonumber(d.col) or 0),
      severity = d.severity or vim.diagnostic.severity.ERROR,
      message = tostring(d.message or ""),
      source = tostring(d.source or "nuxifier"),
    })
  end

  vim.diagnostic.set(ns, bufnr, clamped)
  local norm_root = (type(root_dir) == "string" and root_dir ~= "") and normalize_abs(root_dir) or "__all__"
  published_bufs_by_key[norm_root] = published_bufs_by_key[norm_root] or {}
  published_bufs_by_key[norm_root][bufnr] = true
end

---Clear nuxifier diagnostics for one buffer or all buffers.
---@param bufnr integer | nil
function M.clear_diagnostics(bufnr)
  local ns = M.namespace()
  if bufnr ~= nil then
    for _, set in pairs(published_bufs_by_key) do
      set[bufnr] = nil
    end
    if vim.api.nvim_buf_is_valid(bufnr) then
      vim.diagnostic.reset(ns, bufnr)
    end
    return
  end
  published_bufs_by_key = {}
  vim.diagnostic.reset(ns)
end

---Skip whitespace starting at `pos` in `text`.
---@param text string
---@param pos integer
---@return integer
local function skip_ws(text, pos)
  local len = #text
  while pos <= len and text:sub(pos, pos):match("%s") do
    pos = pos + 1
  end
  return pos
end

---Parse a balanced `{...}` group starting at `pos` (after skipping whitespace).
---@param text string
---@param pos integer
---@return string | nil inner
---@return integer next_pos
local function parse_braced_arg(text, pos)
  local p = skip_ws(text, pos)
  if p > #text or text:sub(p, p) ~= "{" then
    return nil, pos
  end
  local _, close_idx = text:find("%b{}", p)
  if not close_idx then
    return nil, pos
  end
  return text:sub(p + 1, close_idx - 1), close_idx + 1
end

---Skip an optional balanced `[...]` or `<...>` argument starting at `pos`.
---@param text string
---@param pos integer
---@param open_ch string
---@param close_ch string
---@return integer
local function skip_optional_group(text, pos, open_ch, close_ch)
  local p = skip_ws(text, pos)
  if p <= #text and text:sub(p, p) == open_ch then
    local _, close_idx = text:find("%b" .. open_ch .. close_ch, p)
    if close_idx then
      return close_idx + 1
    end
  end
  return pos
end

---Resolve a local `\input` / `\include` target path.
---@param target string
---@param root_dir string
---@param current_file string
---@return string | nil
local function resolve_outline_include(target, root_dir, current_file)
  local trimmed = vim.trim(target)
  if trimmed == "" then
    return nil
  end
  if #trimmed >= 2 and trimmed:sub(1, 1) == '"' and trimmed:sub(-1) == '"' then
    trimmed = trimmed:sub(2, -2)
  end

  local candidates = {}
  if vim.startswith(trimmed, "/") then
    table.insert(candidates, normalize_abs(trimmed))
    if not trimmed:lower():match("%.tex$") then
      table.insert(candidates, normalize_abs(trimmed .. ".tex"))
    end
  else
    local base_dirs = { root_dir }
    local cur_dir = vim.fs.dirname(current_file)
    if cur_dir and cur_dir ~= root_dir then
      table.insert(base_dirs, cur_dir)
    end
    for _, dir in ipairs(base_dirs) do
      local joined = normalize_abs(vim.fs.joinpath(dir, trimmed))
      table.insert(candidates, joined)
      if not trimmed:lower():match("%.tex$") then
        table.insert(candidates, joined .. ".tex")
      end
    end
  end

  for _, cand in ipairs(candidates) do
    if file_exists(cand) then
      return cand
    end
  end
  return nil
end

---Extract structural outline entries (sections, frames, labels) across the project.
---@param project NuxifierProject
---@param lines string[] | nil
---@return NuxifierOutlineItem[]
function M.extract_outline(project, lines)
  if type(project) ~= "table" or type(project.main_tex) ~= "string" or project.main_tex == "" then
    return {}
  end

  local root_dir = normalize_abs(project.root_dir or vim.fs.dirname(project.main_tex))
  local main_tex = normalize_abs(project.main_tex)

  ---@type NuxifierOutlineItem[]
  local items = {}
  local visiting = {}
  local files_walked = 0

  ---@param file_path string
  ---@param override_lines string[] | nil
  local function walk(file_path, override_lines)
    local norm_file = normalize_abs(file_path)
    if visiting[norm_file] or files_walked >= MAX_OUTLINE_FILES then
      return
    end

    local src_lines = override_lines or read_lines(norm_file)
    if not src_lines then
      return
    end

    visiting[norm_file] = true
    files_walked = files_walked + 1

    local in_verbatim = nil
    ---@type NuxifierOutlineItem | nil
    local pending_frame = nil

    for lnum, raw_line in ipairs(src_lines) do
      local line = type(raw_line) == "string" and raw_line or ""

      if in_verbatim then
        if line:find("\\end%s*{%s*" .. escape_lua_pattern(in_verbatim) .. "%s*}") then
          in_verbatim = nil
        end
      else
        local code = strip_verb_spans(strip_tex_comment(line))
        local pos = 1
        local len = #code

        while pos <= len do
          local s, e = code:find("\\[%a]+", pos)
          if not s then
            break
          end
          local cmd = code:sub(s + 1, e)
          pos = e + 1

          if cmd == "begin" then
            local env_name, after_env = parse_braced_arg(code, pos)
            if env_name then
              pos = after_env
              local trimmed_env = vim.trim(env_name)
              if VERBATIM_ENVS[trimmed_env] then
                if not code:find("\\end%s*{%s*" .. escape_lua_pattern(trimmed_env) .. "%s*}", pos) then
                  in_verbatim = trimmed_env
                end
                break
              elseif trimmed_env == "frame" then
                local p = pos
                -- Skip optional Beamer overlay <...> and options [...] in either order.
                for _ = 1, 3 do
                  local p2 = skip_optional_group(code, p, "<", ">")
                  p2 = skip_optional_group(code, p2, "[", "]")
                  if p2 == p then
                    break
                  end
                  p = p2
                end
                local title, after_title = parse_braced_arg(code, p)
                if title then
                  pos = after_title
                  ---@type NuxifierOutlineItem
                  local frame_item = {
                    kind = "frame",
                    text = vim.trim(title),
                    file = norm_file,
                    lnum = lnum,
                  }
                  table.insert(items, frame_item)
                  pending_frame = nil
                else
                  ---@type NuxifierOutlineItem
                  local frame_item = {
                    kind = "frame",
                    text = "(untitled frame)",
                    file = norm_file,
                    lnum = lnum,
                  }
                  table.insert(items, frame_item)
                  pending_frame = frame_item
                end
              end
            end
          elseif cmd == "end" then
            local env_name, after_env = parse_braced_arg(code, pos)
            if env_name then
              pos = after_env
              if vim.trim(env_name) == "frame" then
                pending_frame = nil
              end
            end
          elseif cmd == "frametitle" then
            local p = skip_optional_group(code, pos, "<", ">")
            p = skip_optional_group(code, p, "[", "]")
            local title, after_title = parse_braced_arg(code, p)
            if title then
              pos = after_title
              local clean_title = vim.trim(title)
              if pending_frame then
                pending_frame.text = clean_title
                pending_frame = nil
              else
                table.insert(items, {
                  kind = "frame",
                  text = clean_title,
                  file = norm_file,
                  lnum = lnum,
                })
              end
            end
          elseif OUTLINE_SECTION_CMDS[cmd] then
            local p = pos
            if p <= len and code:sub(p, p) == "*" then
              p = p + 1
            end
            p = skip_optional_group(code, p, "[", "]")
            local title, after_title = parse_braced_arg(code, p)
            if title then
              pos = after_title
              table.insert(items, {
                kind = OUTLINE_SECTION_CMDS[cmd],
                text = vim.trim(title),
                file = norm_file,
                lnum = lnum,
              })
            end
          elseif cmd == "label" then
            local label_name, after_label = parse_braced_arg(code, pos)
            if label_name then
              pos = after_label
              local clean_label = vim.trim(label_name)
              if clean_label ~= "" then
                table.insert(items, {
                  kind = "label",
                  text = clean_label,
                  file = norm_file,
                  lnum = lnum,
                })
              end
            end
          elseif OUTLINE_INCLUDE_CMDS[cmd] then
            local target, after_target = parse_braced_arg(code, pos)
            if target then
              pos = after_target
              local resolved = resolve_outline_include(target, root_dir, norm_file)
              if resolved then
                walk(resolved, nil)
              end
            end
          end
        end
      end
    end

    visiting[norm_file] = nil
  end

  walk(main_tex, lines)
  return items
end

return M
