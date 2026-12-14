---Non-focusable floating window manager and theme-aware image anchor for live math previews.

local terminal = require("nuxifier.math.terminal")

---@class NuxifierMathUiShowOpts
---@field parent_win integer
---@field span NuxifierMathSpan
---@field cursor_row integer
---@field png_bytes string
---@field width_px integer
---@field height_px integer
---@field content_hash string
---@field protocol NuxifierGraphicsProtocol
---@field max_width_cols integer
---@field max_height_rows integer
---@field position "above" | "below"
---@field border string
---@field x11_padding "auto" | integer[] | nil
---@field scratch_dir string | nil

local M = {}

local ui_ns = vim.api.nvim_create_namespace("nuxifier_math_ui")
local provider_installed = false

local state = {
  visible = false,
  buf = nil,
  win = nil,
  parent_win = nil,
  span = nil,
  cursor_row = nil,
  protocol = nil,
  image_id = 1901,
  content_hash = nil,
  editor_row0 = nil,
  editor_col0 = nil,
  interior_row1 = nil,
  interior_col1 = nil,
  cols = nil,
  rows = nil,
  border = nil,
  position = nil,
  bg_hex = nil,
  x11_padding = nil,
}

---Extract 6-digit foreground and background hex colors from `NormalFloat` / `Normal` highlights.
---@return string fg_hex
---@return string bg_hex
function M.resolve_colors()
  local is_light = vim.o.background == "light"
  local default_fg = is_light and "1e1e2e" or "cdd6f4"
  local default_bg = is_light and "eff1f5" or "1e1e2e"

  local ok_nf, hl_nf = pcall(vim.api.nvim_get_hl, 0, { name = "NormalFloat", link = false })
  local ok_nm, hl_nm = pcall(vim.api.nvim_get_hl, 0, { name = "Normal", link = false })

  local fg_num = (ok_nf and type(hl_nf) == "table" and hl_nf.fg)
    or (ok_nm and type(hl_nm) == "table" and hl_nm.fg)
    or nil
  local bg_num = (ok_nf and type(hl_nf) == "table" and hl_nf.bg)
    or (ok_nm and type(hl_nm) == "table" and hl_nm.bg)
    or nil

  local fg_hex = (type(fg_num) == "number") and string.format("%06x", fg_num) or default_fg
  local bg_hex = (type(bg_num) == "number") and string.format("%06x", bg_num) or default_bg
  return fg_hex, bg_hex
end

---Ensure the reusable scratch buffer for the preview float exists.
---@return integer bufnr
local function ensure_float_buf()
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    return state.buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = "nuxifiermath"
  state.buf = buf
  return buf
end

---Compute 0-indexed `(editor_row0, editor_col0)` for the preview float around `span`.
---@param parent_win integer
---@param span NuxifierMathSpan
---@param cursor_row integer
---@param cols integer
---@param rows integer
---@param border string
---@param position "above" | "below"
---@return integer | nil editor_row0
---@return integer | nil editor_col0
---@return integer b_pad
local function compute_float_position(parent_win, span, cursor_row, cols, rows, border, position)
  if not vim.api.nvim_win_is_valid(parent_win) then
    return nil, nil, 0
  end

  local b_pad = (border ~= "none" and border ~= "") and 1 or 0
  local total_w = cols + 2 * b_pad
  local total_h = rows + 2 * b_pad

  local top_visible = vim.fn.line("w0", parent_win)
  local anchor_row = span.open_row
  local anchor_col1 = (span.open_col or 0) + 1
  if anchor_row < top_visible or (cursor_row - anchor_row) > 6 then
    anchor_row = cursor_row
    anchor_col1 = 1
  end

  local sp_open = vim.fn.screenpos(parent_win, anchor_row, anchor_col1)
  if not sp_open or sp_open.row <= 0 then
    sp_open = vim.fn.screenpos(parent_win, cursor_row, 1)
  end
  if not sp_open or sp_open.row <= 0 then
    return nil, nil, b_pad
  end

  local sp_cur = vim.fn.screenpos(parent_win, cursor_row, 1)
  local cur_screen_row1 = (sp_cur and sp_cur.row > 0) and sp_cur.row or sp_open.row

  local above_row0 = (sp_open.row - 1) - total_h
  local below_row0 = cur_screen_row1
  local max_row0 = math.max(0, (tonumber(vim.o.lines) or 24) - total_h - 1)

  local pum_open = vim.fn.pumvisible() == 1
  local chosen_row0
  if position == "below" and not pum_open then
    if below_row0 <= max_row0 then
      chosen_row0 = below_row0
    else
      chosen_row0 = math.max(0, above_row0)
    end
  else
    -- Default "above": keep clear of insert-mode completion popups below the cursor.
    if above_row0 >= 0 then
      chosen_row0 = above_row0
    elseif not pum_open and below_row0 <= max_row0 then
      chosen_row0 = below_row0
    else
      chosen_row0 = 0
    end
  end

  local max_col0 = math.max(0, (tonumber(vim.o.columns) or 80) - total_w)
  local chosen_col0 = math.max(0, math.min((sp_open.col or 1) - 1, max_col0))

  return chosen_row0, chosen_col0, b_pad
end

---Install decoration provider once to detect viewport scrolling while preview is visible.
local function ensure_decoration_provider()
  if provider_installed then
    return
  end
  provider_installed = true
  vim.api.nvim_set_decoration_provider(ui_ns, {
    on_end = function()
      if not state.visible or not state.win or not vim.api.nvim_win_is_valid(state.win) then
        return
      end
      if not state.parent_win or not vim.api.nvim_win_is_valid(state.parent_win) or not state.span then
        vim.schedule(M.hide)
        return
      end
      local r0, c0, b_pad = compute_float_position(
        state.parent_win,
        state.span,
        state.cursor_row or state.span.open_row,
        state.cols,
        state.rows,
        state.border,
        state.position
      )
      if not r0 or not c0 then
        vim.schedule(M.hide)
        return
      end
      if r0 ~= state.editor_row0 or c0 ~= state.editor_col0 then
        state.editor_row0 = r0
        state.editor_col0 = c0
        state.interior_row1 = r0 + 1 + b_pad
        state.interior_col1 = c0 + 1 + b_pad
        vim.schedule(function()
          if not state.visible or not state.win or not vim.api.nvim_win_is_valid(state.win) then
            return
          end
          pcall(vim.api.nvim_win_set_config, state.win, {
            relative = "editor",
            row = r0,
            col = c0,
            width = state.cols,
            height = state.rows,
          })
          if #vim.api.nvim_list_uis() > 0 then
            pcall(vim.cmd, "redraw")
          end
          if state.protocol == "kitty" then
            terminal.reposition_kitty(
              "kitty",
              state.image_id,
              state.interior_row1,
              state.interior_col1,
              state.cols,
              state.rows
            )
          elseif state.protocol == "x11" then
            terminal.move_x11(
              state.interior_row1,
              state.interior_col1,
              state.cols,
              state.rows,
              state.x11_padding
            )
          end
        end)
      end
    end,
  })
end

---Populate float scratch buffer lines for either `kitty_unicode` or blank reserved cells.
---@param buf integer
---@param proto string
---@param image_id integer
---@param cols integer
---@param rows integer
local function populate_float_buffer(buf, proto, image_id, cols, rows)
  local lines
  if proto == "kitty_unicode" then
    lines = terminal.build_unicode_placeholder_lines(cols, rows)
    local hl_name = "NuxifierMathUnicodeId"
    vim.api.nvim_set_hl(0, hl_name, { fg = string.format("#%06x", image_id % 0x1000000) })
  else
    local blank = string.rep(" ", cols)
    lines = {}
    for r = 1, rows do
      lines[r] = blank
    end
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(buf, ui_ns, 0, -1)
  if proto == "kitty_unicode" then
    for r = 0, #lines - 1 do
      vim.api.nvim_buf_set_extmark(buf, ui_ns, r, 0, {
        end_col = #lines[r + 1],
        hl_group = "NuxifierMathUnicodeId",
      })
    end
  end
end

---Show or update the floating formula preview window and transmit the rendered PNG.
---@param opts NuxifierMathUiShowOpts
---@return boolean ok
function M.show(opts)
  if not opts or not vim.api.nvim_win_is_valid(opts.parent_win) then
    return false
  end

  local proto = terminal.detect_protocol(opts.protocol)
  if proto == "none" then
    return false
  end

  ensure_decoration_provider()

  local metrics = terminal.get_tty_metrics(false)
  local cols, rows = terminal.compute_box_cells(
    opts.width_px,
    opts.height_px,
    opts.max_width_cols,
    opts.max_height_rows,
    metrics
  )

  local border = opts.border or "rounded"
  local position = opts.position or "above"
  local r0, c0, b_pad = compute_float_position(
    opts.parent_win,
    opts.span,
    opts.cursor_row,
    cols,
    rows,
    border,
    position
  )
  if not r0 or not c0 then
    M.hide()
    return false
  end

  local interior_r1 = r0 + 1 + b_pad
  local interior_c1 = c0 + 1 + b_pad
  local _, bg_hex = M.resolve_colors()

  local same_image = state.visible
    and state.content_hash == opts.content_hash
    and state.protocol == proto
    and state.cols == cols
    and state.rows == rows
    and state.bg_hex == bg_hex

  local same_pos = same_image
    and state.editor_row0 == r0
    and state.editor_col0 == c0
    and state.win
    and vim.api.nvim_win_is_valid(state.win)

  state.parent_win = opts.parent_win
  state.span = opts.span
  state.cursor_row = opts.cursor_row

  if same_pos then
    return true
  end

  local prev_id = state.image_id
  local next_id = same_image and prev_id or ((prev_id % 4000) + 1901)

  local buf = ensure_float_buf()
  populate_float_buffer(buf, proto, next_id, cols, rows)

  local update_cfg = {
    relative = "editor",
    row = r0,
    col = c0,
    width = cols,
    height = rows,
    border = border,
    focusable = false,
    zindex = 45,
  }

  local function open_fresh_float()
    local open_cfg = vim.tbl_extend("force", update_cfg, {
      style = "minimal",
      noautocmd = true,
    })
    local ok_win, w = pcall(vim.api.nvim_open_win, buf, false, open_cfg)
    if not ok_win or not w then
      return false
    end
    state.win = w
    return true
  end

  if state.win and vim.api.nvim_win_is_valid(state.win) then
    local ok_set = pcall(vim.api.nvim_win_set_config, state.win, update_cfg)
    if not ok_set then
      pcall(vim.api.nvim_win_close, state.win, true)
      state.win = nil
      if not open_fresh_float() then
        return false
      end
    end
  else
    if not open_fresh_float() then
      return false
    end
  end

  -- Flush Neovim's float border and blank interior cells to the terminal BEFORE placing image pixels.
  if #vim.api.nvim_list_uis() > 0 then
    pcall(vim.cmd, "redraw")
  end

  if state.visible and not same_image and (proto == "kitty" or proto == "kitty_unicode") then
    terminal.clear(proto, prev_id)
  end

  state.visible = true
  state.protocol = proto
  state.image_id = next_id
  state.content_hash = opts.content_hash
  state.editor_row0 = r0
  state.editor_col0 = c0
  state.interior_row1 = interior_r1
  state.interior_col1 = interior_c1
  state.cols = cols
  state.rows = rows
  state.border = border
  state.position = position
  state.bg_hex = bg_hex
  state.x11_padding = opts.x11_padding

  if same_image and proto == "kitty" then
    terminal.reposition_kitty("kitty", next_id, interior_r1, interior_c1, cols, rows)
    return true
  end
  if same_image and proto == "x11" then
    terminal.move_x11(interior_r1, interior_c1, cols, rows, opts.x11_padding)
    return true
  end

  terminal.display({
    protocol = proto,
    image_id = next_id,
    png_bytes = opts.png_bytes,
    width_px = opts.width_px,
    height_px = opts.height_px,
    screen_row = interior_r1,
    screen_col = interior_c1,
    cols = cols,
    rows = rows,
    bg_hex = bg_hex,
    x11_padding = opts.x11_padding,
    scratch_dir = opts.scratch_dir,
  })
  return true
end

---Hide the active math preview float and erase any terminal/X11 image overlay.
function M.hide()
  local had_win = state.win ~= nil and vim.api.nvim_win_is_valid(state.win)
  local had_ui = state.visible or had_win

  if state.visible and state.protocol then
    terminal.clear(state.protocol, state.image_id)
  end
  state.visible = false
  state.content_hash = nil
  state.span = nil

  if had_win then
    pcall(vim.api.nvim_win_close, state.win, true)
  end
  state.win = nil

  if had_ui and #vim.api.nvim_list_uis() > 0 then
    pcall(vim.cmd, "redraw")
  end
end

---Return a snapshot of the current UI float state (useful for status and automated tests).
---@return table
function M.get_state()
  return {
    visible = state.visible,
    win = state.win,
    buf = state.buf,
    protocol = state.protocol,
    image_id = state.image_id,
    editor_row0 = state.editor_row0,
    editor_col0 = state.editor_col0,
    interior_row1 = state.interior_row1,
    interior_col1 = state.interior_col1,
    cols = state.cols,
    rows = state.rows,
  }
end

---Shut down UI float and underlying terminal/X11 transports.
function M.shutdown()
  M.hide()
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    pcall(vim.api.nvim_buf_delete, state.buf, { force = true })
  end
  state.buf = nil
  terminal.shutdown()
end

return M
