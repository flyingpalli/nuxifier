---Stack-based incomplete TeX formula repairer and horizontal-box wrapper.
---Repairs unclosed braces, scripts, \left delimiters, macro slots, and inner math environments.

---@class NuxifierSanitizeOpts
---@field placeholder "box" | "empty" | nil Default "box" (\nuxph gray square).
---@field macro_arities table<string, integer> | nil Custom command mandatory-arg counts from preamble.
---@field force_displaystyle boolean | nil Render inline math in \displaystyle (default true).

---@class NuxifierPreparedFormula
---@field is_empty boolean True when the span has no non-whitespace math content yet.
---@field sanitized_body string Repaired math interior string.
---@field tex_expr string Self-contained horizontal-mode TeX expression ready for \hbox{...}.
---@field fallback_tex_expr string | nil Retry expression with trailing half-typed \macro replaced by placeholder.
---@field requires_pdf boolean True when expression requires pdf_oneshot (e.g. tikzcd).

local M = {}

---TeX preamble definition for `\nuxph` (scales in math scripts via \square/\Box, safe in \text mode).
M.PLACEHOLDER_TEX_DEF = table.concat({
  "\\makeatletter",
  "\\@ifundefined{square}{\\@ifundefined{Box}{\\def\\nux@phbox{\\fboxsep=0.5pt\\fbox{\\rule{0pt}{0.42em}\\kern0.38em}}}{\\let\\nux@phbox\\Box}}{\\let\\nux@phbox\\square}",
  "\\providecommand{\\nuxph}{{\\color[rgb]{0.55,0.56,0.64}\\ifmmode\\nux@phbox\\else\\fboxsep=0.5pt\\fbox{\\rule{0pt}{0.42em}\\kern0.38em}\\fi}}",
  "\\makeatother",
}, "\n")

---@type table<string, integer>
local BUILTIN_ARITIES = {
  -- 2 mandatory arguments
  frac = 2,
  dfrac = 2,
  tfrac = 2,
  cfrac = 2,
  binom = 2,
  dbinom = 2,
  tbinom = 2,
  overset = 2,
  underset = 2,
  stackrel = 2,
  textcolor = 2,
  -- 1 mandatory argument
  sqrt = 1,
  xrightarrow = 1,
  xleftarrow = 1,
  xleftrightarrow = 1,
  xRightarrow = 1,
  xLeftarrow = 1,
  hat = 1,
  widehat = 1,
  check = 1,
  tilde = 1,
  widetilde = 1,
  acute = 1,
  grave = 1,
  dot = 1,
  ddot = 1,
  dddot = 1,
  breve = 1,
  bar = 1,
  overline = 1,
  underline = 1,
  vec = 1,
  overrightarrow = 1,
  overleftarrow = 1,
  overbrace = 1,
  underbrace = 1,
  mathbb = 1,
  mathcal = 1,
  mathscr = 1,
  mathfrak = 1,
  mathrm = 1,
  mathbf = 1,
  mathsf = 1,
  mathtt = 1,
  mathit = 1,
  boldsymbol = 1,
  bm = 1,
  text = 1,
  textrm = 1,
  textbf = 1,
  textit = 1,
  texttt = 1,
  textsf = 1,
  emph = 1,
  mbox = 1,
  hbox = 1,
  operatorname = 1,
  phantom = 1,
  hphantom = 1,
  vphantom = 1,
  cancel = 1,
  bcancel = 1,
  xcancel = 1,
  boxed = 1,
}

---@type table<string, boolean>
local OPT_ARG_MACROS = {
  sqrt = true,
  xrightarrow = true,
  xleftarrow = true,
  xleftrightarrow = true,
  xRightarrow = true,
  xLeftarrow = true,
}

---@type table<string, boolean>
local BIG_DELIM_MACROS = {
  big = true,
  Big = true,
  bigg = true,
  Bigg = true,
  bigl = true,
  Bigl = true,
  biggl = true,
  Biggl = true,
  bigr = true,
  Bigr = true,
  biggr = true,
  Biggr = true,
  bigm = true,
  Bigm = true,
  biggm = true,
  Biggm = true,
  middle = true,
}

---@type table<string, boolean>
local ENV_NEEDS_COLSPEC = {
  array = true,
  subarray = true,
}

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

---Scan preamble lines for user `\newcommand` / `\DeclarePairedDelimiter` mandatory arities.
---@param preamble_lines string[] | nil
---@return table<string, integer>
function M.extract_macro_arities(preamble_lines)
  local arities = {}
  if type(preamble_lines) ~= "table" then
    return arities
  end

  for _, raw in ipairs(preamble_lines) do
    local line = (raw or ""):gsub("\r$", "")
    -- Strip comment
    local i = 1
    while i <= #line do
      local pct = line:find("%", i, true)
      if not pct then
        break
      end
      if not is_escaped_backslash(line, pct) then
        line = line:sub(1, pct - 1)
        break
      end
      i = pct + 1
    end

    -- Match \newcommand{\foo}[N] or \newcommand{\foo}[N][default]
    for def_cmd, rest in line:gmatch("\\([%a]+)%*?%s*(%b{}.*)") do
      if
        def_cmd == "newcommand"
        or def_cmd == "renewcommand"
        or def_cmd == "providecommand"
        or def_cmd == "DeclareRobustCommand"
      then
        local name_grp = rest:match("^(%b{})")
        if name_grp then
          local macro_name = name_grp:sub(2, -2):match("^%s*\\([%a]+)%s*$")
          if macro_name then
            local after_name = rest:sub(#name_grp + 1)
            local total_str, after_cnt = after_name:match("^%s*%[(%d+)%](.*)$")
            if total_str then
              local total = tonumber(total_str) or 0
              local has_opt_default = after_cnt:match("^%s*%b[]") ~= nil
              local mandatory = math.max(0, total - (has_opt_default and 1 or 0))
              if mandatory > 0 then
                arities[macro_name] = mandatory
              end
            end
          end
        end
      elseif def_cmd == "DeclarePairedDelimiter" or def_cmd == "DeclarePairedDelimiterX" then
        local name_grp = rest:match("^(%b{})")
        if name_grp then
          local macro_name = name_grp:sub(2, -2):match("^%s*\\([%a]+)%s*$")
          if macro_name then
            arities[macro_name] = 1
          end
        end
      end
    end
  end

  return arities
end

---Strip `\label{...}` (including an unfinished trailing `\label{...` at EOF) and trailing bare `\`.
---@param text string
---@return string
local function clean_labels_and_tail_backslash(text)
  local out = {}
  local pos = 1
  local len = #text
  while pos <= len do
    local s, e = text:find("\\label%f[%A]", pos)
    if not s then
      table.insert(out, text:sub(pos))
      break
    end
    if is_escaped_backslash(text, s) then
      table.insert(out, text:sub(pos, e))
      pos = e + 1
    else
      if s > pos then
        table.insert(out, text:sub(pos, s - 1))
      end
      local p = e + 1
      while p <= len and text:sub(p, p):match("%s") do
        p = p + 1
      end
      if p <= len and text:sub(p, p) == "{" then
        local _, close_idx = text:find("%b{}", p)
        if close_idx then
          pos = close_idx + 1
        else
          -- Unclosed \label{... right at cursor -> strip to EOF.
          pos = len + 1
        end
      else
        pos = p
      end
    end
  end

  local res = table.concat(out)

  -- Trim unfinished `\begin{pma`, `\begin`, `\end{pma`, or `\end` right at the tail of `res`.
  res = res:gsub("\\begin%s*{[^}]*$", "")
  res = res:gsub("\\end%s*{[^}]*$", "")
  res = res:gsub("\\begin%s*$", "")
  res = res:gsub("\\end%s*$", "")

  -- If `res` ends with an odd number of backslashes (bare `\`), drop the final `\`.
  local bs = 0
  local j = #res
  while j >= 1 and res:byte(j) == 92 do
    bs = bs + 1
    j = j - 1
  end
  if (bs % 2) == 1 then
    res = res:sub(1, -2)
  end

  return res
end

---Repair an incomplete TeX math body string into balanced, compilable TeX.
---@param raw_body string
---@param opts NuxifierSanitizeOpts | nil
---@return string repaired
function M.sanitize_body(raw_body, opts)
  if type(raw_body) ~= "string" then
    return ""
  end

  local resolved_opts = opts or {}
  local ph = (resolved_opts.placeholder == "empty") and "{}" or "{\\nuxph}"
  local custom_arities = resolved_opts.macro_arities or {}

  local src = clean_labels_and_tail_backslash(raw_body)
  if vim.trim(src) == "" then
    return ""
  end

  local out = {}
  ---@type table[]
  local stack = {}

  -- Current level pending expectations:
  local pending_script = false
  local pending_args = 0
  local pending_opt_ok = false
  ---@type "left" | "right" | "big" | nil
  local pending_delim = nil
  local pending_colspec = false

  local function resolve_arity(cmd)
    if custom_arities[cmd] ~= nil then
      return custom_arities[cmd]
    end
    return BUILTIN_ARITIES[cmd] or 0
  end

  ---Flush any unfulfilled expectation right before a boundary (`}`, `\right`, `\end`, `&`, `\\`, or EOF).
  local function flush_pending_before_boundary()
    if pending_delim then
      table.insert(out, ".")
      if pending_delim == "left" then
        table.insert(stack, { kind = "left" })
      end
      pending_delim = nil
    end
    if pending_colspec then
      table.insert(out, "{c}")
      pending_colspec = false
    end
    if pending_args > 0 then
      for _ = 1, pending_args do
        table.insert(out, ph)
      end
      pending_args = 0
      pending_opt_ok = false
    end
    if pending_script then
      table.insert(out, ph)
      pending_script = false
    end
  end

  ---Mark arrival of a single atom (letter, digit, symbol, or closed group) that satisfies a pending script or macro arg.
  local function consume_single_atom()
    if pending_script then
      pending_script = false
    elseif pending_args > 0 then
      pending_args = pending_args - 1
      pending_opt_ok = false
    end
  end

  ---Pop any open `"left"`, `"opt_bracket"`, or `"brace"` frames opened within the current alignment cell
  ---(stopping at the innermost enclosing `"env"` frame, if any) before `&` or `\\`.
  local function close_cell_frames_before_tab_or_cr()
    while #stack > 0 and stack[#stack].kind ~= "env" do
      local top = table.remove(stack)
      if top.kind == "left" then
        table.insert(out, "\\right.")
      elseif top.kind == "opt_bracket" then
        table.insert(out, "]")
        for _ = 1, (top.remaining_args or 0) do
          table.insert(out, ph)
        end
      elseif top.kind == "brace" then
        table.insert(out, "}")
        for _ = 1, (top.remaining_after or 0) do
          table.insert(out, ph)
        end
      end
    end
  end

  ---Pop any open `"left"` frames above the top `"brace"` or `"env"` frame on the stack.
  local function close_unmatched_lefts_in_current_scope()
    while #stack > 0 and stack[#stack].kind == "left" do
      table.remove(stack)
      table.insert(out, "\\right.")
    end
  end

  local i = 1
  local len = #src

  while i <= len do
    local ch = src:sub(i, i)

    if ch:match("%s") then
      table.insert(out, ch)
      i = i + 1
    elseif ch == "\\" then
      -- Control sequence or control symbol
      if i == len then
        -- Trailing bare backslash (already stripped, safety guard)
        i = i + 1
      else
        local cs, ce = src:find("^\\[%a]+", i)
        if cs then
          local cmd = src:sub(cs + 1, ce)
          local next_pos = ce + 1

          -- Handle `operatorname*`
          if cmd == "operatorname" and next_pos <= len and src:sub(next_pos, next_pos) == "*" then
            next_pos = next_pos + 1
          end

          if pending_delim then
            -- A symbol macro like `\langle`, `\lvert`, `\lVert` acts as the delimiter!
            local dkind = pending_delim
            pending_delim = nil
            if dkind == "left" then
              table.insert(out, src:sub(cs, next_pos - 1))
              table.insert(stack, { kind = "left" })
            elseif dkind == "right" then
              -- Pop matching `"left"` in current scope if present; if none, prepend `\left.`!
              local found_left = false
              for s = #stack, 1, -1 do
                if stack[s].kind == "left" then
                  table.remove(stack, s)
                  found_left = true
                  break
                elseif stack[s].kind == "brace" or stack[s].kind == "env" then
                  break
                end
              end
              if not found_left then
                table.insert(out, 1, "\\left.")
              end
              table.insert(out, src:sub(cs, next_pos - 1))
            else
              table.insert(out, src:sub(cs, next_pos - 1))
            end
            consume_single_atom()
            i = next_pos
          elseif cmd == "begin" then
            flush_pending_before_boundary()
            local p = next_pos
            while p <= len and src:sub(p, p):match("%s") do
              p = p + 1
            end
            if p <= len and src:sub(p, p) == "{" then
              local _, close_env = src:find("%b{}", p)
              if close_env then
                local env_name = vim.trim(src:sub(p + 1, close_env - 1))
                table.insert(out, src:sub(cs, close_env))
                table.insert(stack, { kind = "env", name = env_name })
                if ENV_NEEDS_COLSPEC[env_name] then
                  pending_colspec = true
                end
                i = close_env + 1
              else
                -- Incomplete \begin{... -> drop
                i = len + 1
              end
            else
              i = next_pos
            end
          elseif cmd == "end" then
            flush_pending_before_boundary()
            local p = next_pos
            while p <= len and src:sub(p, p):match("%s") do
              p = p + 1
            end
            if p <= len and src:sub(p, p) == "{" then
              local _, close_env = src:find("%b{}", p)
              if close_env then
                local env_name = vim.trim(src:sub(p + 1, close_env - 1))
                -- Close any open braces or \left inside this env before emitting \end{env}
                for s = #stack, 1, -1 do
                  if stack[s].kind == "env" and stack[s].name == env_name then
                    while #stack > s do
                      local top = table.remove(stack)
                      if top.kind == "left" then
                        table.insert(out, "\\right.")
                      elseif top.kind == "opt_bracket" then
                        table.insert(out, "]")
                        for _ = 1, (top.remaining_args or 0) do
                          table.insert(out, ph)
                        end
                      elseif top.kind == "brace" then
                        table.insert(out, "}")
                        for _ = 1, (top.remaining_after or 0) do
                          table.insert(out, ph)
                        end
                      elseif top.kind == "env" then
                        table.insert(out, "\\end{" .. top.name .. "}")
                      end
                    end
                    table.remove(stack, s)
                    break
                  end
                end
                table.insert(out, src:sub(cs, close_env))
                i = close_env + 1
              else
                i = len + 1
              end
            else
              i = next_pos
            end
          elseif cmd == "left" then
            -- Note: `e^{\left( x \right)}` or `\frac{\left( x \right)}{2}` can follow a script or macro.
            -- Save outer expectation on a virtual frame? Even simpler: `\left...\right` forms a single math atom,
            -- so satisfy pending_script only if wrapped in braces; outside braces `x_\left(` is invalid TeX anyway,
            -- so flush pending_script first!
            if pending_script then
              table.insert(out, ph)
              pending_script = false
            end
            table.insert(out, "\\left")
            pending_delim = "left"
            i = next_pos
          elseif cmd == "right" then
            flush_pending_before_boundary()
            table.insert(out, "\\right")
            pending_delim = "right"
            i = next_pos
          elseif BIG_DELIM_MACROS[cmd] then
            if pending_script then
              table.insert(out, ph)
              pending_script = false
            end
            table.insert(out, src:sub(cs, next_pos - 1))
            pending_delim = "big"
            i = next_pos
          else
            local arity = resolve_arity(cmd)
            table.insert(out, src:sub(cs, next_pos - 1))
            if arity > 0 then
              -- Wait: if this macro itself is the unbraced argument of an outer script/macro (e.g. `x_\mathrm{a}` or `\hat\mathcal{F}`),
              -- consuming the single atom on the outer macro happens when THIS macro finishes! Setting pending_script = false
              -- and letting TeX attach `x_\mathrm{a}` works directly because `\mathrm{a}` is a single math atom!
              pending_script = false
              if pending_args > 0 then
                -- e.g. `\hat\alpha` vs `\frac\alpha\beta` -> if `arity > 0`, e.g. `\hat\mathbf{x}`, outer 1-arg is satisfied by inner!
                pending_args = math.max(0, pending_args - 1)
              end
              pending_args = pending_args + arity
              pending_opt_ok = OPT_ARG_MACROS[cmd] == true
            else
              consume_single_atom()
            end
            i = next_pos
          end
        else
          -- Control symbol: `\\`, `\{`, `\}`, `\|`, `\,`, `\;`, `\:`, `\!`, `\$`, `\%`, etc.
          local sym = src:sub(i + 1, i + 1)
          if sym == "\\" then
            -- Row separator `\\` inside matrix / aligned!
            flush_pending_before_boundary()
            close_cell_frames_before_tab_or_cr()
            table.insert(out, "\\\\")
            -- Skip optional `\\[4pt]` spacing argument without confusing `[`
            local p = i + 2
            while p <= len and src:sub(p, p):match("%s") do
              p = p + 1
            end
            if p <= len and src:sub(p, p) == "[" then
              local _, close_opt = src:find("%b[]", p)
              if close_opt then
                table.insert(out, src:sub(i + 2, close_opt))
                i = close_opt + 1
              else
                -- Unclosed `\\[4pt` -> close `]`!
                table.insert(out, src:sub(i + 2, len) .. "]")
                i = len + 1
              end
            else
              i = i + 2
            end
          elseif pending_delim and (sym == "{" or sym == "}" or sym == "|") then
            local dkind = pending_delim
            pending_delim = nil
            if dkind == "left" then
              table.insert(out, "\\" .. sym)
              table.insert(stack, { kind = "left" })
            elseif dkind == "right" then
              local found_left = false
              for s = #stack, 1, -1 do
                if stack[s].kind == "left" then
                  table.remove(stack, s)
                  found_left = true
                  break
                elseif stack[s].kind == "brace" or stack[s].kind == "env" then
                  break
                end
              end
              if not found_left then
                table.insert(out, 1, "\\left.")
              end
              table.insert(out, "\\" .. sym)
            else
              table.insert(out, "\\" .. sym)
            end
            consume_single_atom()
            i = i + 2
          else
            table.insert(out, "\\" .. sym)
            if sym == "{" or sym == "}" or sym == "|" or sym == "$" or sym == "%" or sym == "#" or sym == "&" then
              consume_single_atom()
            end
            i = i + 2
          end
        end
      end
    elseif pending_delim then
      -- Single-character delimiter like `(`, `)`, `[`, `]`, `|`, `/`, `.`, `<`, `>`
      local dkind = pending_delim
      pending_delim = nil
      if ch == "{" or ch == "}" then
        -- Unescaped `{` after `\left` is invalid TeX (`\left{` instead of `\left\{`); repair to `\.` + keep `{`!
        table.insert(out, ".")
        if dkind == "left" then
          table.insert(stack, { kind = "left" })
        end
        -- Do NOT advance `i` so `{` or `}` is processed on next iteration!
      else
        if dkind == "left" then
          table.insert(out, ch)
          table.insert(stack, { kind = "left" })
        elseif dkind == "right" then
          local found_left = false
          for s = #stack, 1, -1 do
            if stack[s].kind == "left" then
              table.remove(stack, s)
              found_left = true
              break
            elseif stack[s].kind == "brace" or stack[s].kind == "env" then
              break
            end
          end
          if not found_left then
            table.insert(out, 1, "\\left.")
          end
          table.insert(out, ch)
        else
          table.insert(out, ch)
        end
        consume_single_atom()
        i = i + 1
      end
    elseif ch == "[" and pending_opt_ok and pending_args > 0 then
      table.insert(out, "[")
      table.insert(stack, {
        kind = "opt_bracket",
        remaining_args = pending_args,
      })
      pending_args = 0
      pending_opt_ok = false
      i = i + 1
    elseif ch == "]" and #stack > 0 and stack[#stack].kind == "opt_bracket" then
      local top = table.remove(stack)
      table.insert(out, "]")
      pending_args = top.remaining_args or 0
      pending_opt_ok = false
      i = i + 1
    elseif ch == "{" then
      local rem_after = 0
      if pending_colspec then
        pending_colspec = false
      elseif pending_script then
        pending_script = false
      elseif pending_args > 0 then
        rem_after = pending_args - 1
        pending_args = 0
        pending_opt_ok = false
      end
      table.insert(out, "{")
      table.insert(stack, {
        kind = "brace",
        remaining_after = rem_after,
      })
      i = i + 1
    elseif ch == "}" then
      flush_pending_before_boundary()
      close_unmatched_lefts_in_current_scope()
      if #stack > 0 and stack[#stack].kind == "brace" then
        local top = table.remove(stack)
        table.insert(out, "}")
        if (top.remaining_after or 0) > 0 then
          pending_args = top.remaining_after
          pending_opt_ok = false
        end
      else
        -- Stray unmatched `}`: drop it so TeX never aborts with `! Extra }, or forgotten $`!
      end
      i = i + 1
    elseif ch == "&" then
      flush_pending_before_boundary()
      close_cell_frames_before_tab_or_cr()
      table.insert(out, "&")
      i = i + 1
    elseif ch == "_" or ch == "^" then
      if pending_delim then
        table.insert(out, ".")
        if pending_delim == "left" then
          table.insert(stack, { kind = "left" })
        end
        pending_delim = nil
      end
      if pending_script then
        -- e.g. `x_^2` -> fill missing `_` slot before `^`!
        table.insert(out, ph)
      end
      if pending_args > 0 then
        for _ = 1, pending_args do
          table.insert(out, ph)
        end
        pending_args = 0
        pending_opt_ok = false
      end
      table.insert(out, ch)
      pending_script = true
      i = i + 1
    else
      if pending_colspec then
        table.insert(out, "{c}")
        pending_colspec = false
      end
      table.insert(out, ch)
      consume_single_atom()
      i = i + 1
    end
  end

  -- EOF cleanup: fulfill any trailing expectation, then pop stack in exact LIFO order.
  flush_pending_before_boundary()

  while #stack > 0 do
    local top = table.remove(stack)
    if top.kind == "left" then
      table.insert(out, "\\right.")
    elseif top.kind == "opt_bracket" then
      table.insert(out, "]")
      for _ = 1, (top.remaining_args or 0) do
        table.insert(out, ph)
      end
    elseif top.kind == "brace" then
      table.insert(out, "}")
      for _ = 1, (top.remaining_after or 0) do
        table.insert(out, ph)
      end
    elseif top.kind == "env" then
      table.insert(out, "\n\\end{" .. top.name .. "}")
    end
  end

  return table.concat(out)
end

---Replace a trailing half-typed control word `\[a-zA-Z]+` at the very end of `raw_body` with a placeholder
---for fast second-attempt fallback when the user is mid-typing an unknown macro like `\vareps`.
---@param raw_body string
---@param opts NuxifierSanitizeOpts | nil
---@return string | nil stripped_raw
function M.replace_trailing_macro(raw_body, opts)
  if type(raw_body) ~= "string" then
    return nil
  end
  local s, e = raw_body:find("\\[%a]+$")
  if not s or is_escaped_backslash(raw_body, s) then
    return nil
  end
  local cmd = raw_body:sub(s + 1, e)
  if cmd == "nuxph" then
    return nil
  end
  local resolved_opts = opts or {}
  local ph = (resolved_opts.placeholder == "empty") and "{}" or "{\\nuxph}"
  local prefix = raw_body:sub(1, s - 1)
  return prefix .. ph
end

---Wrap a sanitized body according to `span` into a horizontal-box TeX expression.
---@param span NuxifierMathSpan
---@param body string
---@param force_displaystyle boolean
---@return string tex_expr
---@return boolean requires_pdf
local function wrap_span_body(span, body, force_displaystyle)
  if span.kind == "env" then
    local env = span.env_name or ""
    if env == "tikzcd" then
      return "$\\begin{tikzcd}\n" .. body .. "\n\\end{tikzcd}$", true
    elseif env == "align" or env == "align*" or env == "flalign" or env == "flalign*" then
      return "$\\displaystyle \\begin{aligned}\n" .. body .. "\n\\end{aligned}$", false
    elseif env == "empheq" then
      local inner = span.env_arg or "align"
      if inner:find("^gather") then
        return "$\\displaystyle \\begin{gathered}\n" .. body .. "\n\\end{gathered}$", false
      end
      return "$\\displaystyle \\begin{aligned}\n" .. body .. "\n\\end{aligned}$", false
    elseif env == "alignat" or env == "alignat*" then
      local cols = (span.env_arg and span.env_arg ~= "") and span.env_arg or "1"
      return "$\\displaystyle \\begin{alignedat}{" .. cols .. "}\n" .. body .. "\n\\end{alignedat}$", false
    elseif env == "gather" or env == "gather*" or env == "multline" or env == "multline*" then
      return "$\\displaystyle \\begin{gathered}\n" .. body .. "\n\\end{gathered}$", false
    elseif env == "math" and not force_displaystyle then
      return "$" .. body .. "\n$", false
    else
      return "$\\displaystyle " .. body .. "\n$", false
    end
  end

  local use_ds = span.display_style or force_displaystyle
  if use_ds then
    return "$\\displaystyle " .. body .. "\n$", false
  end
  return "$" .. body .. "\n$", false
end

---Prepare a detected `NuxifierMathSpan` for compilation, producing primary and fallback TeX expressions.
---@param span NuxifierMathSpan
---@param opts NuxifierSanitizeOpts | nil
---@return NuxifierPreparedFormula
function M.prepare(span, opts)
  local resolved_opts = opts or {}
  local force_ds = resolved_opts.force_displaystyle ~= false
  local raw = (type(span) == "table" and type(span.raw_tex) == "string") and span.raw_tex or ""

  local sanitized = M.sanitize_body(raw, resolved_opts)
  if vim.trim(sanitized) == "" then
    return {
      is_empty = true,
      sanitized_body = "",
      tex_expr = "",
      fallback_tex_expr = nil,
      requires_pdf = false,
    }
  end

  local tex_expr, requires_pdf = wrap_span_body(span, sanitized, force_ds)
  if sanitized:find("\\begin%s*{%s*tikzcd%s*}") then
    requires_pdf = true
  end

  local fallback_expr = nil
  local alt_raw = M.replace_trailing_macro(raw, resolved_opts)
  if alt_raw then
    local alt_sanitized = M.sanitize_body(alt_raw, resolved_opts)
    if vim.trim(alt_sanitized) ~= "" and alt_sanitized ~= sanitized then
      fallback_expr = (wrap_span_body(span, alt_sanitized, force_ds))
    end
  end

  return {
    is_empty = false,
    sanitized_body = sanitized,
    tex_expr = tex_expr,
    fallback_tex_expr = fallback_expr,
    requires_pdf = requires_pdf,
  }
end

return M
