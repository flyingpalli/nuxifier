local T = _G.nuxifier_test
local compiler = require("nuxifier.compiler")
local config = require("nuxifier.config")
local math_preview = require("nuxifier.math")
local renderer = require("nuxifier.math.renderer")
local terminal = require("nuxifier.math.terminal")
local nuxifier = require("nuxifier")
local shortcuts = require("nuxifier.shortcuts")

local FIXTURE_DIR = vim.fs.normalize(vim.fs.joinpath(vim.fn.getcwd(), "tests", "fixtures", "sample_project"))

local function copy_tree(src, dst)
  vim.fn.mkdir(dst, "p")
  local handle = assert(vim.uv.fs_scandir(src))
  while true do
    local name, entry_type = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    local s_path = vim.fs.joinpath(src, name)
    local d_path = vim.fs.joinpath(dst, name)
    if entry_type == "directory" then
      copy_tree(s_path, d_path)
    elseif entry_type == "file" then
      assert(vim.uv.fs_copyfile(s_path, d_path))
    end
  end
end

T.describe("math_preview Insert-mode floating UI, auto-attach, and lifecycle", function()
  T.it("enables Insert-only gray-box math preview automatically by default and registers commands", function()
    config.reset()
    local cfg = nuxifier.setup({})
    T.assert.eq(cfg.math_preview.enabled, true)
    T.assert.eq(cfg.math_preview.show_in_insert, true)
    T.assert.eq(cfg.math_preview.show_in_normal, false)
    T.assert.eq(cfg.math_preview.placeholder, "box")
    T.assert.eq(cfg.math_preview.disable_cmp_in_math, true)
    T.assert.eq(cfg.math_preview.x11_padding, "auto")

    local custom = nuxifier.setup({ math_preview = { x11_padding = { 17, 10 } } })
    T.assert.eq(custom.math_preview.x11_padding, { 17, 10 })
    T.assert.errors(function()
      nuxifier.setup({ math_preview = { x11_padding = { -1, 10 } } })
    end, "x11_padding")
    nuxifier.setup({})

    local cmds = vim.api.nvim_get_commands({})
    T.assert.truthy(cmds.NuxifierMathPreviewStart ~= nil)
    T.assert.truthy(cmds.NuxifierMathPreviewStop ~= nil)
    T.assert.truthy(cmds.NuxifierMathPreviewToggle ~= nil)
    T.assert.eq(nuxifier.status().math_preview_active, true)
  end)

  T.it("auto-attaches on FileType tex without :NuxifierStart, renders unclosed $ in X11 mode, and hides on closing $ or InsertLeave", function()
    compiler.reset()
    math_preview.shutdown()
    config.reset()

    local tmp_proj = vim.fn.tempname()
    local tmp_shadow = vim.fn.tempname()
    copy_tree(FIXTURE_DIR, tmp_proj)

    local x11_events = {}
    terminal.set_x11_sender(function(cmd)
      table.insert(x11_events, cmd)
    end)

    nuxifier.setup({
      shadow = {
        prefer_shm = false,
        fallback_dir = tmp_shadow,
      },
      math_preview = {
        enabled = true,
        protocol = "x11",
        debounce_ms = 20,
      },
    })

    local main_tex = vim.fs.joinpath(tmp_proj, "main.tex")
    vim.cmd.edit(vim.fn.fnameescape(main_tex))
    local buf = vim.api.nvim_get_current_buf()
    vim.bo[buf].filetype = "tex"

    -- Verify FileType tex auto-attached global math_preview hooks directly even though :NuxifierStart was not called!
    T.assert.eq(nuxifier.status(buf).active, false)
    T.assert.eq(math_preview.get_state().global_hooks_active, true)

    -- Insert an unclosed formula line using custom macros (\R, \inner{u) on line 24
    local target_line = 24
    local unclosed_line = "Live test $\\int_{\\R^n} \\inner{u"
    vim.api.nvim_buf_set_lines(buf, target_line - 1, target_line, false, { unclosed_line })
    vim.api.nvim_win_set_cursor(0, { target_line, #unclosed_line })

    local done = false
    local was_shown = false
    math_preview.trigger(buf, true, "i", function(shown)
      was_shown = shown
      done = true
    end)

    local ok_wait = vim.wait(15000, function()
      return done
    end, 10)
    T.assert.truthy(ok_wait, "timed out waiting for live math UI render")
    T.assert.eq(was_shown, true)

    local st = math_preview.get_state()
    T.assert.eq(st.visible, true)
    T.assert.eq(st.protocol, "x11")
    T.assert.truthy(st.win and vim.api.nvim_win_is_valid(st.win))
    T.assert.truthy(#x11_events >= 1 and x11_events[#x11_events].action == "show")
    local w_px, h_px = renderer.parse_png_dimensions(
      (function()
        local f = assert(io.open(x11_events[#x11_events].png_path, "rb"))
        local d = f:read("*a")
        f:close()
        return d
      end)()
    )
    T.assert.truthy((w_px or 0) > 20 and (h_px or 0) > 10)

    -- Verify lightweight X11 "move" command fires when viewport scrolls (same formula shifts screen row without re-rendering PNG)!
    local ui = require("nuxifier.math.ui")
    local orig_row1 = ui.get_state().interior_row1
    local count_before_move = #x11_events
    vim.fn.winrestview({ topline = 12, lnum = target_line, col = #unclosed_line })
    local moved_done = false
    math_preview.trigger(buf, true, "i", function()
      moved_done = true
    end)
    vim.wait(10000, function()
      return moved_done
    end, 10)
    T.assert.truthy(#x11_events > count_before_move, "expected X11 move event after viewport scroll")
    T.assert.eq(x11_events[#x11_events].action, "move")
    T.assert.truthy(ui.get_state().interior_row1 ~= orig_row1)
    T.assert.eq(x11_events[#x11_events].row, ui.get_state().interior_row1)

    -- Typing the closing `$` (in Insert mode cursor sits at byte `#closed_line`, emulated via virtualedit=onemore in headless Normal mode)
    local prev_ve = vim.o.virtualedit
    vim.o.virtualedit = "onemore"
    local closed_line = "Live test $\\int_{\\R^n} \\inner{u}{v}$"
    vim.api.nvim_buf_set_lines(buf, target_line - 1, target_line, false, { closed_line })
    vim.api.nvim_win_set_cursor(0, { target_line, #closed_line })
    math_preview.trigger(buf, false, "i")
    vim.o.virtualedit = prev_ve

    T.assert.eq(math_preview.get_state().visible, false)
    T.assert.eq(x11_events[#x11_events].action, "hide")

    -- Re-open inside closed formula in Insert mode, then fire InsertLeave autocmd -> must hide immediately!
    vim.api.nvim_win_set_cursor(0, { target_line, #"Live test $\\int" })
    local done2 = false
    math_preview.trigger(buf, true, "i", function()
      done2 = true
    end)
    vim.wait(10000, function()
      return done2
    end, 10)
    T.assert.eq(math_preview.get_state().visible, true)

    vim.api.nvim_exec_autocmds("InsertLeave", { buffer = buf })
    T.assert.eq(math_preview.get_state().visible, false)
    T.assert.eq(x11_events[#x11_events].action, "hide")

    terminal.set_x11_sender(nil)
    math_preview.shutdown()
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    vim.fn.delete(tmp_proj, "rf")
    vim.fn.delete(tmp_shadow, "rf")
    config.reset()
  end)

  T.it("emits Kitty q=2 upload/place/delete packets and defers compile_in_insert while math is unclosed", function()
    compiler.reset()
    math_preview.shutdown()
    config.reset()

    local tmp_proj = vim.fn.tempname()
    local tmp_shadow = vim.fn.tempname()
    copy_tree(FIXTURE_DIR, tmp_proj)

    local tty_chunks = {}
    terminal.set_tty_writer(function(payload)
      table.insert(tty_chunks, payload)
    end)

    nuxifier.setup({
      compile_in_insert = true,
      debounce_ms = 80,
      viewer = { name = "none", auto_open = false },
      shortcuts = { enabled = true },
      shadow = {
        prefer_shm = false,
        fallback_dir = tmp_shadow,
      },
      math_preview = {
        enabled = true,
        protocol = "kitty",
        debounce_ms = 10,
        defer_full_build_on_unclosed = true,
      },
    })

    local main_tex = vim.fs.joinpath(tmp_proj, "main.tex")
    vim.cmd.edit(vim.fn.fnameescape(main_tex))
    local buf = vim.api.nvim_get_current_buf()
    vim.bo[buf].filetype = "tex"

    nuxifier.start(buf)

    -- Verify optional <localleader>nm shortcut attached
    local nm = vim.api.nvim_buf_call(buf, function()
      return vim.fn.maparg("<localleader>nm", "n", false, true)
    end)
    T.assert.truthy(type(nm) == "table" and nm.lhs ~= nil and nm.lhs ~= "")

    -- Put cursor at end of an unclosed `$x + \frac{1` formula and fire TextChangedI:
    -- full shadow compiler must stay idle (deferred) while math preview renders Kitty packets!
    local row = 24
    local text_unclosed = "Check $x + \\frac{1"
    vim.api.nvim_buf_set_lines(buf, row - 1, row, false, { text_unclosed })
    vim.api.nvim_win_set_cursor(0, { row, #text_unclosed })

    -- In headless mode nvim_get_mode().mode is "n", while has_unclosed_math_at_cursor works in both "n" and "i"
    -- for unclosed trailing `$x + \frac{1`!
    T.assert.eq(math_preview.has_unclosed_math_at_cursor(buf), true)
    vim.api.nvim_exec_autocmds("TextChangedI", { buffer = buf })
    T.assert.eq(nuxifier.status(buf).state, "idle", "compile_in_insert must defer while math is unclosed")

    local done = false
    math_preview.trigger(buf, true, "i", function()
      done = true
    end)
    vim.wait(15000, function()
      return done
    end, 10)
    T.assert.eq(math_preview.get_state().visible, true)

    local combined_show = table.concat(tty_chunks)
    T.assert.match(combined_show, "\27_Ga=t,f=100,i=%d+,q=2")
    T.assert.match(combined_show, "\27_Ga=p,i=%d+,p=1,c=%d+,r=%d+,C=1,q=2;\27\\")

    -- Toggle off via :NuxifierMathPreviewToggle -> hides float and sends Kitty delete packet
    tty_chunks = {}
    vim.cmd("NuxifierMathPreviewToggle")
    T.assert.eq(nuxifier.status(buf).math_preview_active, false)
    T.assert.eq(math_preview.get_state().visible, false)
    T.assert.match(table.concat(tty_chunks), "\27_Ga=d,d=I,i=%d+,q=2;\27\\")

    nuxifier.stop(buf)
    terminal.set_tty_writer(nil)
    math_preview.shutdown()
    shortcuts.reset()
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    vim.fn.delete(tmp_proj, "rf")
    vim.fn.delete(tmp_shadow, "rf")
    config.reset()
  end)

  T.it("grows the live Neovim float window width, height, and upward row anchor as the formula grows", function()
    compiler.reset()
    math_preview.shutdown()
    config.reset()

    local tmp_proj = vim.fn.tempname()
    local tmp_shadow = vim.fn.tempname()
    copy_tree(FIXTURE_DIR, tmp_proj)

    local x11_events = {}
    terminal.set_x11_sender(function(cmd)
      table.insert(x11_events, cmd)
    end)

    nuxifier.setup({
      shadow = { prefer_shm = false, fallback_dir = tmp_shadow },
      math_preview = { enabled = true, protocol = "x11", debounce_ms = 0, dpi = 220 },
    })

    local main_tex = vim.fs.joinpath(tmp_proj, "main.tex")
    vim.cmd.edit(vim.fn.fnameescape(main_tex))
    local buf = vim.api.nvim_get_current_buf()
    vim.bo[buf].filetype = "tex"

    local prev_ve = vim.o.virtualedit
    vim.o.virtualedit = "onemore"
    local target_line = 24

    local function render_line(text)
      vim.api.nvim_buf_set_lines(buf, target_line - 1, target_line, false, { text })
      vim.api.nvim_win_set_cursor(0, { target_line, #text })
      local done = false
      math_preview.trigger(buf, true, "i", function()
        done = true
      end)
      local ok = vim.wait(15000, function()
        return done
      end, 5)
      T.assert.truthy(ok, "timed out rendering growing formula: " .. text)
      local st = math_preview.get_state()
      T.assert.eq(st.visible, true)
      T.assert.truthy(st.win and vim.api.nvim_win_is_valid(st.win))
      return st, vim.api.nvim_win_get_width(st.win), vim.api.nvim_win_get_height(st.win), vim.api.nvim_win_get_position(st.win)
    end

    local st1, w1, h1, pos1 = render_line("Grow $x")
    T.assert.eq(w1, st1.cols)
    T.assert.eq(h1, st1.rows)
    T.assert.eq(pos1[1], st1.editor_row0)

    local st2, w2, h2, pos2 = render_line("Grow $x + y + \\frac{1}{2}")
    T.assert.eq(w2, st2.cols)
    T.assert.eq(h2, st2.rows)
    T.assert.eq(pos2[1], st2.editor_row0)
    T.assert.truthy(w2 > w1, "float width must grow as formula widens")
    T.assert.truthy(h2 >= h1, "float height must grow for fractions")

    local st3, w3, h3, pos3 = render_line("Grow $x + y + \\frac{1}{2} + \\int_{0}^{2\\pi} e^{ikx} dx")
    T.assert.eq(w3, st3.cols)
    T.assert.eq(h3, st3.rows)
    T.assert.eq(pos3[1], st3.editor_row0)
    T.assert.truthy(w3 > w2, "float width must keep growing for longer formula")
    T.assert.truthy(h3 > h1, "float height must grow for tall integrals")
    T.assert.truthy(pos3[1] < pos1[1], "float top row must move upward as height grows above formula")
    T.assert.eq(x11_events[#x11_events].cols, w3)
    T.assert.eq(x11_events[#x11_events].rows, h3)

    vim.o.virtualedit = prev_ve
    terminal.set_x11_sender(nil)
    math_preview.shutdown()
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    vim.fn.delete(tmp_proj, "rf")
    vim.fn.delete(tmp_shadow, "rf")
    config.reset()
  end)

  T.it("lazily disables nvim-cmp inside LaTeX math spans without breaking prose or snippet completions", function()
    compiler.reset()
    math_preview.shutdown()
    config.reset()

    local orig_cmp = package.loaded["cmp"]
    local orig_cmp_cfg = package.loaded["cmp.config"]
    package.loaded["cmp"] = nil
    package.loaded["cmp.config"] = nil

    local tmp_proj = vim.fn.tempname()
    copy_tree(FIXTURE_DIR, tmp_proj)

    -- Setup runs before lazy.nvim loads nvim-cmp on InsertEnter; must not force-load cmp.
    nuxifier.setup({ math_preview = { enabled = true, disable_cmp_in_math = true } })
    T.assert.eq(package.loaded["cmp"], nil)

    -- Simulate nvim-cmp loading on InsertEnter with existing tex filetype sources.
    local mock_cmp_cfg = {
      global = {
        enabled = function()
          return true
        end,
      },
      filetypes = {
        tex = {
          sources = { { name = "luasnip" }, { name = "nvim_lsp" } },
          revision = 1,
        },
      },
    }
    local popup_visible = false
    local close_calls = 0
    local mock_cmp = {
      visible = function()
        return popup_visible
      end,
      close = function()
        close_calls = close_calls + 1
        popup_visible = false
        return true
      end,
      setup = {
        filetype = function(fts, cfg_tbl)
          local list = type(fts) == "table" and fts or { fts }
          for _, ft in ipairs(list) do
            local rev = (mock_cmp_cfg.filetypes[ft] or {}).revision or 1
            mock_cmp_cfg.filetypes[ft] = cfg_tbl
            mock_cmp_cfg.filetypes[ft].revision = rev + 1
          end
        end,
      },
    }
    package.loaded["cmp.config"] = mock_cmp_cfg
    package.loaded["cmp"] = mock_cmp

    local main_tex = vim.fs.joinpath(tmp_proj, "main.tex")
    vim.cmd.edit(vim.fn.fnameescape(main_tex))
    local buf = vim.api.nvim_get_current_buf()
    vim.bo[buf].filetype = "tex"

    local prev_ve = vim.o.virtualedit
    vim.o.virtualedit = "onemore"
    local row = 24

    -- Trigger InsertEnter to attach the lazy cmp guard.
    vim.api.nvim_exec_autocmds("InsertEnter", { buffer = buf })
    vim.wait(30, function()
      return type(mock_cmp_cfg.filetypes.tex.enabled) == "function"
    end, 5)

    local tex_ft = mock_cmp_cfg.filetypes.tex
    T.assert.eq(type(tex_ft.enabled), "function")
    T.assert.eq(#tex_ft.sources, 2, "existing filetype sources must be preserved")

    local function check_cmp_enabled(text, col)
      vim.api.nvim_buf_set_lines(buf, row - 1, row, false, { text })
      vim.api.nvim_win_set_cursor(0, { row, col or #text })
      return tex_ft.enabled()
    end

    -- Prose and \begin{...} environment tag stay enabled for snippets and completions.
    T.assert.eq(check_cmp_enabled("Moreover bal"), true)
    T.assert.eq(check_cmp_enabled("\\begin{ali"), true)

    -- Immediately after bare `$`, first characters `$e`, and closed `$x$` interior must disable cmp.
    T.assert.eq(check_cmp_enabled("Moreover $"), false)
    T.assert.eq(check_cmp_enabled("Moreover $e"), false)
    T.assert.eq(check_cmp_enabled("Moreover $e^{ikx}$", #"Moreover $e^{ikx"), false)
    -- Right after closing `$` returns to prose -> enabled again!
    T.assert.eq(check_cmp_enabled("Moreover $e^{ikx}$"), true)

    -- Inside align environment body -> disabled.
    vim.api.nvim_buf_set_lines(buf, row - 1, row, false, { "\\begin{align}", "  x &= e", "\\end{align}" })
    vim.api.nvim_win_set_cursor(0, { row + 1, 8 })
    T.assert.eq(tex_ft.enabled(), false)

    -- If a completion popup was already visible when typing `$`, TextChangedI closes it immediately.
    vim.api.nvim_buf_set_lines(buf, row - 1, row + 2, false, { "Moreover $" })
    vim.api.nvim_win_set_cursor(0, { row, #"Moreover $" })
    popup_visible = true
    vim.api.nvim_exec_autocmds("TextChangedI", { buffer = buf })
    T.assert.eq(popup_visible, false)
    T.assert.truthy(close_calls >= 1)

    -- Setting disable_cmp_in_math = false re-enables cmp inside math immediately.
    nuxifier.setup({ math_preview = { enabled = true, disable_cmp_in_math = false } })
    T.assert.eq(check_cmp_enabled("Moreover $e"), true)

    vim.o.virtualedit = prev_ve
    package.loaded["cmp"] = orig_cmp
    package.loaded["cmp.config"] = orig_cmp_cfg
    math_preview.shutdown()
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    vim.fn.delete(tmp_proj, "rf")
    config.reset()
  end)
end)
