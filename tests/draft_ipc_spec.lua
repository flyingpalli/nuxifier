local lua_assert = assert
local t = _G.nuxifier_test
local describe, it, assert = t.describe, t.it, t.assert

local nuxifier = require("nuxifier")
local config = require("nuxifier.config")
local draft_ipc = require("nuxifier.draft_ipc")
local math_preview = require("nuxifier.math")
local math_terminal = require("nuxifier.math.terminal")
local partial = require("nuxifier.partial")
local root = require("nuxifier.root")
local shadow = require("nuxifier.shadow")

---@param path string
---@param lines string[]
local function write_lines(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fd = lua_assert(io.open(path, "wb"))
  fd:write(table.concat(lines, "\n") .. "\n")
  fd:close()
end

---@param timeout_ms integer
---@param pred fun(): boolean
---@param msg string
local function wait_until(timeout_ms, pred, msg)
  local ok = vim.wait(timeout_ms, pred, 10)
  assert.truthy(ok, "timed out after " .. tostring(timeout_ms) .. " ms: " .. msg)
end

---@param fn fun(ctx: { bufs: integer[], workspaces: NuxifierWorkspace[], tmp_dirs: string[] })
local function with_clean_env(fn)
  draft_ipc.reset()
  math_preview.shutdown()
  math_terminal.set_tty_writer(nil)
  math_terminal.set_x11_sender(nil)
  config.reset()
  nuxifier.setup({})

  local ctx = {
    bufs = {},
    workspaces = {},
    tmp_dirs = {},
  }

  local ok, err = pcall(fn, ctx)

  draft_ipc.reset()
  math_preview.shutdown()
  math_terminal.set_tty_writer(nil)
  math_terminal.set_x11_sender(nil)
  for _, b in ipairs(ctx.bufs) do
    if vim.api.nvim_buf_is_valid(b) then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  for _, ws in ipairs(ctx.workspaces) do
    pcall(shadow.cleanup, ws, true)
  end
  for _, d in ipairs(ctx.tmp_dirs) do
    pcall(vim.fn.delete, d, "rf")
  end
  config.reset()
  nuxifier.setup({})

  if not ok then
    error(err, 0)
  end
end

describe("Phase 6: persistent latex -ipc terminal draft preview", function()
  it("filters DVI-incompatible constructs and non-pdflatex engines cleanly", function()
    with_clean_env(function()
      local pdf_proj = { engine = "pdflatex", root_dir = "/tmp", main_tex = "/tmp/m.tex", jobname = "m", project_hash = "abc" }
      local lua_proj = { engine = "lualatex", root_dir = "/tmp", main_tex = "/tmp/m.tex", jobname = "m", project_hash = "def" }

      if vim.fn.executable("latex") == 1 and vim.fn.executable("dvipng") == 1 then
        assert.eq(draft_ipc.is_slice_dvi_compatible(pdf_proj, { "Hello $x^2 + y^2 = 1$." }), true)
        assert.eq(draft_ipc.is_slice_dvi_compatible(pdf_proj, { "\\begin{align} a &= b \\end{align}" }), true)
        assert.eq(draft_ipc.is_slice_dvi_compatible(pdf_proj, { "% \\begin{tikzpicture}" }), true)
      end

      local ok_lua = draft_ipc.is_slice_dvi_compatible(lua_proj, { "Hello" })
      assert.eq(ok_lua, false, "lualatex must skip draft_ipc")

      local ok_tikz = draft_ipc.is_slice_dvi_compatible(pdf_proj, { "\\begin{tikzpicture}", "\\draw (0,0)--(1,1);", "\\end{tikzpicture}" })
      assert.eq(ok_tikz, false, "tikzpicture must yield to PDF worker")

      local ok_tcb = draft_ipc.is_slice_dvi_compatible(pdf_proj, { "\\begin{tcolorbox}Hi\\end{tcolorbox}" })
      assert.eq(ok_tcb, false, "tcolorbox must yield to PDF worker")

      local ok_img = draft_ipc.is_slice_dvi_compatible(pdf_proj, { "\\includegraphics[width=0.5\\textwidth]{plot.pdf}" })
      assert.eq(ok_img, false, "PDF \\includegraphics must yield to PDF worker")
    end)
  end)

  it("renders paragraphs via persistent latex -ipc + dvipng --follow, recycles at max_pages, displays in terminal float, and coordinates with math_preview", function()
    if vim.fn.executable("latex") ~= 1 or vim.fn.executable("dvipng") ~= 1 then
      io.stdout:write("    [SKIP] latex or dvipng not installed\n")
      return
    end

    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)
      local proj_dir = vim.fs.joinpath(tmp, "draft_proj")
      local main_tex = vim.fs.joinpath(proj_dir, "main.tex")
      local doc_lines = {
        "\\documentclass{article}",
        "\\usepackage{amsmath,amssymb}",
        "\\newcommand{\\R}{\\mathbb{R}}",
        "\\begin{document}",
        "\\section{Introduction}",
        "",
        "Consider a smooth function $f : \\R^n \\to \\R$ with bounded gradient.",
        "We analyze the convergence rate in this paragraph.",
        "",
        "\\end{document}",
      }
      write_lines(main_tex, doc_lines)

      local cfg = nuxifier.setup({
        shadow = { prefer_shm = true },
        draft_ipc = {
          enabled = true,
          dpi = 150,
          max_pages = 450,
          protocol = "kitty",
          debounce_ms = 0,
        },
        viewer = { name = "none" },
      })
      assert.eq(cfg.draft_ipc.enabled, true)

      local buf = vim.api.nvim_create_buf(true, false)
      table.insert(ctx.bufs, buf)
      vim.api.nvim_buf_set_name(buf, main_tex)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, doc_lines)
      vim.bo[buf].filetype = "tex"
      vim.api.nvim_set_current_buf(buf)

      local project = lua_assert(root.detect(buf, cfg))
      local ws = lua_assert(shadow.ensure(project, cfg))
      table.insert(ctx.workspaces, ws)

      -- 1. Cold render boots persistent latex -ipc + dvipng --follow daemon.
      local slice1 = lua_assert(partial.find_enclosing_unit(doc_lines, 7, main_tex, "paragraph"))
      local r1 = nil
      draft_ipc.render_slice(project, ws, slice1, { max_pages = 3 }, function(res)
        r1 = res
      end)
      wait_until(15000, function()
        return r1 ~= nil
      end, "cold draft_ipc render should finish")

      assert.eq(r1.ok, true, "cold draft_ipc render failed: " .. tostring(r1.err))
      assert.truthy(r1.png_bytes ~= nil and r1.png_bytes:sub(1, 8) == "\137PNG\r\n\26\n", "must return valid PNG bytes")
      assert.truthy(r1.width_px and r1.width_px > 20)
      assert.truthy(r1.height_px and r1.height_px > 10)
      assert.eq(r1.page_num, 2, "page 1 is warmup, first rendered paragraph is page 2")

      -- 2. Second warm render on edited paragraph reuses persistent daemon fast!
      local slice2 = vim.deepcopy(slice1)
      slice2.lines = {
        "Consider a smooth function $f : \\R^n \\to \\R$ with Lipschitz gradient.",
        "The second warm draft update renders directly via DVI IPC.",
      }
      local r2 = nil
      draft_ipc.render_slice(project, ws, slice2, { max_pages = 3 }, function(res)
        r2 = res
      end)
      wait_until(5000, function()
        return r2 ~= nil
      end, "warm draft_ipc render should finish")

      assert.eq(r2.ok, true, "warm draft_ipc render failed: " .. tostring(r2.err))
      assert.eq(r2.page_num, 3)
      assert.truthy(r2.width_px and r2.width_px > 20)

      -- 3. Third render hits max_pages = 3 and recycles the daemon back to page 2 cleanly.
      local r3 = nil
      draft_ipc.render_slice(project, ws, slice1, { max_pages = 3 }, function(res)
        r3 = res
      end)
      wait_until(15000, function()
        return r3 ~= nil
      end, "recycled draft_ipc render should finish")
      assert.eq(r3.ok, true)
      assert.eq(r3.page_num, 2, "recycled daemon must reset page counter to 2")

      -- 4. Terminal float display via Kitty test sink + distinct image_id >= 2901 + math_preview coordination.
      local payloads = {}
      math_terminal.set_tty_writer(function(payload)
        table.insert(payloads, payload)
      end)

      -- Cursor on prose outside math (line 8, col 0): draft_ipc opens terminal float and emits Kitty graphics.
      vim.api.nvim_win_set_cursor(0, { 8, 0 })
      local shown_done = nil
      draft_ipc.schedule_preview(project, buf, cfg, function(shown)
        shown_done = shown
      end)
      wait_until(5000, function()
        return shown_done ~= nil
      end, "schedule_preview outside math should finish")

      assert.eq(shown_done, true, "draft preview should display in terminal float outside math")
      local st_vis = draft_ipc.get_state(project.project_hash)
      assert.eq(st_vis.visible, true)
      assert.truthy(st_vis.win ~= nil and vim.api.nvim_win_is_valid(st_vis.win))
      assert.truthy(st_vis.image_id >= 2901, "draft_ipc must use image_id range >= 2901 disjoint from math_ui")
      assert.truthy(#payloads > 0, "Kitty TTY writer must receive image escape payload")

      -- Cursor inside math span ($f : \R^n \to \R$ on line 7, col 32): draft_ipc must yield and hide!
      vim.api.nvim_win_set_cursor(0, { 7, 32 })
      local math_done = nil
      draft_ipc.schedule_preview(project, buf, cfg, function(shown)
        math_done = shown
      end)
      wait_until(5000, function()
        return math_done ~= nil
      end, "schedule_preview inside math should settle")
      assert.eq(math_done, false, "draft_ipc must yield when cursor is inside a math span")
      assert.eq(draft_ipc.get_state(project.project_hash).visible, false, "draft float must hide inside math")

      -- Toggle command :NuxifierDraftPreviewToggle toggles enabled state cleanly.
      vim.cmd("NuxifierDraftPreviewToggle")
      assert.eq(draft_ipc.is_enabled(), false)
      vim.cmd("NuxifierDraftPreviewToggle")
      assert.eq(draft_ipc.is_enabled(), true)

      draft_ipc.shutdown()
      assert.eq(draft_ipc.get_state(project.project_hash).daemon_alive, false)

      io.stdout:write(
        string.format(
          "    [INFO] draft_ipc timings: cold_boot+render=%.1f ms, warm_step=%.1f ms, recycled=%.1f ms\n",
          r1.duration_ms,
          r2.duration_ms,
          r3.duration_ms
        )
      )
      io.stdout:flush()
    end)
  end)
end)
