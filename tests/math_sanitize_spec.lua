local T = _G.nuxifier_test
local sanitize = require("nuxifier.math.sanitize")
local scanner = require("nuxifier.math.scanner")

T.describe("math.sanitize incomplete TeX formula repair", function()
  T.it("repairs unclosed fractions, roots, scripts, braces, and \\left delimiters with gray boxes", function()
    T.assert.eq(sanitize.sanitize_body("\\frac"), "\\frac{\\nuxph}{\\nuxph}")
    T.assert.eq(sanitize.sanitize_body("\\frac{a + 1"), "\\frac{a + 1}{\\nuxph}")
    T.assert.eq(sanitize.sanitize_body("\\frac{a + 1}{"), "\\frac{a + 1}{}")
    T.assert.eq(sanitize.sanitize_body("\\frac{\\frac{1}{2"), "\\frac{\\frac{1}{2}}{\\nuxph}")
    T.assert.eq(sanitize.sanitize_body("\\sqrt[3"), "\\sqrt[3]{\\nuxph}")
    T.assert.eq(sanitize.sanitize_body("x_"), "x_{\\nuxph}")
    T.assert.eq(sanitize.sanitize_body("x_{i + "), "x_{i + }")
    T.assert.eq(sanitize.sanitize_body("x_^2"), "x_{\\nuxph}^2")
    T.assert.eq(sanitize.sanitize_body("\\left( \\sum_{k=1}^n a_k"), "\\left( \\sum_{k=1}^n a_k\\right.")
    T.assert.eq(sanitize.sanitize_body("\\frac{\\left( a + b"), "\\frac{\\left( a + b\\right.}{\\nuxph}")
    T.assert.eq(sanitize.sanitize_body("a + \\"), "a + ")
  end)

  T.it("closes inner matrix environments, missing array colspecs, and unmatched \\right", function()
    T.assert.eq(
      sanitize.sanitize_body("\\begin{pmatrix} 1 & \\frac{2 \\\\ 3 &"),
      "\\begin{pmatrix} 1 & \\frac{2 }{\\nuxph}\\\\ 3 &\n\\end{pmatrix}"
    )
    T.assert.eq(sanitize.sanitize_body("\\begin{array} x"), "\\begin{array} {c}x\n\\end{array}")
    T.assert.eq(sanitize.sanitize_body("x + y \\right)"), "\\left.x + y \\right)")
    T.assert.eq(sanitize.sanitize_body("x + \\begin{pma"), "x + ")
  end)

  T.it("discovers custom macro mandatory arities from preamble definitions", function()
    local preamble = {
      "\\newcommand{\\inner}[2]{\\langle #1, #2 \\rangle}",
      "\\newcommand{\\seq}[2][n]{(#2_1, \\dots, #2_{#1})}",
      "\\DeclarePairedDelimiter{\\norm}{\\lVert}{\\rVert}",
    }
    local arities = sanitize.extract_macro_arities(preamble)
    T.assert.eq(arities.inner, 2)
    T.assert.eq(arities.seq, 1)
    T.assert.eq(arities.norm, 1)

    T.assert.eq(sanitize.sanitize_body("\\inner{u", { macro_arities = arities }), "\\inner{u}{\\nuxph}")
    T.assert.eq(sanitize.sanitize_body("\\norm", { macro_arities = arities }), "\\norm{\\nuxph}")
  end)

  T.it("builds fallback expression when cursor ends on an unknown half-typed macro", function()
    local lines = { "$\\alpha + \\vareps" }
    local span = scanner.find_math_at_cursor(lines, 1, #lines[1], { mode = "i" })
    T.assert.truthy(span)
    local prep = sanitize.prepare(span)
    T.assert.eq(prep.is_empty, false)
    T.assert.truthy(prep.fallback_tex_expr)
    T.assert.match(prep.fallback_tex_expr, "\\alpha %+ {\\nuxph}")
  end)

  T.it("compiles a suite of 14 broken mid-typing formulas cleanly through real latex", function()
    local cases = {
      "$\\frac",
      "$\\frac{\\alpha + 1",
      "$\\frac{\\left( x_1 + x_",
      "$\\sqrt[3",
      "$\\int_0^",
      "$\\left",
      "$\\Bigl",
      "$\\begin{pmatrix} 1 & 2 \\\\ 3 &",
      "$\\begin{cases} x^2 & \\text{if ",
      "$x + \\",
      "$x_ + y^",
      "\\[ \\sum_{k=1}^{\\infty} \\binom{n",
      "\\begin{align} u_t &= \\Delta u + \\frac{1 \\\\ u(0) &= \\label{eq:half",
      "\\begin{gather*} f(x) = \\widehat",
    }

    local doc_lines = {
      "\\documentclass[12pt]{article}",
      "\\usepackage{amsmath,amssymb,xcolor}",
      sanitize.PLACEHOLDER_TEX_DEF,
      "\\pagestyle{empty}",
      "\\nofiles",
      "\\begin{document}",
    }

    for _, src in ipairs(cases) do
      local src_lines = vim.split(src, "\n", { plain = true })
      local span = scanner.find_math_at_cursor(src_lines, #src_lines, #src_lines[#src_lines], { mode = "i" })
      T.assert.truthy(span, "expected span for: " .. src)
      local prep = sanitize.prepare(span)
      T.assert.eq(prep.is_empty, false, "expected non-empty prep for: " .. src)
      table.insert(doc_lines, "\\setbox0=\\hbox{" .. prep.tex_expr .. "}")
    end
    table.insert(doc_lines, "\\end{document}")

    local tmp_dir = vim.fn.tempname()
    vim.fn.mkdir(tmp_dir, "p")
    local tex_path = vim.fs.joinpath(tmp_dir, "check_sanitize.tex")
    local fd = assert(vim.uv.fs_open(tex_path, "w", 420))
    vim.uv.fs_write(fd, table.concat(doc_lines, "\n") .. "\n", 0)
    vim.uv.fs_close(fd)

    local res = vim.system(
      { "latex", "-interaction=nonstopmode", "-halt-on-error", "check_sanitize.tex" },
      { cwd = tmp_dir, text = true }
    ):wait(15000)

    vim.fn.delete(tmp_dir, "rf")
    T.assert.eq(res.code, 0, "expected real latex exit 0 on repaired formulas, got:\n" .. tostring(res.stdout))
  end)
end)
