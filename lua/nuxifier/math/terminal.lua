---Terminal graphics protocol detection, TIOCGWINSZ cell pixel sizing, escape encoders
---(Kitty, Kitty Unicode, iTerm2, Sixel, tmux passthrough), and X11 Cairo child-window client.

---@alias NuxifierGraphicsProtocol "auto" | "x11" | "kitty" | "kitty_unicode" | "iterm2" | "sixel" | "none"

---@class NuxifierTtyMetrics
---@field rows integer
---@field cols integer
---@field xpixel integer
---@field ypixel integer
---@field cell_w number
---@field cell_h number
---@field has_pixel_size boolean
---@field tty_path string | nil

---@class NuxifierDisplayOpts
---@field protocol NuxifierGraphicsProtocol | nil
---@field image_id integer
---@field png_bytes string
---@field width_px integer
---@field height_px integer
---@field screen_row integer 1-indexed terminal screen row of interior box.
---@field screen_col integer 1-indexed terminal screen col of interior box.
---@field cols integer Target box width in terminal columns.
---@field rows integer Target box height in terminal rows.
---@field bg_hex string | nil 6-digit background hex color for X11/Sixel fill.
---@field bg_alpha number | nil Optional background alpha for 32-bit X11 visuals.
---@field x11_padding "auto" | { [1]: integer, [2]: integer } | nil Optional X11 left/top padding override.
---@field scratch_dir string | nil Directory in `/dev/shm` for atomic PNG staging.

local M = {}

local bit = require("bit")
local ESC = "\27"
local ST = "\27\\"
local BEL = "\7"
local TIOCGWINSZ = 0x5413
local uv_const = vim.uv.constants or {}
local O_RDONLY_NOCTTY = bit.bor(uv_const.O_RDONLY or 0, uv_const.O_NOCTTY or 256)
local O_WRONLY_NOCTTY = bit.bor(uv_const.O_WRONLY or 1, uv_const.O_NOCTTY or 256)
local B64_CHUNK_LEN = 4096

---First 32 row/column diacritics from the official Kitty Unicode Placeholder specification.
---Covers formula previews up to 32 rows x 72+ cols (extended up to 80 below).
---@type integer[]
local KITTY_DIACRITICS = {
  0x0305, 0x030D, 0x030E, 0x0310, 0x0312, 0x033D, 0x033E, 0x033F,
  0x0346, 0x034A, 0x034B, 0x034C, 0x0350, 0x0351, 0x0352, 0x0357,
  0x035B, 0x0363, 0x0364, 0x0365, 0x0366, 0x0367, 0x0368, 0x0369,
  0x036A, 0x036B, 0x036C, 0x036D, 0x036E, 0x036F, 0x0483, 0x0484,
  0x0485, 0x0486, 0x0487, 0x0592, 0x0593, 0x0594, 0x0595, 0x0597,
  0x0598, 0x0599, 0x059C, 0x059D, 0x059E, 0x059F, 0x05A0, 0x05A1,
  0x05A8, 0x05A9, 0x05AB, 0x05AC, 0x05AF, 0x05C4, 0x0610, 0x0611,
  0x0612, 0x0613, 0x0614, 0x0615, 0x0616, 0x0617, 0x0657, 0x0658,
  0x0659, 0x065A, 0x065B, 0x065D, 0x065E, 0x06D6, 0x06D7, 0x06D8,
  0x06D9, 0x06DA, 0x06DB, 0x06DC, 0x06DF, 0x06E0, 0x06E1, 0x06E2,
  0x06E4, 0x06E7, 0x06E8, 0x06EB, 0x06EC, 0x0730, 0x0732, 0x0733,
}

---@type NuxifierTtyMetrics | nil
local cached_metrics = nil

---@type boolean | nil
local x11_cairo_ok = nil

---@type table<string, string> | nil
local tmux_env_cache = nil

---@type { top: integer, left: integer, expires_ns: integer } | nil
local tmux_offset_cache = nil

local TMUX_OFFSET_TTL_NS = 500 * 1e6

---@type { checked: boolean, value: { x: integer, y: integer, dynamic: boolean } | nil }
local alacritty_pad_cache = { checked = false, value = nil }

---@type (fun(payload: string)) | nil
local custom_tty_writer = nil

---@type (fun(cmd: table)) | nil
local custom_x11_sender = nil

---@type integer | nil
local tty_fd = nil

---@type table | nil
local x11_proc_state = nil

local x11_tmp_seq = 0

---Encode a Unicode codepoint as UTF-8 bytes.
---@param cp integer
---@return string
local function utf8_char(cp)
  if cp <= 0x7F then
    return string.char(cp)
  elseif cp <= 0x7FF then
    return string.char(
      0xC0 + math.floor(cp / 64),
      0x80 + (cp % 64)
    )
  elseif cp <= 0xFFFF then
    return string.char(
      0xE0 + math.floor(cp / 4096),
      0x80 + (math.floor(cp / 64) % 64),
      0x80 + (cp % 64)
    )
  else
    return string.char(
      0xF0 + math.floor(cp / 262144),
      0x80 + (math.floor(cp / 4096) % 64),
      0x80 + (math.floor(cp / 64) % 64),
      0x80 + (cp % 64)
    )
  end
end

local PLACEHOLDER_CELL_CHAR = utf8_char(0x10EEEE)

---Safely close a libuv handle.
---@param handle any
local function close_handle(handle)
  if not handle then
    return
  end
  local ok, closing = pcall(function()
    return handle:is_closing()
  end)
  if ok and not closing then
    if handle.stop then
      pcall(handle.stop, handle)
    end
    pcall(handle.close, handle)
  end
end

---Install a custom TTY output sink (used by headless unit tests).
---@param fn (fun(payload: string)) | nil
function M.set_tty_writer(fn)
  custom_tty_writer = fn
end

---Install a custom X11 command sink (used by headless unit tests).
---@param fn (fun(cmd: table)) | nil
function M.set_x11_sender(fn)
  custom_x11_sender = fn
end

---Return whether a headless test sink is currently attached.
---@return boolean
function M.has_test_sink()
  return (custom_tty_writer ~= nil) or (custom_x11_sender ~= nil)
end

---Check whether LuaJIT FFI can load `libX11` and `libcairo` on this host.
---@return boolean
function M.is_x11_cairo_available()
  if x11_cairo_ok ~= nil then
    return x11_cairo_ok
  end
  local ok = pcall(function()
    local ffi = require("ffi")
    local l1 = ffi.load("X11")
    local l2 = ffi.load("cairo")
    assert(l1 ~= nil and l2 ~= nil)
  end)
  x11_cairo_ok = ok == true
  return x11_cairo_ok
end

---Read outer environment variables from `tmux show-environment` once when running inside `$TMUX`.
---@return table<string, string>
local function get_tmux_outer_env()
  if tmux_env_cache then
    return tmux_env_cache
  end
  tmux_env_cache = {}
  if not vim.env.TMUX or vim.env.TMUX == "" or vim.fn.executable("tmux") ~= 1 then
    return tmux_env_cache
  end
  local ok, res = pcall(function()
    return vim.system({ "tmux", "show-environment" }, { text = true }):wait(1500)
  end)
  if ok and res and res.code == 0 and type(res.stdout) == "string" then
    for _, line in ipairs(vim.split(res.stdout, "\n", { plain = true })) do
      if not vim.startswith(line, "-") then
        local k, v = line:match("^([%w_]+)=(.*)$")
        if k and v then
          tmux_env_cache[k] = v
        end
      end
    end
  end
  return tmux_env_cache
end

---Query `tmux` pane top-left cell offset `(top, left)` when inside `$TMUX` (cached briefly to avoid blocking per-frame waits).
---@return integer top_offset
---@return integer left_offset
local function get_tmux_pane_offset()
  if not vim.env.TMUX or vim.env.TMUX == "" or vim.fn.executable("tmux") ~= 1 then
    return 0, 0
  end
  local now = vim.uv.hrtime()
  if tmux_offset_cache and now < tmux_offset_cache.expires_ns then
    return tmux_offset_cache.top, tmux_offset_cache.left
  end
  local top_off, left_off = 0, 0
  local ok, res = pcall(function()
    return vim.system({ "tmux", "display-message", "-p", "#{pane_top},#{pane_left}" }, { text = true }):wait(800)
  end)
  if ok and res and res.code == 0 and type(res.stdout) == "string" then
    local top_s, left_s = vim.trim(res.stdout):match("^(%d+),(%d+)$")
    if top_s and left_s then
      top_off = tonumber(top_s) or 0
      left_off = tonumber(left_s) or 0
    end
  end
  tmux_offset_cache = {
    top = top_off,
    left = left_off,
    expires_ns = now + TMUX_OFFSET_TTL_NS,
  }
  return top_off, left_off
end

---Check whether `tmux` `allow-passthrough` is enabled (`on` or `all`).
---@return boolean
function M.is_tmux_passthrough_enabled()
  if not vim.env.TMUX or vim.env.TMUX == "" then
    return true
  end
  if vim.fn.executable("tmux") ~= 1 then
    return false
  end
  local ok, res = pcall(function()
    return vim.system({ "tmux", "show", "-gv", "allow-passthrough" }, { text = true }):wait(1000)
  end)
  if not ok or not res or res.code ~= 0 then
    return false
  end
  local val = vim.trim(res.stdout or ""):lower()
  return val == "on" or val == "all"
end

---Detect the best supported graphics protocol for the current terminal environment.
---@param preferred NuxifierGraphicsProtocol | nil
---@param env_override table<string, string> | nil Optional env map for deterministic unit tests.
---@return "x11" | "kitty" | "kitty_unicode" | "iterm2" | "sixel" | "none"
function M.detect_protocol(preferred, env_override)
  if
    preferred == "x11"
    or preferred == "kitty"
    or preferred == "kitty_unicode"
    or preferred == "iterm2"
    or preferred == "sixel"
    or preferred == "none"
  then
    return preferred
  end

  local env = env_override
  if not env then
    env = {}
    local outer = (vim.env.TMUX and vim.env.TMUX ~= "") and get_tmux_outer_env() or {}
    for _, key in ipairs({
      "TERM",
      "TERM_PROGRAM",
      "KITTY_WINDOW_ID",
      "GHOSTTY_RESOURCES_DIR",
      "WEZTERM_PANE",
      "KONSOLE_VERSION",
      "ITERM_SESSION_ID",
      "DISPLAY",
      "WAYLAND_DISPLAY",
      "WINDOWID",
      "TMUX",
    }) do
      env[key] = vim.env[key] or outer[key]
    end
  end

  local term = (env.TERM or ""):lower()
  local term_prog = (env.TERM_PROGRAM or ""):lower()

  if (env.KITTY_WINDOW_ID and env.KITTY_WINDOW_ID ~= "") or term:find("kitty", 1, true) then
    return "kitty"
  end
  if (env.GHOSTTY_RESOURCES_DIR and env.GHOSTTY_RESOURCES_DIR ~= "") or term:find("ghostty", 1, true) then
    return "kitty"
  end
  if (env.WEZTERM_PANE and env.WEZTERM_PANE ~= "") or term_prog == "wezterm" then
    return "kitty"
  end
  if env.KONSOLE_VERSION and env.KONSOLE_VERSION ~= "" then
    return "kitty"
  end
  if (env.ITERM_SESSION_ID and env.ITERM_SESSION_ID ~= "") or term_prog == "iterm.app" or term_prog == "rio" then
    return "iterm2"
  end
  if (vim.startswith(term, "foot") or vim.startswith(term, "mlterm") or vim.startswith(term, "contour")) then
    if vim.fn.executable("chafa") == 1 then
      return "sixel"
    end
  end

  -- Direct X11 terminal overlay (covers Alacritty, xterm, st, urxvt, etc. on X11).
  if env.DISPLAY and env.DISPLAY ~= "" and M.is_x11_cairo_available() then
    return "x11"
  end

  return "none"
end

---Parse Alacritty `window.padding` and `window.dynamic_padding` from `alacritty.toml` if present.
---@param toml_text string
---@return { x: integer, y: integer, dynamic: boolean } | nil
function M.parse_alacritty_padding_toml(toml_text)
  if type(toml_text) ~= "string" or toml_text == "" then
    return nil
  end
  local section = ""
  local pad_x = nil
  local pad_y = nil
  local dynamic = false

  for _, raw in ipairs(vim.split(toml_text, "\n", { plain = true })) do
    local line = vim.trim((raw:gsub("#.*$", "")))
    if line ~= "" then
      local hdr = line:match("^%[([^%]]+)%]$")
      if hdr then
        section = vim.trim(hdr)
      elseif section == "window" then
        local dyn_val = line:match("^dynamic_padding%s*=%s*(%a+)")
        if dyn_val == "true" then
          dynamic = true
        elseif dyn_val == "false" then
          dynamic = false
        end
        local inline_pad = line:match("^padding%s*=%s*{(.-)}")
        if inline_pad then
          local ix = inline_pad:match("x%s*=%s*(%d+)")
          local iy = inline_pad:match("y%s*=%s*(%d+)")
          if ix then
            pad_x = tonumber(ix)
          end
          if iy then
            pad_y = tonumber(iy)
          end
        end
      elseif section == "window.padding" then
        local kx, vx = line:match("^([xy])%s*=%s*(%d+)")
        if kx == "x" then
          pad_x = tonumber(vx)
        elseif kx == "y" then
          pad_y = tonumber(vx)
        end
      end
    end
  end

  if pad_x == nil and pad_y == nil and not dynamic then
    return nil
  end
  return {
    x = pad_x or 0,
    y = pad_y or 0,
    dynamic = dynamic,
  }
end

---Detect Alacritty padding settings from standard user config paths (cached).
---@param force_refresh boolean | nil
---@return { x: integer, y: integer, dynamic: boolean } | nil
function M.detect_alacritty_padding(force_refresh)
  if alacritty_pad_cache.checked and not force_refresh then
    return alacritty_pad_cache.value
  end
  alacritty_pad_cache.checked = true
  alacritty_pad_cache.value = nil

  local candidates = {}
  if vim.env.XDG_CONFIG_HOME and vim.env.XDG_CONFIG_HOME ~= "" then
    table.insert(candidates, vim.fs.joinpath(vim.env.XDG_CONFIG_HOME, "alacritty", "alacritty.toml"))
  end
  local home = vim.env.HOME or vim.uv.os_homedir()
  if home and home ~= "" then
    table.insert(candidates, vim.fs.joinpath(home, ".config", "alacritty", "alacritty.toml"))
    table.insert(candidates, vim.fs.joinpath(home, ".alacritty.toml"))
  end

  for _, path in ipairs(candidates) do
    local fd = vim.uv.fs_open(path, "r", 0)
    if fd then
      local st = vim.uv.fs_fstat(fd)
      local data = (st and st.size and st.size > 0) and vim.uv.fs_read(fd, st.size, 0) or ""
      vim.uv.fs_close(fd)
      local parsed = M.parse_alacritty_padding_toml(data)
      if parsed then
        alacritty_pad_cache.value = parsed
        return parsed
      end
    end
  end
  return nil
end

---Resolve the real controlling PTY path (e.g. `/dev/pts/3`) for the active Neovim TUI client.
---In Neovim 0.10+, Lua runs inside a detached `nvim --embed` server where `/dev/tty` fails with ENXIO,
---while the attached UI client (`nvim-tui`) holds the live terminal PTY on its stdio descriptors.
---@return string tty_path
function M.resolve_tty_path()
  local pids = {}
  local seen = {}
  local function add_pid(p)
    local num = tonumber(p)
    if num and num > 1 and not seen[num] then
      seen[num] = true
      table.insert(pids, num)
    end
  end

  local ok_uis, uis = pcall(vim.api.nvim_list_uis)
  if ok_uis and type(uis) == "table" then
    for _, ui in ipairs(uis) do
      if type(ui) == "table" and ui.chan then
        local ok_ci, ci = pcall(vim.api.nvim_get_chan_info, ui.chan)
        local attr_pid = ok_ci
          and type(ci) == "table"
          and type(ci.client) == "table"
          and type(ci.client.attributes) == "table"
          and ci.client.attributes.pid
        add_pid(attr_pid)
      end
    end
  end

  local ok_ppid, ppid = pcall(vim.uv.os_getppid)
  if ok_ppid then
    add_pid(ppid)
  end
  add_pid(vim.fn.getpid())

  for _, pid in ipairs(pids) do
    for _, fdnum in ipairs({ "1", "0", "2" }) do
      local link = vim.uv.fs_readlink(string.format("/proc/%d/fd/%s", pid, fdnum))
      if type(link) == "string" and (vim.startswith(link, "/dev/pts/") or vim.startswith(link, "/dev/tty")) then
        if vim.uv.fs_access(link, "R") then
          return link
        end
      end
    end
  end

  return "/dev/tty"
end

---Query terminal pixel and cell dimensions via Linux `TIOCGWINSZ` ioctl on the resolved TUI PTY.
---@param force_refresh boolean | nil
---@return NuxifierTtyMetrics
function M.get_tty_metrics(force_refresh)
  if cached_metrics and not force_refresh then
    return cached_metrics
  end

  local tty_path = M.resolve_tty_path()
  local fallback = {
    rows = math.max(1, tonumber(vim.o.lines) or 24),
    cols = math.max(1, tonumber(vim.o.columns) or 80),
    xpixel = 0,
    ypixel = 0,
    cell_w = 10,
    cell_h = 20,
    has_pixel_size = false,
    tty_path = tty_path,
  }

  local ok, measured = pcall(function()
    local ffi = require("ffi")
    pcall(
      ffi.cdef,
      [[
      struct nuxifier_winsize {
        unsigned short ws_row;
        unsigned short ws_col;
        unsigned short ws_xpixel;
        unsigned short ws_ypixel;
      };
      int ioctl(int fd, unsigned long request, ...);
    ]]
    )
    local fd = vim.uv.fs_open(tty_path, O_RDONLY_NOCTTY, 0)
    if not fd and tty_path ~= "/dev/tty" then
      fd = vim.uv.fs_open("/dev/tty", O_RDONLY_NOCTTY, 0)
    end
    if not fd then
      return nil
    end
    local ws = ffi.new("struct nuxifier_winsize")
    local rc = ffi.C.ioctl(fd, TIOCGWINSZ, ws)
    vim.uv.fs_close(fd)
    if rc ~= 0 or ws.ws_col == 0 or ws.ws_row == 0 then
      return nil
    end
    local xp = tonumber(ws.ws_xpixel) or 0
    local yp = tonumber(ws.ws_ypixel) or 0
    local has_px = (xp > 0 and yp > 0)
    local cw = has_px and math.max(4.0, xp / ws.ws_col) or 10.0
    local ch = has_px and math.max(8.0, yp / ws.ws_row) or 20.0
    return {
      rows = tonumber(ws.ws_row) or fallback.rows,
      cols = tonumber(ws.ws_col) or fallback.cols,
      xpixel = xp,
      ypixel = yp,
      cell_w = cw,
      cell_h = ch,
      has_pixel_size = has_px,
      tty_path = tty_path,
    }
  end)

  cached_metrics = (ok and measured) or fallback
  return cached_metrics
end

---Invalidate cached `TIOCGWINSZ` metrics and tmux pane offsets (called on `VimResized`).
function M.invalidate_metrics()
  cached_metrics = nil
  tmux_offset_cache = nil
end

---Compute target `(cols, rows)` cell dimensions for an image of `(width_px, height_px)`.
---@param width_px integer
---@param height_px integer
---@param max_cols integer
---@param max_rows integer
---@param metrics NuxifierTtyMetrics | nil
---@return integer cols
---@return integer rows
function M.compute_box_cells(width_px, height_px, max_cols, max_rows, metrics)
  local m = metrics or M.get_tty_metrics(false)
  local cw = math.max(4, m.cell_w)
  local ch = math.max(8, m.cell_h)
  local cap_cols = math.max(4, max_cols or 72)
  local cap_rows = math.max(1, max_rows or 14)

  local scale = 1.0
  local max_w_px = cap_cols * cw
  local max_h_px = cap_rows * ch
  if width_px > max_w_px or height_px > max_h_px then
    scale = math.min(max_w_px / math.max(1, width_px), max_h_px / math.max(1, height_px))
  end

  local eff_w = width_px * scale
  local eff_h = height_px * scale
  -- Add ~1 cell horizontal breathing room inside the float border.
  local cols = math.min(cap_cols, math.max(4, math.ceil(eff_w / cw) + 1))
  local rows = math.min(cap_rows, math.max(1, math.ceil(eff_h / ch)))
  return cols, rows
end

---Wrap a terminal escape sequence in `tmux` DCS passthrough (`\x1bPtmux;...\x1b\\`).
---@param seq string
---@return string
function M.wrap_tmux_passthrough(seq)
  local doubled = seq:gsub(ESC, ESC .. ESC)
  return ESC .. "Ptmux;" .. doubled .. ST
end

---Write raw escape bytes directly to `/dev/tty` (or the injected test writer).
---@param payload string
---@param is_tmux boolean | nil
function M.write_tty(payload, is_tmux)
  if type(payload) ~= "string" or payload == "" then
    return
  end
  local use_tmux = is_tmux
  if use_tmux == nil then
    use_tmux = (vim.env.TMUX ~= nil and vim.env.TMUX ~= "")
  end
  local final_bytes = use_tmux and M.wrap_tmux_passthrough(payload) or payload

  if custom_tty_writer then
    custom_tty_writer(final_bytes)
    return
  end

  if not tty_fd then
    local tty_path = M.resolve_tty_path()
    tty_fd = vim.uv.fs_open(tty_path, O_WRONLY_NOCTTY, 0)
    if not tty_fd and tty_path ~= "/dev/tty" then
      tty_fd = vim.uv.fs_open("/dev/tty", O_WRONLY_NOCTTY, 0)
    end
  end
  if tty_fd then
    local offset = 0
    local total = #final_bytes
    while offset < total do
      local written = vim.uv.fs_write(tty_fd, final_bytes:sub(offset + 1), -1)
      if not written or written <= 0 then
        pcall(vim.uv.fs_close, tty_fd)
        tty_fd = nil
        break
      end
      offset = offset + written
    end
  end
end

---Encode Kitty Graphics Protocol (`a=t`, `q=2`, `f=100`) chunked PNG upload packets.
---@param image_id integer
---@param png_bytes string
---@return string
function M.encode_kitty_upload(image_id, png_bytes)
  local b64 = vim.base64.encode(png_bytes)
  local len = #b64
  local packets = {}

  if len <= B64_CHUNK_LEN then
    return string.format("%s_Ga=t,f=100,i=%d,q=2,m=0;%s%s", ESC, image_id, b64, ST)
  end

  local pos = 1
  local first = true
  while pos <= len do
    local chunk = b64:sub(pos, pos + B64_CHUNK_LEN - 1)
    pos = pos + B64_CHUNK_LEN
    local more = (pos <= len) and 1 or 0
    if first then
      table.insert(packets, string.format("%s_Ga=t,f=100,i=%d,q=2,m=%d;%s%s", ESC, image_id, more, chunk, ST))
      first = false
    else
      table.insert(packets, string.format("%s_Gm=%d,q=2;%s%s", ESC, more, chunk, ST))
    end
  end
  return table.concat(packets)
end

---Encode Kitty Graphics Protocol direct cursor placement (`a=p,C=1,q=2`) with cursor save/restore.
---@param image_id integer
---@param row1 integer 1-indexed screen row.
---@param col1 integer 1-indexed screen col.
---@param cols integer
---@param rows integer
---@return string
function M.encode_kitty_place(image_id, row1, col1, cols, rows)
  return string.format(
    "%s7%s[%d;%dH%s_Ga=p,i=%d,p=1,c=%d,r=%d,C=1,q=2;%s%s8",
    ESC,
    ESC,
    math.max(1, row1),
    math.max(1, col1),
    ESC,
    image_id,
    math.max(1, cols),
    math.max(1, rows),
    ST,
    ESC
  )
end

---Encode Kitty Graphics Protocol image deletion packet (`a=d,d=I,q=2`).
---@param image_id integer
---@return string
function M.encode_kitty_delete(image_id)
  return string.format("%s_Ga=d,d=I,i=%d,q=2;%s", ESC, image_id, ST)
end

---Encode Kitty Unicode Placeholder virtual placement (`a=p,U=1,q=2`) plus upload.
---@param image_id integer
---@param png_bytes string
---@param cols integer
---@param rows integer
---@return string
function M.encode_kitty_virtual(image_id, png_bytes, cols, rows)
  local up = M.encode_kitty_upload(image_id, png_bytes)
  local virt = string.format("%s_Ga=p,U=1,i=%d,c=%d,r=%d,q=2;%s", ESC, image_id, cols, rows, ST)
  return up .. virt
end

---Build buffer lines of `U+10EEEE` + row/column combining diacritics for `kitty_unicode` floats.
---@param cols integer
---@param rows integer
---@return string[]
function M.build_unicode_placeholder_lines(cols, rows)
  local max_r = math.min(rows, #KITTY_DIACRITICS)
  local max_c = math.min(cols, #KITTY_DIACRITICS)
  local lines = {}
  for r = 1, max_r do
    local r_dia = utf8_char(KITTY_DIACRITICS[r])
    local cells = {}
    for c = 1, max_c do
      local c_dia = utf8_char(KITTY_DIACRITICS[c])
      cells[c] = PLACEHOLDER_CELL_CHAR .. r_dia .. c_dia
    end
    lines[r] = table.concat(cells)
  end
  return lines
end

---Encode iTerm2 `OSC 1337` inline image placement with cursor save/restore.
---@param png_bytes string
---@param row1 integer
---@param col1 integer
---@param cols integer
---@param rows integer
---@return string
function M.encode_iterm2_place(png_bytes, row1, col1, cols, rows)
  local b64 = vim.base64.encode(png_bytes)
  return string.format(
    "%s7%s[%d;%dH%s]1337;File=inline=1;size=%d;width=%d;height=%d;preserveAspectRatio=1;doNotMoveCursor=1:%s%s%s8",
    ESC,
    ESC,
    math.max(1, row1),
    math.max(1, col1),
    ESC,
    #png_bytes,
    math.max(1, cols),
    math.max(1, rows),
    b64,
    BEL,
    ESC
  )
end

---Ensure the background `nvim -l x11_worker.lua` process is running and send a JSON command.
---@param cmd table
local function send_x11_command(cmd)
  if custom_x11_sender then
    custom_x11_sender(cmd)
    return
  end

  if not x11_proc_state or x11_proc_state.dead then
    if cmd.action == "hide" or cmd.action == "quit" or cmd.action == "move" then
      return
    end
    local this_source = debug.getinfo(1, "S").source:gsub("^@", "")
    local worker_path = vim.fs.joinpath(vim.fs.dirname(this_source), "x11_worker.lua")
    local stdin_pipe = vim.uv.new_pipe(false)
    local prog = vim.v.progpath
    if not prog or prog == "" then
      prog = "nvim"
    end

    local state = {
      stdin = stdin_pipe,
      proc = nil,
      pid = nil,
      dead = false,
    }
    local handle, pid = vim.uv.spawn(prog, {
      args = { "-u", "NONE", "-i", "NONE", "--headless", "-l", worker_path },
      detached = true,
      stdio = { stdin_pipe, nil, nil },
    }, function()
      state.dead = true
    end)

    if not handle then
      close_handle(stdin_pipe)
      return
    end
    state.proc = handle
    state.pid = pid
    x11_proc_state = state
  end

  local ok_json, line = pcall(vim.json.encode, cmd)
  if ok_json and x11_proc_state and x11_proc_state.stdin and not x11_proc_state.stdin:is_closing() then
    pcall(function()
      x11_proc_state.stdin:write(line .. "\n")
    end)
  end
end

---Display an image according to the resolved protocol.
---@param opts NuxifierDisplayOpts
---@param on_done (fun(ok: boolean)) | nil
function M.display(opts, on_done)
  local proto = M.detect_protocol(opts.protocol)
  if proto == "none" then
    if on_done then
      on_done(false)
    end
    return
  end

  local top_off, left_off = 0, 0
  if vim.env.TMUX and vim.env.TMUX ~= "" and proto ~= "kitty_unicode" then
    top_off, left_off = get_tmux_pane_offset()
  end
  local eff_row = math.max(1, (opts.screen_row or 1) + top_off)
  local eff_col = math.max(1, (opts.screen_col or 1) + left_off)

  if proto == "kitty" then
    local payload = M.encode_kitty_upload(opts.image_id, opts.png_bytes)
      .. M.encode_kitty_place(opts.image_id, eff_row, eff_col, opts.cols, opts.rows)
    M.write_tty(payload)
    if on_done then
      on_done(true)
    end
  elseif proto == "kitty_unicode" then
    local payload = M.encode_kitty_virtual(opts.image_id, opts.png_bytes, opts.cols, opts.rows)
    M.write_tty(payload)
    if on_done then
      on_done(true)
    end
  elseif proto == "iterm2" then
    local payload = M.encode_iterm2_place(opts.png_bytes, eff_row, eff_col, opts.cols, opts.rows)
    M.write_tty(payload)
    if on_done then
      on_done(true)
    end
  elseif proto == "sixel" then
    if vim.fn.executable("chafa") ~= 1 then
      if on_done then
        on_done(false)
      end
      return
    end
    local dir = opts.scratch_dir or vim.fn.stdpath("cache")
    vim.fn.mkdir(dir, "p")
    x11_tmp_seq = x11_tmp_seq + 1
    local tmp_png = vim.fs.joinpath(dir, string.format(".sixel_%d_%d.png", vim.fn.getpid(), x11_tmp_seq))
    local fd = vim.uv.fs_open(tmp_png, "w", 420)
    if not fd then
      if on_done then
        on_done(false)
      end
      return
    end
    vim.uv.fs_write(fd, opts.png_bytes, 0)
    vim.uv.fs_close(fd)

    local args = { "chafa", "--format=sixels", string.format("--size=%dx%d", opts.cols, opts.rows) }
    if opts.bg_hex and opts.bg_hex ~= "" then
      table.insert(args, "--bg=#" .. opts.bg_hex:gsub("^#", ""))
    end
    table.insert(args, tmp_png)

    vim.system(args, { text = true, timeout = 3000 }, function(res)
      pcall(vim.uv.fs_unlink, tmp_png)
      vim.schedule(function()
        if res and res.code == 0 and res.stdout and res.stdout ~= "" then
          local seq = string.format("%s7%s[%d;%dH%s%s8", ESC, ESC, eff_row, eff_col, res.stdout, ESC)
          M.write_tty(seq)
          if on_done then
            on_done(true)
          end
        elseif on_done then
          on_done(false)
        end
      end)
    end)
  elseif proto == "x11" then
    local dir = opts.scratch_dir or "/dev/shm"
    pcall(vim.fn.mkdir, dir, "p")
    x11_tmp_seq = x11_tmp_seq + 1
    local stage_png = vim.fs.joinpath(dir, string.format(".x11_tmp_%d_%d.png", vim.fn.getpid(), x11_tmp_seq))
    local final_png = vim.fs.joinpath(dir, string.format("x11_preview_%d.png", vim.fn.getpid()))
    local fd = vim.uv.fs_open(stage_png, "w", 420)
    if not fd then
      if on_done then
        on_done(false)
      end
      return
    end
    vim.uv.fs_write(fd, opts.png_bytes, 0)
    vim.uv.fs_close(fd)
    local ok_ren = vim.uv.fs_rename(stage_png, final_png)
    if not ok_ren then
      pcall(vim.uv.fs_unlink, stage_png)
      if on_done then
        on_done(false)
      end
      return
    end

    local metrics = M.get_tty_metrics(false)
    local outer = (vim.env.TMUX and vim.env.TMUX ~= "") and get_tmux_outer_env() or {}
    local raw_wid = vim.env.WINDOWID or outer.WINDOWID
    local x11_pad = opts.x11_padding
    local alac_pad = (x11_pad == nil or x11_pad == "auto") and M.detect_alacritty_padding(false) or nil
    local winit_scale = tonumber(vim.env.WINIT_X11_SCALE_FACTOR)
    send_x11_command({
      action = "show",
      png_path = final_png,
      row = eff_row,
      col = eff_col,
      cols = opts.cols,
      rows = opts.rows,
      cell_w = metrics.cell_w,
      cell_h = metrics.cell_h,
      has_pixel_size = metrics.has_pixel_size == true,
      grid_w = metrics.xpixel,
      grid_h = metrics.ypixel,
      term_cols = math.max(1, tonumber(vim.o.columns) or metrics.cols or 80),
      term_rows = math.max(1, tonumber(vim.o.lines) or metrics.rows or 24),
      x11_padding = (type(x11_pad) == "table") and x11_pad or nil,
      alacritty_padding = alac_pad,
      scale_factor = winit_scale,
      bg_hex = opts.bg_hex or "1e1e2e",
      bg_alpha = opts.bg_alpha or 1.0,
      window_id = tonumber(raw_wid) or 0,
    })
    if on_done then
      on_done(true)
    end
  end
end

---Reposition an active X11 child window on scroll without re-decoding the PNG.
---@param screen_row integer
---@param screen_col integer
---@param cols integer
---@param rows integer
---@param x11_padding "auto" | { [1]: integer, [2]: integer } | nil
function M.move_x11(screen_row, screen_col, cols, rows, x11_padding)
  local top_off, left_off = 0, 0
  if vim.env.TMUX and vim.env.TMUX ~= "" then
    top_off, left_off = get_tmux_pane_offset()
  end
  local metrics = M.get_tty_metrics(false)
  local outer = (vim.env.TMUX and vim.env.TMUX ~= "") and get_tmux_outer_env() or {}
  local raw_wid = vim.env.WINDOWID or outer.WINDOWID
  local alac_pad = (x11_padding == nil or x11_padding == "auto") and M.detect_alacritty_padding(false) or nil
  local winit_scale = tonumber(vim.env.WINIT_X11_SCALE_FACTOR)
  send_x11_command({
    action = "move",
    row = math.max(1, (screen_row or 1) + top_off),
    col = math.max(1, (screen_col or 1) + left_off),
    cols = cols,
    rows = rows,
    cell_w = metrics.cell_w,
    cell_h = metrics.cell_h,
    has_pixel_size = metrics.has_pixel_size == true,
    grid_w = metrics.xpixel,
    grid_h = metrics.ypixel,
    term_cols = math.max(1, tonumber(vim.o.columns) or metrics.cols or 80),
    term_rows = math.max(1, tonumber(vim.o.lines) or metrics.rows or 24),
    x11_padding = (type(x11_padding) == "table") and x11_padding or nil,
    alacritty_padding = alac_pad,
    scale_factor = winit_scale,
    window_id = tonumber(raw_wid) or 0,
  })
end

---Reposition an already-uploaded image on move/scroll without re-uploading PNG bytes where supported.
---@param proto string
---@param image_id integer
---@param screen_row integer
---@param screen_col integer
---@param cols integer
---@param rows integer
function M.reposition_kitty(proto, image_id, screen_row, screen_col, cols, rows)
  if proto ~= "kitty" then
    return
  end
  local top_off, left_off = 0, 0
  if vim.env.TMUX and vim.env.TMUX ~= "" then
    top_off, left_off = get_tmux_pane_offset()
  end
  M.write_tty(M.encode_kitty_place(image_id, screen_row + top_off, screen_col + left_off, cols, rows))
end

---Clear/hide an active image for `protocol` and `image_id`.
---@param protocol NuxifierGraphicsProtocol | nil
---@param image_id integer | nil
function M.clear(protocol, image_id)
  local proto = M.detect_protocol(protocol)
  if (proto == "kitty" or proto == "kitty_unicode") and type(image_id) == "number" and image_id > 0 then
    M.write_tty(M.encode_kitty_delete(image_id))
  elseif proto == "x11" then
    send_x11_command({ action = "hide" })
  end
end

---Terminate background X11 worker, remove temporary PNGs, and close `/dev/tty` fd.
function M.shutdown()
  if x11_proc_state then
    local st = x11_proc_state
    x11_proc_state = nil
    if st.stdin and not st.stdin:is_closing() then
      pcall(function()
        st.stdin:write('{"action":"quit"}\n')
      end)
    end
    close_handle(st.stdin)
    if type(st.pid) == "number" and st.pid > 1 then
      pcall(vim.uv.kill, -st.pid, "sigterm")
      pcall(vim.uv.kill, st.pid, "sigterm")
    end
    close_handle(st.proc)
  end
  if tty_fd then
    pcall(vim.uv.fs_close, tty_fd)
    tty_fd = nil
  end
  cached_metrics = nil
  tmux_env_cache = nil
  tmux_offset_cache = nil
  alacritty_pad_cache = { checked = false, value = nil }
end

return M
