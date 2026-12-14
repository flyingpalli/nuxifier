---Partial-document fast path for enclosing sections, chapters, and Beamer frames.

---@alias NuxifierUnitKind "paragraph" | "viewport" | "frame" | "subsection" | "section" | "chapter"

---@class NuxifierPartialSlice
---@field kind NuxifierUnitKind
---@field title string | nil
---@field start_line integer 1-indexed start line in the real source file.
---@field end_line integer 1-indexed end line in the real source file.
---@field source_file string Absolute path to the real source file.
---@field lines string[] Extracted source lines for the unit.
---@field counter_setup_line string | nil Optional single-line TeX counter initializer emitted after \begin{document}.

---@class NuxifierFindUnitOpts
---@field bufnr integer | nil Optional buffer handle enabling changedtick structure caching.
---@field view_top integer | nil Optional 1-indexed top visible line for viewport granularity.
---@field view_bottom integer | nil Optional 1-indexed bottom visible line for viewport granularity.
---@field margin_lines integer | nil Extra lines above/below viewport (default 25).

---@class NuxifierPartialDocument
---@field slice NuxifierPartialSlice
---@field lines string[] Complete synthetic TeX source lines ready for shadow compilation.
---@field line_offset integer Signed offset satisfying real_line = partial_line - line_offset.

---@class NuxifierPartialBuildOpts
---@field main_aux_path string | nil Optional path to main.aux for read-only label/citation import.
---@field use_nofiles boolean | nil Default true so partial runs do not overwrite main .aux files.
---@field padded_preamble boolean | nil True when lines are compiled against a precompiled .fmt.
---@field use_endofdump boolean | nil True when compiling against a mylatexformat .fmt.
---@field uncompressed_pdf boolean | nil True to emit \pdfcompresslevel=0\pdfobjcompresslevel=0 before \begin{document}.

local M = {}

---@type table<integer, { tick: integer, line_count: integer, doc_start: integer | nil, doc_end: integer | nil, has_docclass: boolean, frames: table[], headers: table[], env_blocks: table[] }>
local structure_cache = {}

---Clear cached per-buffer structural scans.
function M.reset()
  structure_cache = {}
end

---@type table<string, boolean>
local VERBATIM_ENVS = {
  verbatim = true,
  ["verbatim*"] = true,
  lstlisting = true,
  minted = true,
  comment = true,
}

---@type table<string, integer>
local SECTION_RANKS = {
  chapter = 1,
  section = 2,
  subsection = 3,
}

---@type table<string, boolean>
local DEFINITION_CMDS = {
  newcommand = true,
  renewcommand = true,
  providecommand = true,
  DeclareRobustCommand = true,
  NewDocumentCommand = true,
  RenewDocumentCommand = true,
  ProvideDocumentCommand = true,
  titleformat = true,
  titlespacing = true,
  let = true,
  def = true,
  gdef = true,
  edef = true,
  xdef = true,
  csdef = true,
  show = true,
  meaning = true,
}

---@type NuxifierUnitKind[]
local AUTO_PRIORITY = { "frame", "subsection", "section", "chapter" }

---Normalize a path to a clean absolute path when non-empty.
---@param path string | nil
---@return string
local function normalize_abs(path)
  if type(path) ~= "string" or path == "" then
    return ""
  end
  local abs = path
  if not vim.startswith(abs, "/") then
    abs = vim.fn.fnamemodify(abs, ":p")
  end
  return vim.fs.normalize(abs)
end

---Escape a literal string for Lua pattern matching.
---@param str string
---@return string
local function escape_lua_pattern(str)
  return (str:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

---Check whether byte `idx` in `text` is preceded by an odd number of backslashes.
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

---Skip an optional balanced `[...]` or `<...>` group starting at `pos`.
---@param text string
---@param pos integer
---@param open_ch string
---@param close_ch string
---@return integer next_pos
---@return boolean unclosed
local function skip_optional_group(text, pos, open_ch, close_ch)
  local p = skip_ws(text, pos)
  if p <= #text and text:sub(p, p) == open_ch then
    local _, close_idx = text:find("%b" .. open_ch .. close_ch, p)
    if close_idx then
      return close_idx + 1, false
    end
    return #text + 1, true
  end
  return pos, false
end

---Parse a balanced `{...}` group starting at `pos` (after skipping whitespace).
---@param text string
---@param pos integer
---@return string | nil inner
---@return integer next_pos
---@return boolean unclosed
local function parse_braced_arg(text, pos)
  local p = skip_ws(text, pos)
  if p > #text or text:sub(p, p) ~= "{" then
    return nil, pos, false
  end
  local _, close_idx = text:find("%b{}", p)
  if not close_idx then
    return vim.trim(text:sub(p + 1)), #text + 1, true
  end
  return text:sub(p + 1, close_idx - 1), close_idx + 1, false
end

---Check whether `lines` contains an uncommented `\documentclass` outside verbatim blocks.
---@param lines string[]
---@return boolean
local function has_documentclass(lines)
  local in_verbatim = nil
  for _, raw in ipairs(lines) do
    local line = type(raw) == "string" and raw or ""
    if in_verbatim then
      if line:find("\\end", 1, true) and line:find("\\end%s*{%s*" .. escape_lua_pattern(in_verbatim) .. "%s*}") then
        in_verbatim = nil
      end
    elseif line:find("\\documentclass", 1, true) or line:find("\\begin", 1, true) then
      local clean = line:sub(-1) == "\r" and line:sub(1, -2) or line
      local code = strip_verb_spans(strip_tex_comment(clean))
      local env = code:match("\\begin%s*{%s*([^}%s]+)%s*}")
      if env and VERBATIM_ENVS[env] and not code:find("\\end%s*{%s*" .. escape_lua_pattern(env) .. "%s*}") then
        in_verbatim = env
      elseif code:find("\\documentclass%f[%A]") then
        return true
      end
    end
  end
  return false
end

---Scan lines for the 1-indexed line of the first uncommented `\begin{document}` and `\end{document}`.
---@param lines string[]
---@return integer | nil doc_start_line
---@return integer | nil doc_end_line
local function find_document_bounds(lines)
  local doc_start = nil
  local doc_end = nil
  local in_verbatim = nil

  for lnum, raw in ipairs(lines) do
    local line = type(raw) == "string" and raw or ""
    if in_verbatim then
      if line:find("\\end", 1, true) and line:find("\\end%s*{%s*" .. escape_lua_pattern(in_verbatim) .. "%s*}") then
        in_verbatim = nil
      end
    elseif line:find("\\begin", 1, true) or line:find("\\end", 1, true) then
      local clean = line:sub(-1) == "\r" and line:sub(1, -2) or line
      local code = strip_verb_spans(strip_tex_comment(clean))
      local pos = 1
      local len = #code
      while pos <= len do
        local s, e = code:find("\\[%a]+", pos)
        if not s then
          break
        end
        local cmd = code:sub(s + 1, e)
        pos = e + 1
        if not is_escaped_backslash(code, s) then
          if cmd == "begin" then
            local env_name, after_env = parse_braced_arg(code, pos)
            if env_name then
              pos = after_env
              local trimmed = vim.trim(env_name)
              if VERBATIM_ENVS[trimmed] then
                if not code:find("\\end%s*{%s*" .. escape_lua_pattern(trimmed) .. "%s*}", pos) then
                  in_verbatim = trimmed
                end
                break
              elseif trimmed == "document" and not doc_start then
                doc_start = lnum
              end
            end
          elseif cmd == "end" then
            local env_name, after_env = parse_braced_arg(code, pos)
            if env_name then
              pos = after_env
              if vim.trim(env_name) == "document" and not doc_end then
                if not doc_start or lnum >= doc_start then
                  doc_end = lnum
                  return doc_start, doc_end
                end
              end
            end
          end
        end
      end
    end
  end

  return doc_start, doc_end
end

---Check whether the next non-blank uncommented line begins with `{` or `[` (multi-line heading argument).
---@param lines string[]
---@param start_lnum integer
---@param limit_lnum integer
---@return boolean
local function next_code_starts_arg(lines, start_lnum, limit_lnum)
  for i = start_lnum, math.min(#lines, limit_lnum) do
    local code = vim.trim(strip_tex_comment((lines[i] or ""):gsub("\r$", "")))
    if code ~= "" then
      local first = code:sub(1, 1)
      return first == "{" or first == "["
    end
  end
  return false
end

---Extract a sectioning heading title (handling optional `*`, optional `[...]`, and `{...}` including multi-line).
---@param lines string[]
---@param lnum integer
---@param code string
---@param pos integer
---@param body_end integer
---@return boolean matched
---@return string | nil title
---@return integer next_pos
---@return boolean is_starred
local function parse_section_heading(lines, lnum, code, pos, body_end)
  local len = #code
  local p = skip_ws(code, pos)
  local has_star = false
  if p <= len and code:sub(p, p) == "*" then
    has_star = true
    p = skip_ws(code, p + 1)
  end

  local had_opt = false
  local opt_unclosed = false
  if p <= len and code:sub(p, p) == "[" then
    had_opt = true
    p, opt_unclosed = skip_optional_group(code, p, "[", "]")
    p = skip_ws(code, p)
  end

  if opt_unclosed then
    return true, nil, len + 1, has_star
  end

  if p <= len and code:sub(p, p) == "{" then
    local inner, after_brace, unclosed = parse_braced_arg(code, p)
    local clean = inner and vim.trim(inner) or nil
    if unclosed then
      -- Collect remaining lines until closing brace if multi-line title.
      local chunks = { clean or "" }
      local rest = code:sub(p + 1)
      local depth = 1
      for idx = 1, #rest do
        local ch = rest:sub(idx, idx)
        if ch == "{" and not is_escaped_backslash(rest, idx) then
          depth = depth + 1
        elseif ch == "}" and not is_escaped_backslash(rest, idx) then
          depth = depth - 1
        end
      end
      local cur = lnum + 1
      while cur <= body_end and depth > 0 do
        local next_code = strip_tex_comment((lines[cur] or ""):gsub("\r$", ""))
        local closed_at = nil
        for idx = 1, #next_code do
          local ch = next_code:sub(idx, idx)
          if ch == "{" and not is_escaped_backslash(next_code, idx) then
            depth = depth + 1
          elseif ch == "}" and not is_escaped_backslash(next_code, idx) then
            depth = depth - 1
            if depth == 0 then
              closed_at = idx
              break
            end
          end
        end
        if closed_at then
          table.insert(chunks, vim.trim(next_code:sub(1, closed_at - 1)))
        else
          table.insert(chunks, vim.trim(next_code))
        end
        cur = cur + 1
      end
      local joined = vim.trim(table.concat(chunks, " "):gsub("%s+", " "))
      return true, joined ~= "" and joined or nil, len + 1, has_star
    end
    return true, (clean and clean ~= "") and clean or nil, after_brace, has_star
  end

  -- Handle `\section\n{Title}` or `\section*\n{Title}` or `\section[Short]\n{Title}`.
  if p > len and (has_star or had_opt or next_code_starts_arg(lines, lnum + 1, body_end)) then
    return true, nil, len + 1, has_star
  end

  return false, nil, pos, false
end

---Extract clean preamble lines (lines strictly before `\begin{document}`) from main.tex lines.
---@param main_lines string[]
---@return string[] | nil preamble_lines
---@return integer | nil document_line
function M.extract_preamble(main_lines)
  if type(main_lines) ~= "table" or #main_lines == 0 then
    return nil, nil
  end
  local doc_start = find_document_bounds(main_lines)
  if not doc_start or doc_start <= 1 then
    return nil, doc_start
  end
  local out = {}
  for i = 1, doc_start - 1 do
    out[i] = (main_lines[i] or ""):gsub("\r$", "")
  end
  return out, doc_start
end

---Check whether a line is blank (whitespace-only).
---@param line string | nil
---@return boolean
local function is_blank_line(line)
  return type(line) ~= "string" or line:match("^%s*$") ~= nil
end

---Check whether a line contains any non-comment TeX content.
---@param line string | nil
---@return boolean
local function has_code_content(line)
  if type(line) ~= "string" or line == "" then
    return false
  end
  local clean = line:sub(-1) == "\r" and line:sub(1, -2) or line
  return strip_tex_comment(clean):match("%S") ~= nil
end

---Scan structural headers, Beamer frames, and environment/display-math blocks in a single fast pass.
---@param lines string[]
---@param opts NuxifierFindUnitOpts | nil
---@return { doc_start: integer | nil, doc_end: integer | nil, has_docclass: boolean, frames: table[], headers: table[], env_blocks: table[] }
local function scan_document_structure(lines, opts)
  local bufnr = opts and opts.bufnr
  local tick = nil
  if type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr) then
    tick = vim.api.nvim_buf_get_changedtick(bufnr)
    local cached = structure_cache[bufnr]
    if cached and cached.tick == tick and cached.line_count == #lines then
      return cached
    end
  end

  local doc_start, doc_end = find_document_bounds(lines)
  local has_docclass = (not doc_start) and has_documentclass(lines) or false

  ---@type { kind: "frame", title: string | nil, start_line: integer, end_line: integer }[]
  local frames = {}
  ---@type { title: string | nil, start_line: integer }[]
  local frame_stack = {}
  ---@type { kind: NuxifierUnitKind, rank: integer, title: string | nil, line: integer, starred: boolean }[]
  local headers = {}
  ---@type { start_line: integer, end_line: integer }[]
  local env_blocks = {}
  ---@type { env: string, start_line: integer }[]
  local env_stack = {}
  local display_bracket_start = nil
  local display_dollar_start = nil

  if doc_start or not has_docclass then
    local body_start = doc_start and (doc_start + 1) or 1
    local body_end = doc_end and (doc_end - 1) or #lines
    local in_verbatim = nil
    local verbatim_start = nil

    for lnum = body_start, body_end do
      local raw = lines[lnum]
      local line = type(raw) == "string" and raw or ""

      if in_verbatim then
        if line:find("\\end", 1, true) and line:find("\\end%s*{%s*" .. escape_lua_pattern(in_verbatim) .. "%s*}") then
          if verbatim_start then
            table.insert(env_blocks, { start_line = verbatim_start, end_line = lnum })
          end
          in_verbatim = nil
          verbatim_start = nil
        end
      else
        local has_bs = line:find("\\", 1, true) ~= nil
        local has_dd = line:find("$$", 1, true) ~= nil
        if has_bs or has_dd then
          local interesting = has_dd
            or line:find("begin", 1, true) ~= nil
            or line:find("end", 1, true) ~= nil
            or line:find("section", 1, true) ~= nil
            or line:find("chapter", 1, true) ~= nil
            or line:find("frametitle", 1, true) ~= nil
            or line:find("\\[", 1, true) ~= nil
            or line:find("\\]", 1, true) ~= nil

          if interesting then
            local clean = line:sub(-1) == "\r" and line:sub(1, -2) or line
            local code = strip_verb_spans(strip_tex_comment(clean))

            -- Track display-math blocks (\[ ... \] and $$ ... $$) for balanced viewport/paragraph slicing.
            if code:find("\\[", 1, true) or code:find("\\]", 1, true) or code:find("$$", 1, true) then
              local mp = 1
              local mlen = #code
              while mp <= mlen do
                local b = code:byte(mp)
                if b == 92 and mp < mlen and not is_escaped_backslash(code, mp) then
                  local nxt = code:byte(mp + 1)
                  if nxt == 91 then -- \[
                    if not display_bracket_start then
                      display_bracket_start = lnum
                    end
                    mp = mp + 2
                  elseif nxt == 93 then -- \]
                    if display_bracket_start then
                      table.insert(env_blocks, { start_line = display_bracket_start, end_line = lnum })
                      display_bracket_start = nil
                    end
                    mp = mp + 2
                  else
                    mp = mp + 1
                  end
                elseif b == 36 and mp < mlen and code:byte(mp + 1) == 36 and not is_escaped_backslash(code, mp) then
                  if not display_dollar_start then
                    display_dollar_start = lnum
                  else
                    table.insert(env_blocks, { start_line = display_dollar_start, end_line = lnum })
                    display_dollar_start = nil
                  end
                  mp = mp + 2
                else
                  mp = mp + 1
                end
              end
            end

            if
              has_bs
              and (
                code:find("begin", 1, true)
                or code:find("end", 1, true)
                or code:find("section", 1, true)
                or code:find("chapter", 1, true)
                or code:find("frametitle", 1, true)
              )
            then
              local pos = 1
              local len = #code
              local prev_cmd = nil

              while pos <= len do
                local s, e = code:find("\\[%a]+", pos)
                if not s then
                  break
                end
                local cmd = code:sub(s + 1, e)
                pos = e + 1

                if not is_escaped_backslash(code, s) then
                  if cmd == "begin" then
                    local env_name, after_env = parse_braced_arg(code, pos)
                    if env_name then
                      pos = after_env
                      local trimmed_env = vim.trim(env_name)
                      if VERBATIM_ENVS[trimmed_env] then
                        if not code:find("\\end%s*{%s*" .. escape_lua_pattern(trimmed_env) .. "%s*}", pos) then
                          in_verbatim = trimmed_env
                          verbatim_start = lnum
                        end
                        break
                      else
                        table.insert(env_stack, { env = trimmed_env, start_line = lnum })
                        if trimmed_env == "frame" then
                          local p = pos
                          -- Skip Beamer overlay <...> and option [...] specs in any order.
                          for _ = 1, 4 do
                            local p2 = skip_optional_group(code, p, "<", ">")
                            p2 = skip_optional_group(code, p2, "[", "]")
                            if p2 == p then
                              break
                            end
                            p = p2
                          end
                          local title, after_title = parse_braced_arg(code, p)
                          local clean_title = nil
                          if title then
                            pos = after_title
                            local trimmed = vim.trim(title)
                            if trimmed ~= "" then
                              clean_title = trimmed
                            end
                          end
                          table.insert(frame_stack, {
                            title = clean_title,
                            start_line = lnum,
                          })
                        end
                      end
                    end
                  elseif cmd == "end" then
                    local env_name, after_env = parse_braced_arg(code, pos)
                    if env_name then
                      pos = after_env
                      local trimmed_env = vim.trim(env_name)
                      for idx = #env_stack, 1, -1 do
                        if env_stack[idx].env == trimmed_env then
                          local open_env = table.remove(env_stack, idx)
                          table.insert(env_blocks, {
                            start_line = open_env.start_line,
                            end_line = lnum,
                          })
                          break
                        end
                      end
                      if trimmed_env == "frame" and #frame_stack > 0 then
                        local open_frame = table.remove(frame_stack)
                        table.insert(frames, {
                          kind = "frame",
                          title = open_frame.title,
                          start_line = open_frame.start_line,
                          end_line = lnum,
                        })
                      end
                    end
                  elseif cmd == "frametitle" then
                    local p = skip_optional_group(code, pos, "<", ">")
                    p = skip_optional_group(code, p, "[", "]")
                    local title, after_title = parse_braced_arg(code, p)
                    if title then
                      pos = after_title
                      local clean_title = vim.trim(title)
                      if clean_title ~= "" and #frame_stack > 0 then
                        local top = frame_stack[#frame_stack]
                        if not top.title then
                          top.title = clean_title
                        end
                      end
                    end
                  elseif SECTION_RANKS[cmd] and not DEFINITION_CMDS[prev_cmd] then
                    local matched, title, next_pos, is_starred = parse_section_heading(lines, lnum, code, pos, body_end)
                    if matched then
                      pos = next_pos
                      table.insert(headers, {
                        kind = cmd,
                        rank = SECTION_RANKS[cmd],
                        title = title,
                        line = lnum,
                        starred = is_starred == true,
                      })
                    end
                  end
                end

                prev_cmd = cmd
              end
            end
          end
        end
      end
    end
  end

  local res = {
    tick = tick or -1,
    line_count = #lines,
    doc_start = doc_start,
    doc_end = doc_end,
    has_docclass = has_docclass,
    frames = frames,
    headers = headers,
    env_blocks = env_blocks,
  }
  if type(bufnr) == "number" and tick ~= nil then
    structure_cache[bufnr] = res
  end
  return res
end

---Build a guarded single-line `\setcounter{...}` initializer from unstarred headers preceding `start_line`.
---@param headers { kind: NuxifierUnitKind, rank: integer, title: string | nil, line: integer, starred: boolean }[]
---@param start_line integer
---@return string | nil
local function build_counter_setup_line(headers, start_line)
  local ch = 0
  local sec = 0
  local sub = 0
  for _, h in ipairs(headers) do
    if h.line >= start_line then
      break
    end
    if not h.starred then
      if h.kind == "chapter" then
        ch = ch + 1
        sec = 0
        sub = 0
      elseif h.kind == "section" then
        sec = sec + 1
        sub = 0
      elseif h.kind == "subsection" then
        sub = sub + 1
      end
    end
  end
  local parts = {}
  if ch > 0 then
    table.insert(parts, string.format("\\@ifundefined{c@chapter}{}{\\setcounter{chapter}{%d}}", ch))
  end
  if sec > 0 then
    table.insert(parts, string.format("\\@ifundefined{c@section}{}{\\setcounter{section}{%d}}", sec))
  end
  if sub > 0 then
    table.insert(parts, string.format("\\@ifundefined{c@subsection}{}{\\setcounter{subsection}{%d}}", sub))
  end
  if #parts == 0 then
    return nil
  end
  return "\\makeatletter" .. table.concat(parts) .. "\\makeatother"
end

---Compute a balanced `[start_line, end_line]` window around a seed range for `"paragraph"` or `"viewport"` mode.
---@param lines string[]
---@param body_start integer
---@param body_end integer
---@param target_line integer
---@param env_blocks { start_line: integer, end_line: integer }[]
---@param kind "paragraph" | "viewport"
---@param opts NuxifierFindUnitOpts | nil
---@return integer | nil start_line
---@return integer | nil end_line
local function compute_balanced_window(lines, body_start, body_end, target_line, env_blocks, kind, opts)
  local seed_start = target_line
  local seed_end = target_line

  if kind == "viewport" then
    local margin = (opts and type(opts.margin_lines) == "number" and opts.margin_lines >= 0)
        and math.floor(opts.margin_lines)
      or 25
    local vtop = (opts and type(opts.view_top) == "number" and opts.view_top >= 1) and math.floor(opts.view_top)
      or target_line
    local vbot = (opts and type(opts.view_bottom) == "number" and opts.view_bottom >= 1)
        and math.floor(opts.view_bottom)
      or target_line
    if vtop > vbot then
      vtop, vbot = vbot, vtop
    end
    seed_start = math.max(body_start, math.min(vtop, target_line) - margin)
    seed_end = math.min(body_end, math.max(vbot, target_line) + margin)
  else
    -- If cursor sits on a blank line, nudge toward the nearest non-blank paragraph line.
    if is_blank_line(lines[target_line]) then
      local found = nil
      for delta = 1, 5 do
        if target_line - delta >= body_start and not is_blank_line(lines[target_line - delta]) then
          found = target_line - delta
          break
        end
        if target_line + delta <= body_end and not is_blank_line(lines[target_line + delta]) then
          found = target_line + delta
          break
        end
      end
      if not found then
        return nil, nil
      end
      seed_start = found
      seed_end = found
    end
  end

  local start_line = seed_start
  local end_line = seed_end

  -- Expand to blank-line paragraph boundaries.
  while start_line > body_start and not is_blank_line(lines[start_line - 1]) do
    start_line = start_line - 1
  end
  while end_line < body_end and not is_blank_line(lines[end_line + 1]) do
    end_line = end_line + 1
  end

  -- Expand to include any overlapping \begin{env}...\end{env}, \[...\], or $$...$$ block to fixed point.
  local changed = true
  local iters = 0
  while changed and iters < 32 do
    changed = false
    iters = iters + 1
    for _, blk in ipairs(env_blocks) do
      if blk.start_line <= end_line and blk.end_line >= start_line then
        if blk.start_line < start_line then
          start_line = math.max(body_start, blk.start_line)
          changed = true
        end
        if blk.end_line > end_line then
          end_line = math.min(body_end, blk.end_line)
          changed = true
        end
      end
    end
  end

  -- Trim leading/trailing blank lines inside the balanced range.
  while start_line < end_line and is_blank_line(lines[start_line]) do
    start_line = start_line + 1
  end
  while end_line > start_line and is_blank_line(lines[end_line]) do
    end_line = end_line - 1
  end

  -- Ensure the selected slice actually contains non-comment TeX content.
  local has_code = false
  for i = start_line, end_line do
    if has_code_content(lines[i]) then
      has_code = true
      break
    end
  end
  if not has_code then
    return nil, nil
  end

  return start_line, end_line
end

---Find the smallest enclosing structural LaTeX unit around cursor_line.
---@param lines string[]
---@param cursor_line integer 1-indexed cursor line.
---@param source_file string
---@param granularity NuxifierPartialGranularity | nil
---@param opts NuxifierFindUnitOpts | nil
---@return NuxifierPartialSlice | nil
function M.find_enclosing_unit(lines, cursor_line, source_file, granularity, opts)
  if type(lines) ~= "table" or #lines == 0 then
    return nil
  end
  if type(cursor_line) ~= "number" then
    return nil
  end
  local target_line = math.floor(cursor_line)
  if target_line < 1 or target_line > #lines then
    return nil
  end

  local resolved_gran = granularity or "auto"
  if
    resolved_gran ~= "auto"
    and resolved_gran ~= "viewport"
    and resolved_gran ~= "paragraph"
    and resolved_gran ~= "frame"
    and not SECTION_RANKS[resolved_gran]
  then
    return nil
  end

  local scanned = scan_document_structure(lines, opts)
  local doc_start = scanned.doc_start
  local doc_end = scanned.doc_end
  if doc_start then
    -- Cursor inside preamble (or on \begin{document}) falls back cleanly to a full build.
    if target_line <= doc_start then
      return nil
    end
  elseif scanned.has_docclass then
    -- File has \documentclass without \begin{document}: treat entire file as preamble.
    return nil
  end

  if doc_end and target_line >= doc_end then
    return nil
  end

  local body_start = doc_start and (doc_start + 1) or 1
  local body_end = doc_end and (doc_end - 1) or #lines
  if body_start > body_end or target_line < body_start or target_line > body_end then
    return nil
  end

  if resolved_gran == "paragraph" or resolved_gran == "viewport" then
    local start_line, end_line =
      compute_balanced_window(lines, body_start, body_end, target_line, scanned.env_blocks, resolved_gran, opts)
    if not start_line or not end_line then
      return nil
    end
    local slice_lines = {}
    for i = start_line, end_line do
      local clean = (lines[i] or ""):gsub("\r$", "")
      table.insert(slice_lines, clean)
    end
    ---@type NuxifierPartialSlice
    return {
      kind = resolved_gran,
      title = nil,
      start_line = start_line,
      end_line = end_line,
      source_file = normalize_abs(source_file),
      lines = slice_lines,
      counter_setup_line = build_counter_setup_line(scanned.headers, start_line),
    }
  end

  local frames = scanned.frames
  local headers = scanned.headers

  -- Build enclosing candidate map keyed by unit kind.
  ---@type table<NuxifierUnitKind, { kind: NuxifierUnitKind, title: string | nil, start_line: integer, end_line: integer }>
  local best_by_kind = {}

  -- 1. Select the innermost closed Beamer frame containing target_line.
  for _, fr in ipairs(frames) do
    if fr.start_line <= target_line and target_line <= fr.end_line then
      local cur = best_by_kind.frame
      if not cur or (fr.end_line - fr.start_line) < (cur.end_line - cur.start_line) then
        best_by_kind.frame = fr
      end
    end
  end

  -- 2. Compute end boundaries for each chapter/section/subsection header and select enclosing units.
  for idx, h in ipairs(headers) do
    local end_line = body_end
    for j = idx + 1, #headers do
      if headers[j].rank <= h.rank then
        end_line = math.max(h.line, headers[j].line - 1)
        break
      end
    end

    if h.line <= target_line and target_line <= end_line then
      local cur = best_by_kind[h.kind]
      if not cur or h.line >= cur.start_line then
        best_by_kind[h.kind] = {
          kind = h.kind,
          title = h.title,
          start_line = h.line,
          end_line = end_line,
        }
      end
    end
  end

  local chosen = nil
  if resolved_gran == "auto" then
    for _, kind in ipairs(AUTO_PRIORITY) do
      if best_by_kind[kind] then
        chosen = best_by_kind[kind]
        break
      end
    end
  else
    chosen = best_by_kind[resolved_gran]
  end

  if not chosen then
    return nil
  end

  local slice_lines = {}
  for i = chosen.start_line, chosen.end_line do
    local clean = (lines[i] or ""):gsub("\r$", "")
    table.insert(slice_lines, clean)
  end

  ---@type NuxifierPartialSlice
  return {
    kind = chosen.kind,
    title = chosen.title,
    start_line = chosen.start_line,
    end_line = chosen.end_line,
    source_file = normalize_abs(source_file),
    lines = slice_lines,
  }
end

---Build the single-line TeX hook importing main.aux (and biblatex companion main.bbl) read-only.
---@param main_aux_path string
---@return string
local function build_aux_import_line(main_aux_path)
  local norm_aux = normalize_abs(main_aux_path)
  local aux_import = string.format(
    '\\AtBeginDocument{\\makeatletter\\InputIfFileExists{"\\detokenize{%s}"}{}{}\\makeatother}',
    norm_aux
  )

  -- When biblatex is loaded under -jobname=partial, it looks for partial.bbl instead of main.bbl.
  -- Redirect \blx@bblfile to read the companion <jobname>.bbl read-only without modifying main.aux/main.bbl.
  if norm_aux:lower():sub(-4) == ".aux" then
    local base_path = norm_aux:sub(1, -5)
    local bbl_path = base_path .. ".bbl"
    local bbl_hook = string.format(
      '\\@ifundefined{blx@bblfile}{}{\\def\\blx@bblfile{\\blx@secinit\\begingroup\\blx@bblstart\\blx@ifsigned{"\\detokenize{%s}"}{bbl}{\\InputIfFileExists{"\\detokenize{%s}"}{\\global\\toggletrue{blx@bbldone}}{}}{}\\blx@bblend\\endgroup\\csnumgdef{blx@labelnumber@\\the\\c@refsection}{0}}}',
      base_path,
      bbl_path
    )
    return "\\makeatletter" .. aux_import .. bbl_hook .. "\\makeatother"
  end

  return aux_import
end

---Wrap an extracted slice in a self-contained partial document and compute its line offset.
---@param preamble_lines string[]
---@param slice NuxifierPartialSlice
---@param opts NuxifierPartialBuildOpts | nil
---@return NuxifierPartialDocument
function M.build_document(preamble_lines, slice, opts)
  if type(preamble_lines) ~= "table" then
    error("nuxifier.partial.build_document: preamble_lines must be a table", 2)
  end
  if type(slice) ~= "table" or type(slice.lines) ~= "table" or type(slice.start_line) ~= "number" then
    error("nuxifier.partial.build_document: invalid slice", 2)
  end

  local resolved_opts = opts or {}
  local use_nofiles = resolved_opts.use_nofiles ~= false
  local main_aux_path = resolved_opts.main_aux_path
  local use_endofdump = resolved_opts.use_endofdump == true
  local uncompressed_pdf = resolved_opts.uncompressed_pdf == true

  ---@type string[]
  local out = {}

  if use_endofdump then
    -- Terminate mylatexformat skip loop before tail lines, \nofiles, and \AtBeginDocument hooks.
    table.insert(out, "%")
    table.insert(out, "\\endofdump")
  end

  -- Emit plain preamble lines, `%`-padded + tail preamble lines, or tail lines after \endofdump.
  for _, line in ipairs(preamble_lines) do
    local clean = type(line) == "string" and (line:gsub("\r$", "")) or ""
    table.insert(out, clean)
  end

  if uncompressed_pdf then
    table.insert(out, "\\pdfcompresslevel=0\\pdfobjcompresslevel=0")
  end

  if use_nofiles then
    table.insert(out, "\\nofiles")
  end

  if type(main_aux_path) == "string" and main_aux_path ~= "" then
    table.insert(out, build_aux_import_line(main_aux_path))
  end

  table.insert(out, "\\begin{document}")

  if type(slice.counter_setup_line) == "string" and slice.counter_setup_line ~= "" then
    table.insert(out, slice.counter_setup_line)
  end

  local partial_slice_start_line = #out + 1
  for _, line in ipairs(slice.lines) do
    local clean = type(line) == "string" and (line:gsub("\r$", "")) or ""
    table.insert(out, clean)
  end

  table.insert(out, "\\end{document}")

  local line_offset = partial_slice_start_line - slice.start_line

  ---@type NuxifierPartialDocument
  return {
    slice = slice,
    lines = out,
    line_offset = line_offset,
  }
end

return M
