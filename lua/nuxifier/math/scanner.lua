---Pure-Lua scanner for closed and unclosed LaTeX math spans around the cursor.
---Handles $...$, $$...$$, \(...\), \[...\], and outer math environments without tree-sitter.

---@alias NuxifierMathKind "inline_dollar" | "display_dollar" | "inline_paren" | "display_bracket" | "env"

---@class NuxifierMathSpan
---@field kind NuxifierMathKind
---@field env_name string | nil Outer math environment name when kind == "env".
---@field env_arg string | nil Mandatory environment argument (e.g. alignat column count).
---@field closed boolean True when a matching closing delimiter exists for this span.
---@field display_style boolean True for display math, false for inline math.
---@field open_row integer 1-indexed line of the opening delimiter.
---@field open_col integer 0-indexed byte column of the opening delimiter start.
---@field content_start_row integer 1-indexed line where math content begins.
---@field content_start_col integer 0-indexed byte column where math content begins.
---@field close_row integer 1-indexed line where extracted math content ends.
---@field close_col integer 0-indexed exclusive byte column where extracted math content ends.
---@field raw_tex string Extracted math interior with unescaped line comments stripped.

---@class NuxifierMathScanOpts
---@field mode "i" | "n" | nil Editor mode ("i" default clamps unclosed spans at cursor_col).
---@field lookback_lines integer | nil Max lines to scan above cursor for environments (default 300).
---@field lookahead_lines integer | nil Max lines to scan below cursor for environments (default 150).
---@field doc_structure { body_start: integer | nil, body_end: integer | nil, verbatim_ranges: { start_row: integer, end_row: integer }[] } | nil Optional precomputed document structure cache.

local M = {}

---@type table<string, boolean>
local VERBATIM_ENVS = {
  verbatim = true,
  ["verbatim*"] = true,
  lstlisting = true,
  minted = true,
  comment = true,
  luacode = true,
  ["luacode*"] = true,
}

---@type table<string, { display: boolean, has_arg: boolean | nil }>
local OUTER_MATH_ENVS = {
  equation = { display = true },
  ["equation*"] = { display = true },
  align = { display = true },
  ["align*"] = { display = true },
  gather = { display = true },
  ["gather*"] = { display = true },
  multline = { display = true },
  ["multline*"] = { display = true },
  flalign = { display = true },
  ["flalign*"] = { display = true },
  alignat = { display = true, has_arg = true },
  ["alignat*"] = { display = true, has_arg = true },
  displaymath = { display = true },
  empheq = { display = true },
  dmath = { display = true },
  ["dmath*"] = { display = true },
  tikzcd = { display = true },
  math = { display = false },
}

---@type table<string, boolean>
local SECTION_BREAK_CMDS = {
  part = true,
  chapter = true,
  section = true,
  subsection = true,
  subsubsection = true,
  paragraph = true,
}

---Escape a literal string for Lua pattern matching.
---@param str string
---@return string
local function escape_lua_pattern(str)
  return (str:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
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

---Find the 1-indexed byte offset of the first unescaped `%` comment in `line`, or nil.
---@param line string
---@return integer | nil
local function find_comment_byte(line)
  local i = 1
  local len = #line
  while i <= len do
    local pct = line:find("%", i, true)
    if not pct then
      return nil
    end
    if not is_escaped_backslash(line, pct) then
      return pct
    end
    i = pct + 1
  end
  return nil
end

---Strip unescaped `%...` comment from a single line (preserving length of prefix bytes).
---@param line string
---@return string code
---@return integer | nil comment_byte
local function strip_comment_with_pos(line)
  local clean = (line or ""):gsub("\r$", "")
  local pct = find_comment_byte(clean)
  if pct then
    return clean:sub(1, pct - 1), pct
  end
  return clean, nil
end

---Replace inline `\verb|...|` and `\verb*|...|` spans with spaces of identical byte length
---so byte offsets on the line remain 1-to-1 with the original line.
---@param code string
---@return string masked
---@return { s: integer, e: integer }[] spans
local function mask_verb_spans(code)
  local out = {}
  local spans = {}
  local pos = 1
  local len = #code
  while pos <= len do
    local s, e = code:find("\\verb%*?", pos)
    if not s then
      table.insert(out, code:sub(pos))
      break
    end
    local delim_idx = e + 1
    local delim = delim_idx <= len and code:sub(delim_idx, delim_idx) or ""
    if not is_escaped_backslash(code, s) and delim ~= "" and not delim:match("[%a%s]") then
      local close_idx = code:find(delim, delim_idx + 1, true)
      if close_idx then
        if s > pos then
          table.insert(out, code:sub(pos, s - 1))
        end
        table.insert(out, string.rep(" ", close_idx - s + 1))
        table.insert(spans, { s = s, e = close_idx })
        pos = close_idx + 1
      else
        -- Unclosed \verb on this line masks through end of line.
        if s > pos then
          table.insert(out, code:sub(pos, s - 1))
        end
        table.insert(out, string.rep(" ", len - s + 1))
        table.insert(spans, { s = s, e = len })
        pos = len + 1
      end
    else
      table.insert(out, code:sub(pos, e))
      pos = e + 1
    end
  end
  return table.concat(out), spans
end

---Skip ASCII whitespace starting at 1-indexed `pos`.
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

---Parse a balanced `{...}` group starting at `pos` (after optional whitespace).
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

---Compare `(r1, c1)` against `(r2, c2)` where `r` is 1-indexed row and `c` is 0-indexed byte col.
---@param r1 integer
---@param c1 integer
---@param r2 integer
---@param c2 integer
---@return integer cmp (-1 if <, 0 if ==, 1 if >)
local function cmp_pos(r1, c1, r2, c2)
  if r1 < r2 then
    return -1
  elseif r1 > r2 then
    return 1
  elseif c1 < c2 then
    return -1
  elseif c1 > c2 then
    return 1
  end
  return 0
end

---Find document body bounds and verbatim intervals across `lines`.
---@param lines string[]
---@return integer | nil body_start
---@return integer | nil body_end
---@return { start_row: integer, end_row: integer }[] verbatim_ranges
local function analyze_document_structure(lines)
  local doc_start = nil
  local doc_end = nil
  local saw_documentclass = false
  local in_verbatim = nil
  local verb_start = nil
  local verbatim_ranges = {}

  for lnum, raw in ipairs(lines) do
    if type(raw) == "string" and raw ~= "" then
      if in_verbatim then
        if raw:find("\\end", 1, true) then
          local line = raw:gsub("\r$", "")
          if line:find("\\end%s*{%s*" .. escape_lua_pattern(in_verbatim) .. "%s*}") then
            table.insert(verbatim_ranges, { start_row = verb_start, end_row = lnum })
            in_verbatim = nil
            verb_start = nil
          end
        end
      elseif raw:find("\\", 1, true) then
        local maybe_begin = raw:find("\\begin", 1, true) ~= nil
        local maybe_end = raw:find("\\end", 1, true) ~= nil
        local maybe_docclass = (not saw_documentclass) and (raw:find("\\documentclass", 1, true) ~= nil)
        if maybe_begin or maybe_end or maybe_docclass then
          local line = raw:gsub("\r$", "")
          local code = mask_verb_spans((strip_comment_with_pos(line)))
          if maybe_docclass and code:find("\\documentclass%f[%A]") then
            saw_documentclass = true
          end
          if maybe_begin or maybe_end then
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
                      if code:find("\\end%s*{%s*" .. escape_lua_pattern(trimmed) .. "%s*}", pos) then
                        table.insert(verbatim_ranges, { start_row = lnum, end_row = lnum })
                      else
                        in_verbatim = trimmed
                        verb_start = lnum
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
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
  end

  if in_verbatim and verb_start then
    table.insert(verbatim_ranges, { start_row = verb_start, end_row = #lines })
  end

  if not doc_start and saw_documentclass then
    return nil, nil, verbatim_ranges
  end

  local b_start = doc_start and (doc_start + 1) or 1
  local b_end = doc_end and (doc_end - 1) or #lines
  return b_start, b_end, verbatim_ranges
end

---Precompute document body bounds and verbatim intervals for reuse across cursor moves.
---@param lines string[]
---@return { body_start: integer | nil, body_end: integer | nil, verbatim_ranges: { start_row: integer, end_row: integer }[] }
function M.analyze_document_structure(lines)
  local body_start, body_end, verbatim_ranges = analyze_document_structure(lines)
  return {
    body_start = body_start,
    body_end = body_end,
    verbatim_ranges = verbatim_ranges,
  }
end

---Check whether `row` falls inside any recorded multi-line verbatim range.
---@param verbatim_ranges { start_row: integer, end_row: integer }[]
---@param row integer
---@return boolean
local function is_row_in_verbatim(verbatim_ranges, row)
  for _, rng in ipairs(verbatim_ranges) do
    if rng.start_row <= row and row <= rng.end_row then
      return true
    end
  end
  return false
end

---Extract comment-stripped text from `(srow, scol)` to `(erow, ecol)` (0-indexed cols, `ecol` exclusive).
---@param lines string[]
---@param srow integer
---@param scol integer
---@param erow integer
---@param ecol integer
---@return string
local function extract_clean_range(lines, srow, scol, erow, ecol)
  if cmp_pos(srow, scol, erow, ecol) >= 0 then
    return ""
  end
  local chunks = {}
  for r = srow, erow do
    local code = strip_comment_with_pos(lines[r] or "")
    local c_start = (r == srow) and (scol + 1) or 1
    local c_end = (r == erow) and math.min(#code, ecol) or #code
    if c_start <= #code + 1 and c_start <= c_end then
      table.insert(chunks, code:sub(c_start, c_end))
    elseif c_start <= c_end + 1 then
      table.insert(chunks, "")
    end
  end
  return table.concat(chunks, "\n")
end

---Check whether a cleaned line is blank (whitespace only).
---@param line string
---@return boolean
local function is_blank_tex_line(line)
  local raw = (line or ""):gsub("\r$", "")
  -- In TeX, a line starting with `%` (or containing a `%` after whitespace only) is a pure comment
  -- line and does NOT emit `\par`, whereas a truly empty/whitespace-only line without `%` emits `\par`!
  if raw:match("^%s*$") then
    return true
  end
  return false
end

---Tokenize outer block math delimiters (`\begin{...}`, `\end{...}`, `\[`, `\]`, `\(`, `\)`, section breaks)
---across `[start_row .. end_row]`.
---@param lines string[]
---@param start_row integer
---@param end_row integer
---@param verbatim_ranges { start_row: integer, end_row: integer }[]
---@return table[]
local function tokenize_block_delims(lines, start_row, end_row, verbatim_ranges)
  local tokens = {}
  for r = start_row, end_row do
    local raw_line = lines[r]
    if type(raw_line) == "string" and raw_line:find("\\", 1, true) and not is_row_in_verbatim(verbatim_ranges, r) then
      local code = mask_verb_spans((strip_comment_with_pos(raw_line)))
      local pos = 1
      local len = #code
      while pos <= len do
        local bs_idx = code:find("\\", pos, true)
        if not bs_idx then
          break
        end
        if is_escaped_backslash(code, bs_idx) then
          pos = bs_idx + 1
        else
          local next_ch = (bs_idx < len) and code:sub(bs_idx + 1, bs_idx + 1) or ""
          if next_ch == "[" then
            table.insert(tokens, {
              type = "open_bracket",
              kind = "display_bracket",
              display_style = true,
              row = r,
              open_col = bs_idx - 1,
              after_col = bs_idx + 1,
            })
            pos = bs_idx + 2
          elseif next_ch == "]" then
            table.insert(tokens, {
              type = "close_bracket",
              row = r,
              open_col = bs_idx - 1,
              after_col = bs_idx + 1,
            })
            pos = bs_idx + 2
          elseif next_ch == "(" then
            table.insert(tokens, {
              type = "open_paren",
              kind = "inline_paren",
              display_style = false,
              row = r,
              open_col = bs_idx - 1,
              after_col = bs_idx + 1,
            })
            pos = bs_idx + 2
          elseif next_ch == ")" then
            table.insert(tokens, {
              type = "close_paren",
              row = r,
              open_col = bs_idx - 1,
              after_col = bs_idx + 1,
            })
            pos = bs_idx + 2
          else
            local cs, ce = code:find("^\\[%a]+", bs_idx)
            if cs then
              local cmd = code:sub(cs + 1, ce)
              pos = ce + 1
              if cmd == "begin" then
                local env_name, after_env = parse_braced_arg(code, pos)
                if env_name then
                  local trimmed = vim.trim(env_name)
                  pos = after_env
                  local spec = OUTER_MATH_ENVS[trimmed]
                  if spec then
                    local env_arg = nil
                    if spec.has_arg then
                      local arg_val, after_arg = parse_braced_arg(code, pos)
                      if arg_val then
                        env_arg = vim.trim(arg_val)
                        pos = after_arg
                      end
                    end
                    -- Skip optional [...] argument on environments like empheq[box=\fbox]{align}
                    local p_opt = skip_ws(code, pos)
                    if p_opt <= len and code:sub(p_opt, p_opt) == "[" then
                      local _, close_opt = code:find("%b[]", p_opt)
                      if close_opt then
                        pos = close_opt + 1
                      end
                    end
                    if trimmed == "empheq" then
                      local inner_env, after_inner = parse_braced_arg(code, pos)
                      if inner_env then
                        env_arg = vim.trim(inner_env)
                        pos = after_inner
                      end
                    end
                    table.insert(tokens, {
                      type = "open_env",
                      kind = "env",
                      env_name = trimmed,
                      env_arg = env_arg,
                      display_style = spec.display,
                      row = r,
                      open_col = cs - 1,
                      after_col = pos - 1,
                    })
                  elseif trimmed == "frame" then
                    table.insert(tokens, {
                      type = "section_break",
                      row = r,
                      open_col = cs - 1,
                      after_col = pos - 1,
                    })
                  end
                end
              elseif cmd == "end" then
                local env_name, after_env = parse_braced_arg(code, pos)
                if env_name then
                  local trimmed = vim.trim(env_name)
                  pos = after_env
                  if OUTER_MATH_ENVS[trimmed] then
                    table.insert(tokens, {
                      type = "close_env",
                      env_name = trimmed,
                      row = r,
                      open_col = cs - 1,
                      after_col = pos - 1,
                    })
                  elseif trimmed == "frame" or trimmed == "document" then
                    table.insert(tokens, {
                      type = "section_break",
                      row = r,
                      open_col = cs - 1,
                      after_col = pos - 1,
                    })
                  end
                end
              elseif SECTION_BREAK_CMDS[cmd] then
                table.insert(tokens, {
                  type = "section_break",
                  row = r,
                  open_col = cs - 1,
                  after_col = pos - 1,
                })
              end
            else
              pos = bs_idx + 1
            end
          end
        end
      end
    end
  end
  return tokens
end

---Detect an enclosing `\begin{env}`, `\[...\]`, or `\(...\)` block around `(cursor_row, eff_col)`.
---@param lines string[]
---@param cursor_row integer
---@param eff_col integer
---@param clamp_col integer
---@param body_start integer
---@param body_end integer
---@param verbatim_ranges { start_row: integer, end_row: integer }[]
---@param opts NuxifierMathScanOpts
---@return NuxifierMathSpan | nil
local function scan_asymmetric_blocks(
  lines,
  cursor_row,
  eff_col,
  clamp_col,
  body_start,
  body_end,
  verbatim_ranges,
  opts
)
  local lookback = opts.lookback_lines or 300
  local lookahead = opts.lookahead_lines or 150
  local start_row = math.max(body_start, cursor_row - lookback)
  local end_row = math.min(body_end, cursor_row + lookahead)

  local tokens = tokenize_block_delims(lines, start_row, end_row, verbatim_ranges)
  local stack = {}
  local after_idx = #tokens + 1

  for idx, tok in ipairs(tokens) do
    -- Token starts strictly after cursor effective position -> stop pre-cursor pass.
    if cmp_pos(tok.row, tok.open_col, cursor_row, eff_col) >= 0 then
      after_idx = idx
      break
    end

    if tok.type == "open_env" or tok.type == "open_bracket" or tok.type == "open_paren" then
      -- Only consider cursor inside opener once cursor is at or past `after_col`.
      if cmp_pos(cursor_row, clamp_col, tok.row, tok.after_col) >= 0 then
        table.insert(stack, tok)
      else
        -- Cursor is sitting inside the `\begin{align}` tag itself, not inside math body yet.
        return nil
      end
    elseif tok.type == "close_env" then
      for s = #stack, 1, -1 do
        if stack[s].type == "open_env" and stack[s].env_name == tok.env_name then
          -- If the closer already finished at or before clamp_col, pop it.
          if cmp_pos(tok.row, tok.after_col, cursor_row, clamp_col) <= 0 then
            for k = #stack, s, -1 do
              table.remove(stack, k)
            end
          elseif cmp_pos(cursor_row, clamp_col, tok.row, tok.open_col) > 0 then
            -- Cursor is inside the `\end{align}` tag itself.
            return nil
          else
            -- Closer starts at cursor_col (e.g. cursor right before `\end{align}`): keep on stack and handle as after_idx!
            after_idx = idx
          end
          break
        end
      end
      if after_idx == idx then
        break
      end
    elseif tok.type == "close_bracket" then
      for s = #stack, 1, -1 do
        if stack[s].type == "open_bracket" then
          if cmp_pos(tok.row, tok.after_col, cursor_row, clamp_col) <= 0 then
            for k = #stack, s, -1 do
              table.remove(stack, k)
            end
          elseif cmp_pos(cursor_row, clamp_col, tok.row, tok.open_col) > 0 then
            return nil
          else
            after_idx = idx
          end
          break
        end
      end
      if after_idx == idx then
        break
      end
    elseif tok.type == "close_paren" then
      for s = #stack, 1, -1 do
        if stack[s].type == "open_paren" then
          if cmp_pos(tok.row, tok.after_col, cursor_row, clamp_col) <= 0 then
            for k = #stack, s, -1 do
              table.remove(stack, k)
            end
          elseif cmp_pos(cursor_row, clamp_col, tok.row, tok.open_col) > 0 then
            return nil
          else
            after_idx = idx
          end
          break
        end
      end
      if after_idx == idx then
        break
      end
    elseif tok.type == "section_break" then
      stack = {}
    end
  end

  local open_tok = stack[#stack]
  if not open_tok then
    return nil
  end

  -- For inline `\(...\)`, blank lines (\par) between open_tok.row and cursor_row invalidate inline math.
  if open_tok.type == "open_paren" then
    for r = open_tok.row + 1, cursor_row do
      if is_blank_tex_line(lines[r]) then
        return nil
      end
    end
  end

  -- Look ahead from `after_idx` to determine whether a matching closer exists before any conflicting opener/break.
  local close_tok = nil
  for idx = after_idx, #tokens do
    local tok = tokens[idx]
    if open_tok.type == "open_paren" then
      -- Check if a blank line intervened before `tok.row`
      for r = math.max(cursor_row, open_tok.row) + 1, tok.row do
        if is_blank_tex_line(lines[r]) then
          tok = nil
          break
        end
      end
      if not tok then
        break
      end
    end

    if open_tok.type == "open_env" then
      if tok.type == "close_env" and tok.env_name == open_tok.env_name then
        close_tok = tok
        break
      elseif tok.type == "open_env" or tok.type == "open_bracket" or tok.type == "section_break" then
        -- Outer math environments cannot nest inside each other in LaTeX.
        break
      end
    elseif open_tok.type == "open_bracket" then
      if tok.type == "close_bracket" then
        close_tok = tok
        break
      elseif tok.type == "open_bracket" or tok.type == "open_env" or tok.type == "section_break" then
        break
      end
    elseif open_tok.type == "open_paren" then
      if tok.type == "close_paren" then
        close_tok = tok
        break
      elseif
        tok.type == "open_paren"
        or tok.type == "open_bracket"
        or tok.type == "open_env"
        or tok.type == "section_break"
      then
        break
      end
    end
  end

  local closed = close_tok ~= nil
  local end_r = closed and close_tok.row or cursor_row
  local end_c = closed and close_tok.open_col or clamp_col

  ---@type NuxifierMathSpan
  return {
    kind = open_tok.kind,
    env_name = open_tok.env_name,
    env_arg = open_tok.env_arg,
    closed = closed,
    display_style = open_tok.display_style,
    open_row = open_tok.row,
    open_col = open_tok.open_col,
    content_start_row = open_tok.row,
    content_start_col = open_tok.after_col,
    close_row = end_r,
    close_col = end_c,
    raw_tex = extract_clean_range(lines, open_tok.row, open_tok.after_col, end_r, end_c),
  }
end

---Scan `$ ... $` and `$$ ... $$` within the paragraph surrounding `(cursor_row, cursor_col)`.
---@param lines string[]
---@param cursor_row integer
---@param clamp_col integer
---@param mode "i" | "n"
---@param body_start integer
---@param body_end integer
---@param verbatim_ranges { start_row: integer, end_row: integer }[]
---@return NuxifierMathSpan | nil
local function scan_dollar_paragraph(lines, cursor_row, clamp_col, mode, body_start, body_end, verbatim_ranges)
  if is_blank_tex_line(lines[cursor_row]) then
    return nil
  end

  local para_start = cursor_row
  while para_start > body_start and (cursor_row - para_start) < 80 do
    local prev = para_start - 1
    if is_blank_tex_line(lines[prev]) or is_row_in_verbatim(verbatim_ranges, prev) then
      break
    end
    local prev_code = strip_comment_with_pos(lines[prev] or "")
    if prev_code:find("\\section%f[%A]") or prev_code:find("\\subsection%f[%A]") or prev_code:find("\\chapter%f[%A]") then
      break
    end
    para_start = prev
  end

  local para_end = cursor_row
  while para_end < body_end and (para_end - cursor_row) < 80 do
    local nxt = para_end + 1
    if is_blank_tex_line(lines[nxt]) or is_row_in_verbatim(verbatim_ranges, nxt) then
      break
    end
    local nxt_code = strip_comment_with_pos(lines[nxt] or "")
    if nxt_code:find("\\section%f[%A]") or nxt_code:find("\\subsection%f[%A]") or nxt_code:find("\\chapter%f[%A]") then
      break
    end
    para_end = nxt
  end

  -- Tokenize `$`, `$$`, `{`, `}` across `[para_start .. para_end]`.
  -- In Insert mode, never merge two `$` across `clamp_col` on `cursor_row` so `$|$` autopair
  -- splits cleanly into opening `$` before cursor and closing `$` after cursor.
  ---@type { type: "single" | "double" | "lbrace" | "rbrace", row: integer, col: integer, after_col: integer }[]
  local tokens = {}
  local single_before = 0
  local single_after = 0
  local double_before = 0
  local double_after = 0

  for r = para_start, para_end do
    local code = mask_verb_spans((strip_comment_with_pos(lines[r] or "")))
    local i = 1
    local len = #code
    while i <= len do
      local ch = code:sub(i, i)
      if ch == "$" and not is_escaped_backslash(code, i) then
        local col0 = i - 1
        local can_merge_double = (i < len)
          and (code:sub(i + 1, i + 1) == "$")
          and not (mode == "i" and r == cursor_row and col0 < clamp_col and (col0 + 1) >= clamp_col)

        if can_merge_double then
          table.insert(tokens, {
            type = "double",
            row = r,
            col = col0,
            after_col = col0 + 2,
          })
          local is_before
          if mode == "i" then
            is_before = cmp_pos(r, col0 + 2, cursor_row, clamp_col) <= 0
          else
            is_before = cmp_pos(r, col0, cursor_row, clamp_col) <= 0
          end
          if is_before then
            double_before = double_before + 1
          else
            double_after = double_after + 1
          end
          i = i + 2
        else
          table.insert(tokens, {
            type = "single",
            row = r,
            col = col0,
            after_col = col0 + 1,
          })
          local is_before
          if mode == "i" then
            is_before = cmp_pos(r, col0 + 1, cursor_row, clamp_col) <= 0
          else
            is_before = cmp_pos(r, col0, cursor_row, clamp_col) <= 0
          end
          if is_before then
            single_before = single_before + 1
          else
            single_after = single_after + 1
          end
          i = i + 1
        end
      elseif ch == "{" and not is_escaped_backslash(code, i) then
        table.insert(tokens, { type = "lbrace", row = r, col = i - 1, after_col = i })
        i = i + 1
      elseif ch == "}" and not is_escaped_backslash(code, i) then
        table.insert(tokens, { type = "rbrace", row = r, col = i - 1, after_col = i })
        i = i + 1
      else
        i = i + 1
      end
    end
  end

  if double_before == 0 and single_before == 0 then
    return nil
  end

  -- Simulate open/close transitions with brace-depth tracking for nested `\text{... $y$ ...}`.
  local total_single_even = ((single_before + single_after) % 2) == 0
  local total_double_even = ((double_before + double_after) % 2) == 0

  local active = nil
  local brace_depth = 0
  local inner_dollar = false

  for _, tok in ipairs(tokens) do
    local past_cursor
    if mode == "i" then
      past_cursor = cmp_pos(tok.row, tok.after_col, cursor_row, clamp_col) > 0
    else
      past_cursor = cmp_pos(tok.row, tok.col, cursor_row, clamp_col) > 0
    end

    if not past_cursor then
      -- If cursor sits right between the two `$` of a `$$` token in normal mode, ignore straddle.
      if not active then
        if tok.type == "double" then
          active = {
            kind = "display_dollar",
            delim = "double",
            display_style = true,
            open_row = tok.row,
            open_col = tok.col,
            after_col = tok.after_col,
          }
          brace_depth = 0
          inner_dollar = false
        elseif tok.type == "single" then
          active = {
            kind = "inline_dollar",
            delim = "single",
            display_style = false,
            open_row = tok.row,
            open_col = tok.col,
            after_col = tok.after_col,
          }
          brace_depth = 0
          inner_dollar = false
        end
      else
        if tok.type == "lbrace" then
          brace_depth = brace_depth + 1
        elseif tok.type == "rbrace" then
          if brace_depth > 0 then
            brace_depth = brace_depth - 1
            if brace_depth == 0 then
              inner_dollar = false
            end
          end
        elseif tok.type == active.delim then
          if brace_depth > 0 and total_single_even and active.delim == "single" then
            -- Nested `$` inside `\text{... $y$ ...}` in a balanced paragraph.
            inner_dollar = not inner_dollar
          else
            -- In Normal mode, if cursor sits directly ON the closing `$` (`tok.row == cursor_row and tok.col == clamp_col`),
            -- keep `active` open and treat this token as the closing delimiter!
            if mode == "n" and tok.row == cursor_row and tok.col == clamp_col then
              return {
                kind = active.kind,
                env_name = nil,
                env_arg = nil,
                closed = true,
                display_style = active.display_style,
                open_row = active.open_row,
                open_col = active.open_col,
                content_start_row = active.open_row,
                content_start_col = active.after_col,
                close_row = tok.row,
                close_col = tok.col,
                raw_tex = extract_clean_range(lines, active.open_row, active.after_col, tok.row, tok.col),
              }
            end
            active = nil
            brace_depth = 0
            inner_dollar = false
          end
        end
      end
    else
      -- We reached the first token after the cursor!
      if not active then
        return nil
      end

      -- Check parity to decide whether `active` is genuinely closed later in this paragraph.
      local balanced = (active.delim == "single" and total_single_even)
        or (active.delim == "double" and total_double_even)

      if not balanced then
        -- Unclosed formula! Clamp at cursor in Insert mode, or end of current line in Normal mode.
        local end_c = clamp_col
        if mode == "n" then
          local cur_code = strip_comment_with_pos(lines[cursor_row] or "")
          end_c = #cur_code
        end
        return {
          kind = active.kind,
          env_name = nil,
          env_arg = nil,
          closed = false,
          display_style = active.display_style,
          open_row = active.open_row,
          open_col = active.open_col,
          content_start_row = active.open_row,
          content_start_col = active.after_col,
          close_row = cursor_row,
          close_col = end_c,
          raw_tex = extract_clean_range(lines, active.open_row, active.after_col, cursor_row, end_c),
        }
      end

      -- Paragraph delimiters are balanced: advance through remaining tokens to locate the matching closer.
      if tok.type == "lbrace" then
        brace_depth = brace_depth + 1
      elseif tok.type == "rbrace" then
        if brace_depth > 0 then
          brace_depth = brace_depth - 1
          if brace_depth == 0 then
            inner_dollar = false
          end
        end
      elseif tok.type == active.delim then
        if brace_depth > 0 and active.delim == "single" then
          inner_dollar = not inner_dollar
        else
          return {
            kind = active.kind,
            env_name = nil,
            env_arg = nil,
            closed = true,
            display_style = active.display_style,
            open_row = active.open_row,
            open_col = active.open_col,
            content_start_row = active.open_row,
            content_start_col = active.after_col,
            close_row = tok.row,
            close_col = tok.col,
            raw_tex = extract_clean_range(lines, active.open_row, active.after_col, tok.row, tok.col),
          }
        end
      end
    end
  end

  if not active then
    return nil
  end

  -- Reached end of paragraph while `active` is still open -> unclosed!
  local end_c = clamp_col
  if mode == "n" then
    local cur_code = strip_comment_with_pos(lines[cursor_row] or "")
    end_c = #cur_code
  end

  return {
    kind = active.kind,
    env_name = nil,
    env_arg = nil,
    closed = false,
    display_style = active.display_style,
    open_row = active.open_row,
    open_col = active.open_col,
    content_start_row = active.open_row,
    content_start_col = active.after_col,
    close_row = cursor_row,
    close_col = end_c,
    raw_tex = extract_clean_range(lines, active.open_row, active.after_col, cursor_row, end_c),
  }
end

---Detect the active LaTeX math span enclosing `(cursor_row, cursor_col)`, even when unclosed.
---@param lines string[] 1-indexed buffer lines.
---@param cursor_row integer 1-indexed cursor row.
---@param cursor_col integer 0-indexed cursor byte column.
---@param opts NuxifierMathScanOpts | nil
---@return NuxifierMathSpan | nil
function M.find_math_at_cursor(lines, cursor_row, cursor_col, opts)
  if type(lines) ~= "table" or #lines == 0 then
    return nil
  end
  if type(cursor_row) ~= "number" or type(cursor_col) ~= "number" then
    return nil
  end

  local resolved_opts = opts or {}
  local mode = (resolved_opts.mode == "n") and "n" or "i"
  local row = math.floor(cursor_row)
  if row < 1 or row > #lines then
    return nil
  end

  local raw_line = (lines[row] or ""):gsub("\r$", "")
  local col = math.max(0, math.min(math.floor(cursor_col), #raw_line))

  local body_start, body_end, verbatim_ranges
  if type(resolved_opts.doc_structure) == "table" then
    body_start = resolved_opts.doc_structure.body_start
    body_end = resolved_opts.doc_structure.body_end
    verbatim_ranges = resolved_opts.doc_structure.verbatim_ranges or {}
  else
    body_start, body_end, verbatim_ranges = analyze_document_structure(lines)
  end
  if not body_start or not body_end or row < body_start or row > body_end then
    return nil
  end
  if is_row_in_verbatim(verbatim_ranges, row) then
    return nil
  end

  -- Check if cursor lies inside a `%` comment or `\verb|...|` span on `cursor_row`.
  local code_line, comment_byte = strip_comment_with_pos(raw_line)
  if comment_byte then
    -- comment_byte is 1-indexed; in Insert mode col >= comment_byte means cursor is after `%`.
    if mode == "i" and col >= comment_byte then
      return nil
    elseif mode == "n" and (col + 1) >= comment_byte then
      return nil
    end
  end

  local _, verb_spans = mask_verb_spans(code_line)
  local probe_byte = (mode == "i") and col or (col + 1)
  for _, sp in ipairs(verb_spans) do
    if mode == "i" then
      if col >= sp.s and col <= sp.e then
        return nil
      end
    else
      if probe_byte >= sp.s and probe_byte <= sp.e then
        return nil
      end
    end
  end

  local eff_col = (mode == "i") and col or math.min(#code_line, col + 1)

  -- 1. Check asymmetric outer math environments (`\begin{align}`, `\[`, `\(`, etc.).
  local block_span = scan_asymmetric_blocks(
    lines,
    row,
    eff_col,
    col,
    body_start,
    body_end,
    verbatim_ranges,
    resolved_opts
  )
  if block_span then
    return block_span
  end

  -- 2. Check paragraph-scoped `$ ... $` and `$$ ... $$` math.
  return scan_dollar_paragraph(lines, row, col, mode, body_start, body_end, verbatim_ranges)
end

return M
