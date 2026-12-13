local T = _G.nuxifier_test
local terminal = require("nuxifier.math.terminal")

T.describe("math.terminal graphics protocol detection, sizing, and encoders", function()
  T.it("auto-detects x11 for Alacritty on X11 and native protocols for Kitty, Ghostty, WezTerm, Konsole, iTerm2, foot", function()
    -- Alacritty with TERM=xterm-256color on X11 (the target host setup)
    if terminal.is_x11_cairo_available() then
      T.assert.eq(terminal.detect_protocol("auto", { TERM = "xterm-256color", DISPLAY = ":0", WINDOWID = "12345" }), "x11")
    end

    T.assert.eq(terminal.detect_protocol("auto", { TERM = "xterm-kitty", KITTY_WINDOW_ID = "1" }), "kitty")
    T.assert.eq(terminal.detect_protocol("auto", { TERM = "xterm-ghostty" }), "kitty")
    T.assert.eq(terminal.detect_protocol("auto", { TERM = "xterm-256color", WEZTERM_PANE = "0" }), "kitty")
    T.assert.eq(terminal.detect_protocol("auto", { TERM = "xterm-256color", KONSOLE_VERSION = "221203" }), "kitty")
    T.assert.eq(terminal.detect_protocol("auto", { TERM = "xterm-256color", ITERM_SESSION_ID = "w0t0p0" }), "iterm2")
    if vim.fn.executable("chafa") == 1 then
      T.assert.eq(terminal.detect_protocol("auto", { TERM = "foot" }), "sixel")
    end
    T.assert.eq(terminal.detect_protocol("auto", { TERM = "dumb" }), "none")
  end)

  T.it("computes clamped box cell dimensions preserving aspect ratio", function()
    local metrics = { rows = 50, cols = 160, xpixel = 1600, ypixel = 1000, cell_w = 10, cell_h = 20 }
    local c1, r1 = terminal.compute_box_cells(180, 45, 72, 14, metrics)
    T.assert.eq(c1, 19)
    T.assert.eq(r1, 3)

    -- Oversized formula scales proportionally within 40 cols x 10 rows
    local c2, r2 = terminal.compute_box_cells(1200, 300, 40, 10, metrics)
    T.assert.eq(c2, 40)
    T.assert.truthy(r2 <= 10 and r2 >= 5)
  end)

  T.it("encodes Kitty q=2 chunked uploads, placements, deletes, Unicode placeholders, iTerm2, and tmux DCS", function()
    local big_payload = string.rep("PNGDATA!", 900) -- 7200 bytes -> > 4096 base64 bytes (2+ chunks)
    local up = terminal.encode_kitty_upload(42, big_payload)
    T.assert.match(up, "\27_Ga=t,f=100,i=42,q=2,m=1;")
    T.assert.match(up, "\27_Gm=0,q=2;")

    local place = terminal.encode_kitty_place(42, 8, 15, 24, 3)
    T.assert.match(place, "\27%[8;15H\27_Ga=p,i=42,p=1,c=24,r=3,C=1,q=2;\27\\")

    local del = terminal.encode_kitty_delete(42)
    T.assert.eq(del, "\27_Ga=d,d=I,i=42,q=2;\27\\")

    local grid = terminal.build_unicode_placeholder_lines(5, 2)
    T.assert.eq(#grid, 2)
    T.assert.truthy(#grid[1] > 15)

    local it = terminal.encode_iterm2_place("ABC", 4, 9, 12, 2)
    T.assert.match(it, "\27%[4;9H\27%]1337;File=inline=1;size=3;width=12;height=2;")

    local wrapped = terminal.wrap_tmux_passthrough(del)
    T.assert.eq(wrapped, "\27Ptmux;\27\27_Ga=d,d=I,i=42,q=2;\27\27\\\27\\")
  end)

  T.it("dispatches X11 show and hide JSON commands with atomic PNG staging", function()
    local captured = {}
    terminal.set_x11_sender(function(cmd)
      table.insert(captured, cmd)
    end)

    local tmp_dir = vim.fn.tempname()
    vim.fn.mkdir(tmp_dir, "p")

    terminal.display({
      protocol = "x11",
      image_id = 7,
      png_bytes = "\137PNG\r\n\26\nFAKE",
      width_px = 120,
      height_px = 40,
      screen_row = 6,
      screen_col = 12,
      cols = 14,
      rows = 2,
      bg_hex = "1e1e2e",
      scratch_dir = tmp_dir,
    })
    terminal.clear("x11", 7)
    terminal.set_x11_sender(nil)

    T.assert.eq(#captured, 2)
    T.assert.eq(captured[1].action, "show")
    T.assert.eq(captured[1].row, 6)
    T.assert.eq(captured[1].col, 12)
    T.assert.eq(captured[1].cols, 14)
    T.assert.eq(captured[1].rows, 2)
    T.assert.truthy(vim.uv.fs_stat(captured[1].png_path) ~= nil)
    T.assert.eq(captured[2].action, "hide")

    vim.fn.delete(tmp_dir, "rf")
  end)

  T.it("parses Alacritty window padding and computes exact X11 pixel rects in x11_worker.lua", function()
    local p1 = terminal.parse_alacritty_padding_toml([[
[window]
decorations = "None"
[window.padding]
x = 10
y = 6
]])
    T.assert.eq(p1, { x = 10, y = 6, dynamic = false })

    local p2 = terminal.parse_alacritty_padding_toml([[
[window]
dynamic_padding = true
padding = { x = 8, y = 4 }
]])
    T.assert.eq(p2, { x = 8, y = 4, dynamic = true })

    local worker_path = vim.fs.normalize(vim.fs.joinpath(vim.fn.getcwd(), "lua", "nuxifier", "math", "x11_worker.lua"))
    local prog = (vim.v.progpath and vim.v.progpath ~= "") and vim.v.progpath or "nvim"

    local function eval_rect(cmd, attr)
      local json_arg = vim.json.encode({ cmd = cmd, attr = attr })
      local res = vim
        .system({ prog, "-u", "NONE", "-i", "NONE", "--headless", "-l", worker_path, "--compute-rect", json_arg }, {
          text = true,
          timeout = 5000,
        })
        :wait(5000)
      T.assert.eq(res.code, 0, "x11_worker --compute-rect failed: " .. tostring(res.stderr))
      return vim.json.decode(vim.trim(res.stdout))
    end

    -- 1. Alacritty 2560x1600 @ 169 DPI (scale=169/96), dynamic=false, padding={10,6}, cell=20x45,
    --    even with a large bottom remainder (1600 - 1530 = 70 px), pad_y stays floor(6 * 169/96) = 10 px!
    local r1 = eval_rect({
      row = 10,
      col = 14,
      cols = 12,
      rows = 3,
      cell_w = 20,
      cell_h = 45,
      has_pixel_size = true,
      grid_w = 2520,
      grid_h = 1530,
      term_cols = 126,
      term_rows = 34,
      alacritty_padding = { x = 10, y = 6, dynamic = false },
      scale_factor = 169.0 / 96.0,
    }, { width = 2560, height = 1600 })
    T.assert.eq(r1.x, 17 + 13 * 20)
    T.assert.eq(r1.y, 10 + 9 * 45)
    T.assert.eq(r1.width, 12 * 20)
    T.assert.eq(r1.height, 3 * 45)

    -- 2. Alacritty dynamic_padding=true splits leftover symmetrically.
    local r2 = eval_rect({
      row = 5,
      col = 8,
      cols = 10,
      rows = 2,
      cell_w = 20,
      cell_h = 45,
      has_pixel_size = true,
      grid_w = 2520,
      grid_h = 1530,
      alacritty_padding = { x = 10, y = 6, dynamic = true },
    }, { width = 2560, height = 1600 })
    T.assert.eq(r2.x, 20 + 7 * 20)
    T.assert.eq(r2.y, 35 + 4 * 45)

    -- 3. Explicit user x11_padding override.
    local r3 = eval_rect({
      row = 3,
      col = 4,
      cols = 10,
      rows = 2,
      cell_w = 20,
      cell_h = 45,
      has_pixel_size = true,
      grid_w = 2520,
      grid_h = 1575,
      x11_padding = { 24, 12 },
    }, { width = 2560, height = 1600 })
    T.assert.eq(r3.x, 24 + 3 * 20)
    T.assert.eq(r3.y, 12 + 2 * 45)

    -- 4. Missing TIOCGWINSZ pixel size falls back to attr.width/term_cols and attr.height/term_rows (not 10x20).
    local r4 = eval_rect({
      row = 4,
      col = 6,
      cols = 10,
      rows = 2,
      cell_w = 10,
      cell_h = 20,
      has_pixel_size = false,
      grid_w = 0,
      grid_h = 0,
      term_cols = 128,
      term_rows = 32,
    }, { width = 2560, height = 1600 })
    T.assert.eq(r4.x, 5 * 20)
    T.assert.eq(r4.y, 3 * 50)
    T.assert.eq(r4.width, 10 * 20)
    T.assert.eq(r4.height, 2 * 50)
  end)

  T.it("reads real TIOCGWINSZ cell pixels, writes to PTY, and aligns preview box inside live interactive nvim TUI", function()
    if vim.fn.executable("python3") ~= 1 then
      return
    end

    local cwd = vim.fn.getcwd()
    local prog = (vim.v.progpath and vim.v.progpath ~= "") and vim.v.progpath or "nvim"
    local tmp_dir = vim.fn.tempname()
    vim.fn.mkdir(tmp_dir, "p")
    local report_path = vim.fs.joinpath(tmp_dir, "pty_report.json")
    local tex_path = vim.fs.joinpath(tmp_dir, "pty_sample.tex")
    local resize_flag = vim.fs.joinpath(tmp_dir, "do_resize")
    local resized_done = vim.fs.joinpath(tmp_dir, "resized_ok")

    local tex_lines = {
      "\\documentclass{article}",
      "\\usepackage{amsmath,amssymb}",
      "\\begin{document}",
    }
    for i = 1, 20 do
      table.insert(tex_lines, "Filler line " .. tostring(i))
    end
    table.insert(tex_lines, "Moreover $e^{ikx} = \\int_{0}^{2\\pi")
    table.insert(tex_lines, "\\end{document}")
    local fd_tex = assert(vim.uv.fs_open(tex_path, "w", 420))
    vim.uv.fs_write(fd_tex, table.concat(tex_lines, "\n") .. "\n", 0)
    vim.uv.fs_close(fd_tex)

    local lua_script = vim.fs.joinpath(tmp_dir, "run_in_tui.lua")
    local lua_code = string.format(
      [[
vim.opt.rtp:prepend(%q)
local nuxifier = require("nuxifier")
local math_preview = require("nuxifier.math")
local terminal = require("nuxifier.math.terminal")
local ui = require("nuxifier.math.ui")

local captured_x11 = {}
terminal.set_x11_sender(function(cmd)
  table.insert(captured_x11, cmd)
end)

nuxifier.setup({
  shadow = { prefer_shm = false, fallback_dir = %q },
  math_preview = {
    enabled = true,
    protocol = "x11",
    debounce_ms = 0,
    dpi = 220,
  },
})

local m1 = terminal.get_tty_metrics(true)
local resolved_pty = terminal.resolve_tty_path()

-- Verify write_tty delivers raw bytes straight to the live TUI PTY even from detached nvim --embed.
terminal.write_tty("NUX_PTY_WRITE_MARKER", false)

vim.cmd.edit(vim.fn.fnameescape(%q))
local buf = vim.api.nvim_get_current_buf()
vim.bo[buf].filetype = "tex"
local target_row = 24
local line_text = vim.api.nvim_buf_get_lines(buf, target_row - 1, target_row, false)[1] or ""
vim.o.virtualedit = "onemore"
vim.api.nvim_win_set_cursor(0, { target_row, #line_text })
vim.cmd("redraw")

local done = false
local shown_ok = false
math_preview.trigger(buf, true, "i", function(shown)
  shown_ok = shown
  done = true
end)
vim.wait(15000, function() return done end, 10)
local ui_st = ui.get_state()

-- Signal Python parent to apply TIOCSWINSZ resize (40x100, 2000x1600 -> 20x40 px cells).
local f_sig = io.open(%q, "w")
if f_sig then f_sig:write("go"); f_sig:close() end
vim.wait(4000, function()
  return vim.uv.fs_stat(%q) ~= nil
end, 10)
terminal.invalidate_metrics()
local m2 = terminal.get_tty_metrics(true)

local report = {
  resolved_pty = resolved_pty,
  m1 = m1,
  m2 = m2,
  shown_ok = shown_ok,
  ui_state = ui_st,
  x11_show = captured_x11[1],
}
local f_out = assert(io.open(%q, "w"))
f_out:write(vim.json.encode(report))
f_out:close()

math_preview.shutdown()
vim.cmd("qa!")
]],
      cwd,
      vim.fs.joinpath(tmp_dir, "shadow"),
      tex_path,
      resize_flag,
      resized_done,
      report_path
    )
    local fd_lua = assert(vim.uv.fs_open(lua_script, "w", 420))
    vim.uv.fs_write(fd_lua, lua_code, 0)
    vim.uv.fs_close(fd_lua)

    local py_driver = [[
import fcntl, os, pty, select, signal, struct, subprocess, sys, termios, time

nvim_bin, lua_script, resize_flag, resized_done = sys.argv[1:5]
master, slave = pty.openpty()
# Initial 169-DPI Alacritty geometry: 35 rows x 126 cols, 2520x1575 px (exact 20x45 cells).
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 35, 126, 2520, 1575))

def setup_ctty():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)

env = dict(os.environ)
env["TERM"] = "xterm-256color"
env["DISPLAY"] = ":0"

proc = subprocess.Popen(
    [nvim_bin, "-u", "NONE", "-i", "NONE", "-c", f"luafile {lua_script}"],
    stdin=slave,
    stdout=slave,
    stderr=slave,
    preexec_fn=setup_ctty,
    close_fds=True,
    env=env,
)
os.close(slave)

captured = bytearray()
did_resize = False
deadline = time.time() + 20.0
while time.time() < deadline:
    if not did_resize and os.path.exists(resize_flag):
        fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 100, 2000, 1600))
        try:
            os.killpg(proc.pid, signal.SIGWINCH)
        except OSError:
            pass
        with open(resized_done, "w") as fp:
            fp.write("ok")
        did_resize = True

    r, _, _ = select.select([master], [], [], 0.05)
    if r:
        try:
            chunk = os.read(master, 8192)
            if chunk:
                captured.extend(chunk)
        except OSError:
            break
    if proc.poll() is not None and not r:
        break

if proc.poll() is None:
    proc.terminate()
    proc.wait(timeout=3)
os.close(master)

saw_marker = b"NUX_PTY_WRITE_MARKER" in captured
print("SAW_MARKER=" + ("1" if saw_marker else "0"))
sys.exit(0 if (proc.returncode == 0 and saw_marker) else 1)
]]

    local py_res = vim
      .system({ "python3", "-c", py_driver, prog, lua_script, resize_flag, resized_done }, {
        text = true,
        timeout = 25000,
      })
      :wait(25000)

    local report_raw = nil
    local rf = io.open(report_path, "r")
    if rf then
      report_raw = rf:read("*a")
      rf:close()
    end
    vim.fn.delete(tmp_dir, "rf")

    T.assert.eq(py_res.code, 0, "PTY integration driver failed: " .. tostring(py_res.stdout) .. tostring(py_res.stderr))
    T.assert.match(py_res.stdout or "", "SAW_MARKER=1")
    T.assert.truthy(report_raw and report_raw ~= "", "expected PTY integration JSON report")

    local rep = vim.json.decode(report_raw)
    T.assert.match(rep.resolved_pty, "^/dev/pts/")
    T.assert.eq(rep.m1.has_pixel_size, true)
    T.assert.eq(rep.m1.rows, 35)
    T.assert.eq(rep.m1.cols, 126)
    T.assert.eq(rep.m1.xpixel, 2520)
    T.assert.eq(rep.m1.ypixel, 1575)
    T.assert.eq(rep.m1.cell_w, 20)
    T.assert.eq(rep.m1.cell_h, 45)

    -- Live rendered preview inside real TUI must use the real 20x45 cell metrics and match the float interior!
    T.assert.eq(rep.shown_ok, true)
    T.assert.truthy(rep.x11_show ~= nil)
    T.assert.eq(rep.x11_show.action, "show")
    T.assert.eq(rep.x11_show.has_pixel_size, true)
    T.assert.eq(rep.x11_show.cell_w, 20)
    T.assert.eq(rep.x11_show.cell_h, 45)
    T.assert.eq(rep.x11_show.grid_w, 2520)
    T.assert.eq(rep.x11_show.grid_h, 1575)
    T.assert.eq(rep.x11_show.term_cols, 126)
    T.assert.eq(rep.x11_show.term_rows, 35)
    T.assert.eq(rep.x11_show.row, rep.ui_state.interior_row1)
    T.assert.eq(rep.x11_show.col, rep.ui_state.interior_col1)
    T.assert.eq(rep.x11_show.cols, rep.ui_state.cols)
    T.assert.eq(rep.x11_show.rows, rep.ui_state.rows)

    -- After TIOCSWINSZ resize to 40x100 (2000x1600 px), refreshed cell metrics reflect 20x40!
    T.assert.eq(rep.m2.has_pixel_size, true)
    T.assert.eq(rep.m2.rows, 40)
    T.assert.eq(rep.m2.cols, 100)
    T.assert.eq(rep.m2.cell_w, 20)
    T.assert.eq(rep.m2.cell_h, 40)
  end)
end)
