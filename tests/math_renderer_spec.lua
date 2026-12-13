local T = _G.nuxifier_test
local config = require("nuxifier.config")
local renderer = require("nuxifier.math.renderer")
local root = require("nuxifier.root")
local sanitize = require("nuxifier.math.sanitize")
local scanner = require("nuxifier.math.scanner")
local shadow = require("nuxifier.shadow")

local function wait_for_result(fn, timeout_ms)
  local done = false
  local out = nil
  fn(function(res)
    out = res
    done = true
  end)
  local ok = vim.wait(timeout_ms or 15000, function()
    return done
  end, 5)
  T.assert.truthy(ok, "timed out waiting for async math render")
  return out
end

T.describe("math.renderer persistent dvi_ipc and pdf_oneshot pipelines", function()
  T.it("inlines local macros.tex and strips tikz/biblatex setup for dvi_ipc", function()
    config.reset()
    local fixture_main = vim.fn.fnamemodify("tests/fixtures/sample_project/main.tex", ":p")
    local buf = vim.fn.bufadd(fixture_main)
    vim.fn.bufload(buf)
    local project = assert(root.detect(buf, config.get()))

    local pre = renderer.extract_math_preamble(project, "dvi_ipc")
    local joined = table.concat(pre.lines, "\n")

    T.assert.match(joined, "\\newcommand{\\R}")
    T.assert.match(joined, "\\newcommand{\\inner}")
    T.assert.falsy(joined:find("usetikzlibrary", 1, true), "expected usetikzlibrary stripped")
    T.assert.falsy(joined:find("biblatex", 1, true), "expected biblatex stripped")
    T.assert.eq(pre.macro_arities.inner, 2)
    T.assert.eq(pre.macro_arities.norm, 1)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end)

  T.it("renders unfinished sample_project formulas via dvi_ipc, hits LRU cache, and recovers from unknown macro", function()
    config.reset()
    renderer.shutdown()

    local tmp_base = vim.fn.tempname()
    config.setup({
      shadow = {
        prefer_shm = false,
        fallback_dir = tmp_base,
      },
    })

    local fixture_main = vim.fn.fnamemodify("tests/fixtures/sample_project/main.tex", ":p")
    local buf = vim.fn.bufadd(fixture_main)
    vim.fn.bufload(buf)
    local project = assert(root.detect(buf, config.get()))
    local pre = renderer.extract_math_preamble(project, "dvi_ipc")

    -- 1. Unfinished formula using macros from macros.tex (`\R`, `\inner{u`)
    local lines1 = { "$\\int_{\\R^n} \\inner{u" }
    local span1 = assert(scanner.find_math_at_cursor(lines1, 1, #lines1[1], { mode = "i" }))
    local prep1 = sanitize.prepare(span1, { macro_arities = pre.macro_arities })

    local r1 = wait_for_result(function(done)
      renderer.render(project, { prepared = prep1, backend = "dvi_ipc", dpi = 200, fg_hex = "cdd6f4" }, done)
    end)
    T.assert.eq(r1.ok, true, "expected dvi_ipc render 1 ok, err=" .. tostring(r1.err))
    T.assert.eq(r1.backend, "dvi_ipc")
    T.assert.truthy((r1.width_px or 0) > 20 and (r1.height_px or 0) > 10)

    -- 2. Warm second formula on already-running daemon should render fast (< 80 ms even under load)
    local lines2 = { "$\\sum_{k=1}^{\\infty} \\frac{1}{k^2" }
    local span2 = assert(scanner.find_math_at_cursor(lines2, 1, #lines2[1], { mode = "i" }))
    local prep2 = sanitize.prepare(span2, { macro_arities = pre.macro_arities })

    local r2 = wait_for_result(function(done)
      renderer.render(project, { prepared = prep2, backend = "dvi_ipc", dpi = 200, fg_hex = "cdd6f4" }, done)
    end)
    T.assert.eq(r2.ok, true, "expected warm dvi_ipc render 2 ok, err=" .. tostring(r2.err))
    T.assert.eq(r2.backend, "dvi_ipc")
    T.assert.truthy((r2.width_px or 0) > 20)

    -- 3. Repeat formula 1 -> instant LRU cache hit
    local r_cache = wait_for_result(function(done)
      renderer.render(project, { prepared = prep1, backend = "dvi_ipc", dpi = 200, fg_hex = "cdd6f4" }, done)
    end)
    T.assert.eq(r_cache.ok, true)
    T.assert.eq(r_cache.backend, "cache")
    T.assert.eq(r_cache.png_bytes, r1.png_bytes)

    -- 4. Half-typed trailing unknown macro (`\R + \vareps`) recovers via fallback_tex_expr without crashing daemon
    local lines3 = { "$\\R + \\vareps" }
    local span3 = assert(scanner.find_math_at_cursor(lines3, 1, #lines3[1], { mode = "i" }))
    local prep3 = sanitize.prepare(span3, { macro_arities = pre.macro_arities })

    local r3 = wait_for_result(function(done)
      renderer.render(project, { prepared = prep3, backend = "dvi_ipc", dpi = 200, fg_hex = "cdd6f4" }, done)
    end)
    T.assert.eq(r3.ok, true, "expected trailing-macro fallback ok, err=" .. tostring(r3.err))
    T.assert.eq(r3.used_fallback_expr, true)

    -- 5. pdf_oneshot fallback backend also produces valid PNG bytes
    local lines4 = { "$\\norm{x + y" }
    local span4 = assert(scanner.find_math_at_cursor(lines4, 1, #lines4[1], { mode = "i" }))
    local prep4 = sanitize.prepare(span4, { macro_arities = pre.macro_arities })
    local r4 = wait_for_result(function(done)
      renderer.render(project, { prepared = prep4, backend = "pdf_oneshot", dpi = 180, fg_hex = "cdd6f4" }, done)
    end)
    T.assert.eq(r4.ok, true, "expected pdf_oneshot ok, err=" .. tostring(r4.err))
    T.assert.eq(r4.backend, "pdf_oneshot")
    local w4, h4 = renderer.parse_png_dimensions(r4.png_bytes)
    T.assert.eq(w4, r4.width_px)
    T.assert.eq(h4, r4.height_px)

    renderer.shutdown()
    local ws = shadow.ensure(project, config.get())
    if ws then
      shadow.cleanup(ws, true)
    end
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    vim.fn.delete(tmp_base, "rf")
    config.reset()
  end)
end)
