local T = _G.nuxifier_test
local scanner = require("nuxifier.math.scanner")

T.describe("math.scanner closed and unclosed math span detection", function()
  T.it("detects unclosed inline $... at the cursor when second dollar is missing", function()
    local lines = {
      "\\documentclass{article}",
      "\\begin{document}",
      "Let $\\frac{x + 1}{2",
      "\\end{document}",
    }
    local span = scanner.find_math_at_cursor(lines, 3, #lines[3], { mode = "i" })
    T.assert.truthy(span)
    T.assert.eq(span.kind, "inline_dollar")
    T.assert.eq(span.closed, false)
    T.assert.eq(span.display_style, false)
    T.assert.eq(span.open_row, 3)
    T.assert.eq(span.open_col, 4)
    T.assert.eq(span.raw_tex, "\\frac{x + 1}{2")
  end)

  T.it("clamps unclosed inline $ at cursor even when another $y = 2$ follows in the paragraph", function()
    local line = "We bound $\\norm{u where $u \\in H^1(\\Omega)$."
    local cursor_col = #"We bound $\\norm{u"
    local lines = {
      "\\documentclass{article}",
      "\\begin{document}",
      line,
      "\\end{document}",
    }
    local span = scanner.find_math_at_cursor(lines, 3, cursor_col, { mode = "i" })
    T.assert.truthy(span)
    T.assert.eq(span.kind, "inline_dollar")
    T.assert.eq(span.closed, false)
    T.assert.eq(span.raw_tex, "\\norm{u")
  end)

  T.it("detects closed inline $...$ when editing in the middle or using autopairs", function()
    local line = "Value $a^2 + b^2 = c^2$ holds."
    local cursor_col = #"Value $a^2 + "
    local span = scanner.find_math_at_cursor({ line }, 1, cursor_col, { mode = "i" })
    T.assert.truthy(span)
    T.assert.eq(span.kind, "inline_dollar")
    T.assert.eq(span.closed, true)
    T.assert.eq(span.raw_tex, "a^2 + b^2 = c^2")

    -- Autopair $$ with cursor at col 1 ($|$)
    local pair_span = scanner.find_math_at_cursor({ "$$" }, 1, 1, { mode = "i" })
    T.assert.truthy(pair_span)
    T.assert.eq(pair_span.kind, "inline_dollar")
    T.assert.eq(pair_span.closed, true)
    T.assert.eq(pair_span.raw_tex, "")
  end)

  T.it("returns nil immediately after typing the closing $ delimiter", function()
    local line = "Done $x + 1$"
    local after_close = #"Done $x + 1$"
    local span = scanner.find_math_at_cursor({ line }, 1, after_close, { mode = "i" })
    T.assert.eq(span, nil)
  end)

  T.it("handles nested $ inside \\text{...} within a balanced inline formula", function()
    local line = "Set $f(x) = 1 \\text{ if $x > 0$}$ now."
    local cursor_col = #"Set $f(x) = 1 \\text{ if $x"
    local span = scanner.find_math_at_cursor({ line }, 1, cursor_col, { mode = "i" })
    T.assert.truthy(span)
    T.assert.eq(span.closed, true)
    T.assert.eq(span.raw_tex, "f(x) = 1 \\text{ if $x > 0$}")
  end)

  T.it("detects closed and unclosed $$...$$, \\[...\\], and \\(...\\)", function()
    local lines_unclosed_dd = { "$$\\int_0^1 f(x) dx" }
    local s1 = scanner.find_math_at_cursor(lines_unclosed_dd, 1, #lines_unclosed_dd[1], { mode = "i" })
    T.assert.truthy(s1)
    T.assert.eq(s1.kind, "display_dollar")
    T.assert.eq(s1.closed, false)
    T.assert.eq(s1.display_style, true)
    T.assert.eq(s1.raw_tex, "\\int_0^1 f(x) dx")

    local lines_bracket = {
      "\\[",
      "  \\sum_{n=1}^{\\infty} a_n",
      "",
      "\\[ y = 2 \\]",
    }
    local s2 = scanner.find_math_at_cursor(lines_bracket, 2, #lines_bracket[2], { mode = "i" })
    T.assert.truthy(s2)
    T.assert.eq(s2.kind, "display_bracket")
    T.assert.eq(s2.closed, false)
    T.assert.eq(s2.raw_tex, "\n  \\sum_{n=1}^{\\infty} a_n")

    local lines_paren = { "Inline \\(x_1 + x_2\\) end." }
    local s3 = scanner.find_math_at_cursor(lines_paren, 1, #"Inline \\(x_1", { mode = "i" })
    T.assert.truthy(s3)
    T.assert.eq(s3.kind, "inline_paren")
    T.assert.eq(s3.closed, true)
    T.assert.eq(s3.raw_tex, "x_1 + x_2")
  end)

  T.it("detects closed and unclosed outer math environments like align and alignat", function()
    local lines = {
      "\\begin{align*}",
      "  u_t - \\Delta u &= f % pde rhs",
      "  u(0) &= u_0",
      "\\begin{align*}",
      "  v &= 0",
      "\\end{align*}",
    }
    -- Cursor at end of line 3 while first align* is still unclosed!
    local s_unclosed = scanner.find_math_at_cursor(lines, 3, #lines[3], { mode = "i" })
    T.assert.truthy(s_unclosed)
    T.assert.eq(s_unclosed.kind, "env")
    T.assert.eq(s_unclosed.env_name, "align*")
    T.assert.eq(s_unclosed.closed, false)
    T.assert.eq(s_unclosed.raw_tex, "\n  u_t - \\Delta u &= f \n  u(0) &= u_0")

    -- Closed alignat{2}
    local lines_at = {
      "\\begin{alignat}{2}",
      "  x &= 1 &\\quad y &= 2",
      "\\end{alignat}",
    }
    local s_at = scanner.find_math_at_cursor(lines_at, 2, 8, { mode = "i" })
    T.assert.truthy(s_at)
    T.assert.eq(s_at.kind, "env")
    T.assert.eq(s_at.env_name, "alignat")
    T.assert.eq(s_at.env_arg, "2")
    T.assert.eq(s_at.closed, true)
  end)

  T.it("ignores escaped \\$, comments, \\verb spans, verbatim environments, and preamble lines", function()
    local lines = {
      "\\documentclass{article}",
      "\\newcommand{\\foo}{$x$}",
      "\\begin{document}",
      "Price is \\$100 and not math",
      "Code \\verb|$a + b| here",
      "$x + 1$ % comment with $unclosed",
      "\\begin{verbatim}",
      "$inside_verbatim",
      "\\end{verbatim}",
      "\\end{document}",
    }
    -- Preamble line 2
    T.assert.eq(scanner.find_math_at_cursor(lines, 2, 20, { mode = "i" }), nil)
    -- Escaped \$ line 4
    T.assert.eq(scanner.find_math_at_cursor(lines, 4, #lines[4], { mode = "i" }), nil)
    -- Inside \verb span line 5
    T.assert.eq(scanner.find_math_at_cursor(lines, 5, 14, { mode = "i" }), nil)
    -- Inside comment after closed math on line 6
    T.assert.eq(scanner.find_math_at_cursor(lines, 6, #lines[6], { mode = "i" }), nil)
    -- Inside verbatim block line 8
    T.assert.eq(scanner.find_math_at_cursor(lines, 8, 10, { mode = "i" }), nil)
  end)
end)
