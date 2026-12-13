---Optional Texifier-style buffer-local editing shortcuts with VimTeX coexistence guards.
---See DESIGN.md (Public Commands and Optional Keymaps) and TASKS.md (Slice 7).

local config = require("nuxifier.config")

---@class NuxifierShortcutDef
---@field mode string
---@field suffix string | nil
---@field lhs string | nil
---@field use_prefix boolean
---@field category "command" | "format" | "math" | "env"
---@field insert_math_only boolean
---@field desc string
---@field expr boolean | nil

---@class NuxifierAttachedMapping
---@field mode string
---@field lhs string
---@field raw_lhs string
---@field desc string
---@field rhs string | nil
---@field callback function | nil

local M = {}

---@type table<string, integer>
local LOG_LEVEL_RANK = {
  debug = 1,
  info = 2,
  warn = 3,
  error = 4,
}

---Per-buffer registry of mappings created by nuxifier.nvim.
---@type table<integer, table<string, NuxifierAttachedMapping>>
local attached_maps = {}

local shortcuts_augroup = nil

---@return integer
local function ensure_shortcuts_augroup()
  if not shortcuts_augroup then
    shortcuts_augroup = vim.api.nvim_create_augroup("nuxifier_shortcuts", { clear = true })
  end
  return shortcuts_augroup
end

---@type table<string, NuxifierShortcutDef>
local DEFAULT_DEFS = {
  toggle = {
    mode = "n",
    suffix = "t",
    lhs = nil,
    use_prefix = true,
    category = "command",
    insert_math_only = false,
    desc = "Nuxifier: Toggle live compilation",
  },
  full_build = {
    mode = "n",
    suffix = "b",
    lhs = nil,
    use_prefix = true,
    category = "command",
    insert_math_only = false,
    desc = "Nuxifier: Full build",
  },
  rebuild_preamble = {
    mode = "n",
    suffix = "p",
    lhs = nil,
    use_prefix = true,
    category = "command",
    insert_math_only = false,
    desc = "Nuxifier: Rebuild preamble format",
  },
  toggle_partial = {
    mode = "n",
    suffix = "s",
    lhs = nil,
    use_prefix = true,
    category = "command",
    insert_math_only = false,
    desc = "Nuxifier: Toggle partial compilation",
  },
  toggle_math_preview = {
    mode = "n",
    suffix = "m",
    lhs = nil,
    use_prefix = true,
    category = "command",
    insert_math_only = false,
    desc = "Nuxifier: Toggle live math formula preview",
  },
  forward_sync = {
    mode = "n",
    suffix = "v",
    lhs = nil,
    use_prefix = true,
    category = "command",
    insert_math_only = false,
    desc = "Nuxifier: SyncTeX forward sync",
  },
  outline = {
    mode = "n",
    suffix = "o",
    lhs = nil,
    use_prefix = true,
    category = "command",
    insert_math_only = false,
    desc = "Nuxifier: Document outline",
  },
  log = {
    mode = "n",
    suffix = "l",
    lhs = nil,
    use_prefix = true,
    category = "command",
    insert_math_only = false,
    desc = "Nuxifier: Open build log",
  },
  close_env = {
    mode = "n",
    suffix = "e",
    lhs = nil,
    use_prefix = true,
    category = "env",
    insert_math_only = false,
    desc = "Nuxifier: Close innermost LaTeX environment",
  },
  wrap_bold = {
    mode = "x",
    suffix = "fb",
    lhs = nil,
    use_prefix = true,
    category = "format",
    insert_math_only = false,
    desc = "Nuxifier: Wrap selection in \\textbf{}",
  },
  wrap_italic = {
    mode = "x",
    suffix = "fi",
    lhs = nil,
    use_prefix = true,
    category = "format",
    insert_math_only = false,
    desc = "Nuxifier: Wrap selection in \\textit{}",
  },
  wrap_emph = {
    mode = "x",
    suffix = "fe",
    lhs = nil,
    use_prefix = true,
    category = "format",
    insert_math_only = false,
    desc = "Nuxifier: Wrap selection in \\emph{}",
  },
  wrap_math = {
    mode = "x",
    suffix = "fm",
    lhs = nil,
    use_prefix = true,
    category = "math",
    insert_math_only = false,
    desc = "Nuxifier: Wrap selection in inline math $...$",
  },
  insert_frac = {
    mode = "i",
    suffix = nil,
    lhs = "<M-f>",
    use_prefix = false,
    category = "math",
    insert_math_only = true,
    desc = "Nuxifier: Insert \\frac{}{}",
  },
  insert_bold = {
    mode = "i",
    suffix = nil,
    lhs = "<M-b>",
    use_prefix = false,
    category = "format",
    insert_math_only = true,
    desc = "Nuxifier: Insert \\textbf{}",
  },
  insert_italic = {
    mode = "i",
    suffix = nil,
    lhs = "<M-i>",
    use_prefix = false,
    category = "format",
    insert_math_only = true,
    desc = "Nuxifier: Insert \\textit{}",
  },
  insert_emph = {
    mode = "i",
    suffix = nil,
    lhs = "<M-e>",
    use_prefix = false,
    category = "format",
    insert_math_only = true,
    desc = "Nuxifier: Insert \\emph{}",
  },
  insert_inline_math = {
    mode = "i",
    suffix = nil,
    lhs = "<M-m>",
    use_prefix = false,
    category = "math",
    insert_math_only = true,
    desc = "Nuxifier: Insert inline math $$",
  },
  insert_display_math = {
    mode = "i",
    suffix = nil,
    lhs = "<M-d>",
    use_prefix = false,
    category = "math",
    insert_math_only = true,
    desc = "Nuxifier: Insert display math \\[\\]",
  },
  insert_close_env = {
    mode = "i",
    suffix = nil,
    lhs = "<M-]>",
    use_prefix = false,
    category = "env",
    insert_math_only = true,
    desc = "Nuxifier: Insert closing \\end{env}",
    expr = true,
  },
}

---Ordered list of shortcut keys for deterministic attachment.
---@type string[]
local ORDERED_KEYS = {
  "toggle",
  "full_build",
  "rebuild_preamble",
  "toggle_partial",
  "toggle_math_preview",
  "forward_sync",
  "outline",
  "log",
  "close_env",
  "wrap_bold",
  "wrap_italic",
  "wrap_emph",
  "wrap_math",
  "insert_frac",
  "insert_bold",
  "insert_italic",
  "insert_emph",
  "insert_inline_math",
  "insert_display_math",
  "insert_close_env",
}

---@param cfg NuxifierConfig | nil
---@param msg string
local function log_debug(cfg, msg)
  local level = (cfg and cfg.log_level) or "warn"
  if (LOG_LEVEL_RANK[level] or 3) <= LOG_LEVEL_RANK.debug then
    vim.notify("nuxifier.shortcuts: " .. msg, vim.log.levels.DEBUG)
  end
end

---@param mode string
---@param lhs string
---@return string
local function map_key(mode, lhs)
  return mode .. "\0" .. lhs
end

---Strip unescaped TeX comments from a single line.
---@param line string
---@return string
function M.strip_tex_comment(line)
  local i = 1
  local len = #line
  while i <= len do
    local ch = line:sub(i, i)
    if ch == "\\" then
      i = i + 2
    elseif ch == "%" then
      return line:sub(1, i - 1)
    else
      i = i + 1
    end
  end
  return line
end

---Find the innermost unclosed `\begin{env}` at or before `(cursor_line, cursor_col)`.
---@param lines string[]
---@param cursor_line integer 1-indexed line number
---@param cursor_col integer | nil Optional 0-indexed byte column on cursor_line
---@return string | nil env_name
---@return integer | nil open_line
function M.find_unclosed_env(lines, cursor_line, cursor_col)
  if type(lines) ~= "table" or #lines == 0 then
    return nil, nil
  end
  local last_line = math.min(#lines, math.max(1, tonumber(cursor_line) or #lines))
  ---@type { name: string, line: integer }[]
  local stack = {}

  for lnum = 1, last_line do
    local raw = lines[lnum] or ""
    if lnum == last_line and cursor_col ~= nil and cursor_col >= 0 then
      raw = raw:sub(1, cursor_col)
    end
    local clean = M.strip_tex_comment(raw)

    local pos = 1
    while pos <= #clean do
      local b_s, b_e, b_env = clean:find("\\begin%s*{([^}]+)}", pos)
      local e_s, e_e, e_env = clean:find("\\end%s*{([^}]+)}", pos)
      if not b_s and not e_s then
        break
      end
      if b_s and (not e_s or b_s < e_s) then
        local name = vim.trim(b_env or "")
        if name ~= "" then
          table.insert(stack, { name = name, line = lnum })
        end
        pos = b_e + 1
      else
        local name = vim.trim(e_env or "")
        if name ~= "" then
          for idx = #stack, 1, -1 do
            if stack[idx].name == name then
              table.remove(stack, idx)
              break
            end
          end
        end
        pos = e_e + 1
      end
    end
  end

  local top = stack[#stack]
  if not top then
    return nil, nil
  end
  return top.name, top.line
end

---Wrap a 0-indexed buffer range `[start_row, start_col) .. [end_row, end_col)` with `prefix` and `suffix`.
---@param bufnr integer
---@param start_row integer 0-indexed row
---@param start_col integer 0-indexed byte col
---@param end_row integer 0-indexed row
---@param end_col integer 0-indexed exclusive byte col
---@param prefix string
---@param suffix string
---@return boolean ok
function M.wrap_range(bufnr, start_row, start_col, end_row, end_col, prefix, suffix)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  local text = vim.api.nvim_buf_get_text(bufnr, start_row, start_col, end_row, end_col, {})
  if #text == 0 then
    return false
  end
  text[1] = prefix .. text[1]
  text[#text] = text[#text] .. suffix
  vim.api.nvim_buf_set_text(bufnr, start_row, start_col, end_row, end_col, text)
  return true
end

---Wrap the current visual selection in `prefix` and `suffix`.
---@param prefix string
---@param suffix string
---@return boolean ok
function M.wrap_visual_selection(prefix, suffix)
  local bufnr = vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end

  local vmode = vim.fn.mode()
  local p1 = vim.fn.getpos("v")
  local p2 = vim.fn.getpos(".")
  local srow, scol = p1[2], p1[3]
  local erow, ecol = p2[2], p2[3]

  if srow > erow or (srow == erow and scol > ecol) then
    srow, erow = erow, srow
    scol, ecol = ecol, scol
  end

  local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
  vim.api.nvim_feedkeys(esc, "nx", false)

  local lines = vim.api.nvim_buf_get_lines(bufnr, srow - 1, erow, false)
  if #lines == 0 then
    return false
  end

  if vmode == "V" then
    local first_line = lines[1] or ""
    local indent = first_line:match("^(%s*)") or ""
    local start_col = #indent
    local end_col = #(lines[#lines] or "")
    return M.wrap_range(bufnr, srow - 1, start_col, erow - 1, end_col, prefix, suffix)
  end

  local first_line = lines[1] or ""
  local last_line = lines[#lines] or ""
  local start_col = math.max(0, math.min(scol - 1, #first_line))

  local end_idx0 = math.max(0, ecol - 1)
  local end_col = math.min(#last_line, end_idx0 + 1)
  if end_idx0 < #last_line then
    local ok_utf, char_end = pcall(vim.str_utf_end, last_line, end_idx0 + 1)
    if ok_utf and type(char_end) == "number" then
      end_col = math.min(#last_line, end_idx0 + 1 + char_end)
    end
  end

  return M.wrap_range(bufnr, srow - 1, start_col, erow - 1, end_col, prefix, suffix)
end

---Insert `\end{<env>}` below the current cursor line for the innermost open environment.
---@param bufnr integer | nil
---@return string | nil closed_env
function M.close_environment(bufnr)
  local target_buf = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  if not vim.api.nvim_buf_is_valid(target_buf) then
    return nil
  end

  local row = 1
  local win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_buf(win) == target_buf then
    row = vim.api.nvim_win_get_cursor(win)[1]
  else
    row = vim.api.nvim_buf_line_count(target_buf)
  end

  local lines = vim.api.nvim_buf_get_lines(target_buf, 0, row, false)
  local env, open_line = M.find_unclosed_env(lines, row)
  if not env then
    return nil
  end

  local indent = ""
  if open_line and lines[open_line] then
    indent = lines[open_line]:match("^(%s*)") or ""
  end

  vim.api.nvim_buf_set_lines(target_buf, row, row, false, { indent .. "\\end{" .. env .. "}" })
  if vim.api.nvim_win_get_buf(win) == target_buf then
    pcall(vim.api.nvim_win_set_cursor, win, { row + 1, #indent })
  end
  return env
end

---Resolve the RHS (function or string) for a given shortcut key.
---@param key string
---@return string | function | nil
local function resolve_rhs(key)
  if key == "toggle" then
    return function()
      require("nuxifier").toggle()
    end
  elseif key == "full_build" then
    return function()
      require("nuxifier").full_build()
    end
  elseif key == "rebuild_preamble" then
    return function()
      require("nuxifier").rebuild_preamble()
    end
  elseif key == "toggle_partial" then
    return function()
      require("nuxifier").toggle_partial()
    end
  elseif key == "toggle_math_preview" then
    return function()
      require("nuxifier").math_preview_toggle()
    end
  elseif key == "forward_sync" then
    return function()
      require("nuxifier").forward_sync()
    end
  elseif key == "outline" then
    return function()
      require("nuxifier").outline()
    end
  elseif key == "log" then
    return function()
      require("nuxifier").open_log()
    end
  elseif key == "close_env" then
    return function()
      M.close_environment(0)
    end
  elseif key == "wrap_bold" then
    return function()
      M.wrap_visual_selection("\\textbf{", "}")
    end
  elseif key == "wrap_italic" then
    return function()
      M.wrap_visual_selection("\\textit{", "}")
    end
  elseif key == "wrap_emph" then
    return function()
      M.wrap_visual_selection("\\emph{", "}")
    end
  elseif key == "wrap_math" then
    return function()
      M.wrap_visual_selection("$", "$")
    end
  elseif key == "insert_frac" then
    return "\\frac{}{}<Left><Left><Left>"
  elseif key == "insert_bold" then
    return "\\textbf{}<Left>"
  elseif key == "insert_italic" then
    return "\\textit{}<Left>"
  elseif key == "insert_emph" then
    return "\\emph{}<Left>"
  elseif key == "insert_inline_math" then
    return "$$<Left>"
  elseif key == "insert_display_math" then
    return "\\[\\]<Left><Left>"
  elseif key == "insert_close_env" then
    return function()
      local buf = vim.api.nvim_get_current_buf()
      local pos = vim.api.nvim_win_get_cursor(0)
      local lines = vim.api.nvim_buf_get_lines(buf, 0, pos[1], false)
      local env = M.find_unclosed_env(lines, pos[1], pos[2])
      if not env then
        return ""
      end
      return "\\end{" .. env .. "}"
    end
  end
  return nil
end

---Inspect any existing mapping for `(mode, lhs)` in the context of `bufnr`.
---@param bufnr integer
---@param mode string
---@param lhs string
---@return table | nil
local function get_existing_map(bufnr, mode, lhs)
  local ok, info = pcall(vim.api.nvim_buf_call, bufnr, function()
    return vim.fn.maparg(lhs, mode, false, true)
  end)
  if not ok or type(info) ~= "table" or not info.lhs or info.lhs == "" then
    return nil
  end
  return info
end

---Resolve the full LHS string for a shortcut definition and user config.
---@param def NuxifierShortcutDef
---@param override_val string | false | nil
---@param prefix string
---@return string | nil
local function resolve_lhs(def, override_val, prefix)
  if override_val == false then
    return nil
  end

  local raw = type(override_val) == "string" and override_val or (def.use_prefix and def.suffix or def.lhs)
  if type(raw) ~= "string" or raw == "" then
    return nil
  end

  if not def.use_prefix then
    return raw
  end

  local lower = raw:lower()
  if
    vim.startswith(lower, "<leader>")
    or vim.startswith(lower, "<localleader>")
    or vim.startswith(lower, "<c-")
    or vim.startswith(lower, "<m-")
    or vim.startswith(lower, "<a-")
    or vim.startswith(lower, "<f")
  then
    return raw
  end

  return (prefix or "") .. raw
end

---Check whether an active buffer-local mapping entry belongs to nuxifier's tracked record.
---@param current table | nil
---@param tracked_entry NuxifierAttachedMapping | nil
---@return boolean
local function is_owned_mapping(current, tracked_entry)
  if not current or current.buffer ~= 1 or not tracked_entry then
    return false
  end
  if tracked_entry.callback ~= nil then
    return current.callback == tracked_entry.callback
  end
  return (current.rhs == tracked_entry.rhs) and (current.desc == tracked_entry.desc)
end

---Prune invalid buffer entries from the internal tracking table.
local function prune_invalid_buffers()
  for b in pairs(attached_maps) do
    if not vim.api.nvim_buf_is_valid(b) then
      attached_maps[b] = nil
    end
  end
end

---Return whether VimTeX is loaded in the current Neovim session.
---@return boolean
function M.is_vimtex_loaded()
  return vim.g.loaded_vimtex ~= nil
end

---Return the default shortcut definitions table.
---@return table<string, NuxifierShortcutDef>
function M.default_mappings()
  return vim.deepcopy(DEFAULT_DEFS)
end

---Attach buffer-local keymaps for bufnr when enabled and safe alongside VimTeX.
---@param bufnr integer
---@param cfg NuxifierConfig | nil
---@return boolean attached
function M.attach(bufnr, cfg)
  local target_buf = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  if not vim.api.nvim_buf_is_valid(target_buf) then
    return false
  end

  local resolved_cfg = cfg or config.get()
  if not resolved_cfg.shortcuts.enabled then
    if attached_maps[target_buf] then
      M.detach(target_buf)
    end
    return false
  end

  prune_invalid_buffers()

  local respect_vimtex = resolved_cfg.coexistence.respect_vimtex ~= false
  local override_vimtex = resolved_cfg.coexistence.override_vimtex_keymaps == true
  local allow_override = override_vimtex or (not respect_vimtex)
  local vimtex_loaded = M.is_vimtex_loaded()

  local prev_tracked = attached_maps[target_buf] or {}
  local new_tracked = {}

  local prefix = resolved_cfg.shortcuts.prefix or ""
  local user_mappings = resolved_cfg.shortcuts.mappings or {}
  local any_attached = false

  for _, key in ipairs(ORDERED_KEYS) do
    local def = DEFAULT_DEFS[key]
    if def and (not def.insert_math_only or resolved_cfg.shortcuts.insert_math) then
      local lhs = resolve_lhs(def, user_mappings[key], prefix)
      local rhs = lhs and resolve_rhs(key) or nil
      if lhs and rhs then
        local existing = get_existing_map(target_buf, def.mode, lhs)
        local prev_entry = existing and prev_tracked[map_key(def.mode, existing.lhs)] or nil
        local is_ours = is_owned_mapping(existing, prev_entry)

        if existing and not is_ours and not allow_override then
          log_debug(
            resolved_cfg,
            string.format(
              "skipping %s mapping %q on buffer %d (existing mapping preserved; vimtex_loaded=%s)",
              def.mode,
              lhs,
              target_buf,
              tostring(vimtex_loaded)
            )
          )
        else
          local map_opts = {
            buffer = target_buf,
            silent = true,
            desc = def.desc,
          }
          if def.expr then
            map_opts.expr = true
          end

          vim.keymap.set(def.mode, lhs, rhs, map_opts)
          local installed = get_existing_map(target_buf, def.mode, lhs)
          local resolved = (installed and installed.lhs) or lhs

          new_tracked[map_key(def.mode, resolved)] = {
            mode = def.mode,
            lhs = resolved,
            raw_lhs = lhs,
            desc = def.desc,
            rhs = type(rhs) == "string" and rhs or nil,
            callback = type(rhs) == "function" and rhs or nil,
          }
          any_attached = true
        end
      end
    end
  end

  -- Detach any previously owned mappings that were removed or changed in the new config.
  for k, old_entry in pairs(prev_tracked) do
    if not new_tracked[k] then
      local current = get_existing_map(target_buf, old_entry.mode, old_entry.lhs)
      if is_owned_mapping(current, old_entry) then
        pcall(vim.keymap.del, old_entry.mode, old_entry.lhs, { buffer = target_buf })
      end
    end
  end

  local grp = ensure_shortcuts_augroup()
  pcall(vim.api.nvim_clear_autocmds, { group = grp, buffer = target_buf })

  if next(new_tracked) == nil then
    attached_maps[target_buf] = nil
  else
    attached_maps[target_buf] = new_tracked
    vim.api.nvim_create_autocmd("BufUnload", {
      group = grp,
      buffer = target_buf,
      desc = "Nuxifier: detach buffer-local shortcuts on unload",
      callback = function(ev)
        M.detach(ev.buf)
      end,
    })
  end

  return any_attached
end

---Remove nuxifier buffer-local keymaps from bufnr, leaving user and VimTeX mappings intact.
---@param bufnr integer
function M.detach(bufnr)
  local target_buf = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  if shortcuts_augroup and vim.api.nvim_buf_is_valid(target_buf) then
    pcall(vim.api.nvim_clear_autocmds, { group = shortcuts_augroup, buffer = target_buf })
  end

  local tracked = attached_maps[target_buf]
  if not tracked then
    return
  end

  attached_maps[target_buf] = nil
  if not vim.api.nvim_buf_is_valid(target_buf) then
    return
  end

  for _, entry in pairs(tracked) do
    local current = get_existing_map(target_buf, entry.mode, entry.lhs)
    if is_owned_mapping(current, entry) then
      pcall(vim.keymap.del, entry.mode, entry.lhs, { buffer = target_buf })
    end
  end
end

---Return a list of mappings currently attached by nuxifier on bufnr (for inspection and tests).
---@param bufnr integer
---@return { mode: string, lhs: string, raw_lhs: string, desc: string }[]
function M.get_attached(bufnr)
  local target_buf = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  local tracked = attached_maps[target_buf]
  if not tracked then
    return {}
  end

  local items = {}
  for _, entry in pairs(tracked) do
    table.insert(items, {
      mode = entry.mode,
      lhs = entry.lhs,
      raw_lhs = entry.raw_lhs,
      desc = entry.desc,
    })
  end
  table.sort(items, function(a, b)
    if a.mode ~= b.mode then
      return a.mode < b.mode
    end
    return a.lhs < b.lhs
  end)
  return items
end

---Detach all nuxifier shortcuts across all buffers and clear internal state (intended for tests).
function M.reset()
  local bufs = {}
  for b in pairs(attached_maps) do
    table.insert(bufs, b)
  end
  for _, b in ipairs(bufs) do
    M.detach(b)
  end
  if shortcuts_augroup then
    pcall(vim.api.nvim_clear_autocmds, { group = shortcuts_augroup })
  end
  attached_maps = {}
end

return M
