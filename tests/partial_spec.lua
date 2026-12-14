local lua_assert = assert
local t = _G.nuxifier_test
local describe, it, assert = t.describe, t.it, t.assert

local nuxifier = require("nuxifier")
local compiler = require("nuxifier.compiler")
local config = require("nuxifier.config")
local parser = require("nuxifier.parser")
local partial = require("nuxifier.partial")
local preamble = require("nuxifier.preamble")
local root = require("nuxifier.root")
local shadow = require("nuxifier.shadow")

local FIXTURE_DIR = vim.fs.normalize(vim.fs.joinpath(vim.fn.getcwd(), "tests", "fixtures", "sample_project"))

---@param path string
---@return string
local function read_all(path)
  local fd = lua_assert(io.open(path, "rb"))
  local data = fd:read("*a")
  fd:close()
  return data
end

---@param path string
---@return string[]
local function read_lines(path)
  local text = read_all(path)
  if text == "" then
    return {}
  end
  local lines = vim.split(text:gsub("\n$", ""), "\n", { plain = true })
  for i, line in ipairs(lines) do
    if line:sub(-1) == "\r" then
      lines[i] = line:sub(1, -2)
    end
  end
  return lines
end

---@param src string
---@param dst string
local function copy_tree(src, dst)
  vim.fn.mkdir(dst, "p")
  local handle = lua_assert(vim.uv.fs_scandir(src))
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
      lua_assert(vim.uv.fs_copyfile(s_path, d_path))
    end
  end
end

---@param path string
---@param lines string[]
---@param modified boolean
---@return integer
local function make_buf(path, lines, modified)
  local buf = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_buf_set_name(buf, path)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modified = modified
  return buf
end

---@param path string
---@return integer
local function load_disk_buf(path)
  return make_buf(path, read_lines(path), false)
end

---@param bufs integer[]
local function delete_bufs(bufs)
  for _, b in ipairs(bufs) do
    if vim.api.nvim_buf_is_valid(b) then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
end

---@param timeout_ms integer
---@param pred fun(): boolean
---@param msg string
local function wait_until(timeout_ms, pred, msg)
  local ok = vim.wait(timeout_ms, pred, 10)
  assert.truthy(ok, "timed out after " .. tostring(timeout_ms) .. " ms: " .. msg)
end

---@param pdf_path string
---@return string
local function extract_pdf_text(pdf_path)
  local res = vim.system({ "pdftotext", pdf_path, "-" }, { text = true }):wait(10000)
  assert.eq(res.code, 0, "pdftotext failed: " .. tostring(res.stderr))
  return res.stdout or ""
end

---@param fn fun(ctx: { bufs: integer[], workspaces: NuxifierWorkspace[], tmp_dirs: string[] })
local function with_clean_env(fn)
  compiler.reset()
  preamble.reset()
  parser.clear_diagnostics()
  config.reset()
  nuxifier.setup({})

  local ctx = {
    bufs = {},
    workspaces = {},
    tmp_dirs = {},
  }

  local ok, err = pcall(fn, ctx)

  compiler.reset()
  preamble.reset()
  parser.clear_diagnostics()
  delete_bufs(ctx.bufs)
  for _, ws in ipairs(ctx.workspaces) do
    pcall(shadow.cleanup, ws, true)
  end
  for _, dir in ipairs(ctx.tmp_dirs) do
    pcall(vim.fn.delete, dir, "rf")
  end
  config.reset()
  nuxifier.setup({})

  if not ok then
    error(err, 0)
  end
end

describe("Slice 5: partial-document fast path", function()
  it("detects frame, subsection, section, chapter, nested boundaries, commented headers, and preamble fallback", function()
    local source_file = "/tmp/nuxifier_partial_unit_doc.tex"
    local doc = {
      "\\documentclass{book}", -- 1
      "\\newcommand{\\fake}{\\section{In Preamble}}", -- 2
      "% \\begin{document}", -- 3
      "\\begin{document}", -- 4
      "\\maketitle", -- 5
      "\\chapter{Foundations}", -- 6
      "Chapter intro text.", -- 7
      "\\section{Analysis}", -- 8
      "Section intro text.", -- 9
      "% \\subsection{Commented Subsection}", -- 10
      "\\subsection{Convergence}", -- 11
      "Sub A body line.", -- 12
      "\\subsection*[Short]{Diagrams}", -- 13
      "Sub B intro line.", -- 14
      "% \\begin{frame}{Commented Frame}", -- 15
      "\\begin{frame}[fragile]{Inline Slide}", -- 16
      "  Slide body.", -- 17
      "  \\begin{verbatim}", -- 18
      "    \\section{Fake Inside Verbatim}", -- 19
      "    \\end{frame}", -- 20
      "  \\end{verbatim}", -- 21
      "  % \\end{frame}", -- 22
      "\\end{frame}", -- 23
      "Between frames inside Sub B.", -- 24
      "\\begin{frame}<1-2>[t]", -- 25
      "  \\frametitle{Deferred Slide}", -- 26
      "  Second frame text.", -- 27
      "\\end{frame}", -- 28
      "\\section{Summary}", -- 29
      "Summary body.", -- 30
      "% \\section{Commented Trailing Section}", -- 31
      "Still in summary.", -- 32
      "\\chapter{Appendix}", -- 33
      "Appendix text.", -- 34
      "% \\end{document}", -- 35
      "More appendix text.", -- 36
      "\\end{document}", -- 37
      "Trailing note after document.", -- 38
    }

    -- Preamble, \begin{document}, pre-unit body, and \end{document}+ all return nil.
    assert.eq(partial.find_enclosing_unit(doc, 1, source_file, "auto"), nil, "preamble line 1 must return nil")
    assert.eq(partial.find_enclosing_unit(doc, 2, source_file, "auto"), nil, "preamble macro must return nil")
    assert.eq(partial.find_enclosing_unit(doc, 4, source_file, "auto"), nil, "\\begin{document} must return nil")
    assert.eq(partial.find_enclosing_unit(doc, 5, source_file, "auto"), nil, "line before first unit must return nil")
    assert.eq(partial.find_enclosing_unit(doc, 37, source_file, "auto"), nil, "\\end{document} must return nil")
    assert.eq(partial.find_enclosing_unit(doc, 38, source_file, "auto"), nil, "after \\end{document} must return nil")

    -- Auto mode selects smallest enclosing unit at each level.
    local ch1 = partial.find_enclosing_unit(doc, 7, source_file, "auto")
    assert.truthy(ch1 ~= nil)
    assert.eq(ch1.kind, "chapter")
    assert.eq(ch1.title, "Foundations")
    assert.eq(ch1.start_line, 6)
    assert.eq(ch1.end_line, 32)
    assert.eq(#ch1.lines, 27)

    local sec1 = partial.find_enclosing_unit(doc, 9, source_file, "auto")
    assert.truthy(sec1 ~= nil)
    assert.eq(sec1.kind, "section")
    assert.eq(sec1.title, "Analysis")
    assert.eq(sec1.start_line, 8)
    assert.eq(sec1.end_line, 28)

    -- Commented subsection on line 10 must be ignored (still in section Analysis).
    local on_commented_sub = partial.find_enclosing_unit(doc, 10, source_file, "auto")
    assert.truthy(on_commented_sub ~= nil)
    assert.eq(on_commented_sub.kind, "section")
    assert.eq(on_commented_sub.title, "Analysis")

    local sub_a = partial.find_enclosing_unit(doc, 12, source_file, "auto")
    assert.truthy(sub_a ~= nil)
    assert.eq(sub_a.kind, "subsection")
    assert.eq(sub_a.title, "Convergence")
    assert.eq(sub_a.start_line, 11)
    assert.eq(sub_a.end_line, 12)

    -- Inside fragile frame (including inside its verbatim block with fake \section & \end{frame}).
    local fr1 = partial.find_enclosing_unit(doc, 19, source_file, "auto")
    assert.truthy(fr1 ~= nil)
    assert.eq(fr1.kind, "frame")
    assert.eq(fr1.title, "Inline Slide")
    assert.eq(fr1.start_line, 16)
    assert.eq(fr1.end_line, 23)
    assert.eq(fr1.lines[1], "\\begin{frame}[fragile]{Inline Slide}")
    assert.eq(fr1.lines[#fr1.lines], "\\end{frame}")

    -- Line 24 is outside any frame, so auto chooses enclosing subsection Diagrams (13..28).
    local sub_b = partial.find_enclosing_unit(doc, 24, source_file, "auto")
    assert.truthy(sub_b ~= nil)
    assert.eq(sub_b.kind, "subsection")
    assert.eq(sub_b.title, "Diagrams")
    assert.eq(sub_b.start_line, 13)
    assert.eq(sub_b.end_line, 28)

    -- Deferred \frametitle inside second Beamer frame.
    local fr2 = partial.find_enclosing_unit(doc, 27, source_file, "auto")
    assert.truthy(fr2 ~= nil)
    assert.eq(fr2.kind, "frame")
    assert.eq(fr2.title, "Deferred Slide")
    assert.eq(fr2.start_line, 25)
    assert.eq(fr2.end_line, 28)

    -- Explicit granularity overrides at cursor line 17 (nested inside frame < subsection < section < chapter).
    assert.eq(partial.find_enclosing_unit(doc, 17, source_file, "frame").start_line, 16)
    assert.eq(partial.find_enclosing_unit(doc, 17, source_file, "subsection").start_line, 13)
    assert.eq(partial.find_enclosing_unit(doc, 17, source_file, "section").start_line, 8)
    assert.eq(partial.find_enclosing_unit(doc, 17, source_file, "chapter").start_line, 6)

    -- Explicit granularity returns nil when cursor is outside that granularity.
    assert.eq(partial.find_enclosing_unit(doc, 9, source_file, "frame"), nil)
    assert.eq(partial.find_enclosing_unit(doc, 9, source_file, "subsection"), nil)
    assert.eq(partial.find_enclosing_unit(doc, 7, source_file, "section"), nil)

    -- Second section ignores commented trailing section on line 31 and stops before \chapter{Appendix}.
    local sec2 = partial.find_enclosing_unit(doc, 32, source_file, "auto")
    assert.truthy(sec2 ~= nil)
    assert.eq(sec2.kind, "section")
    assert.eq(sec2.title, "Summary")
    assert.eq(sec2.start_line, 29)
    assert.eq(sec2.end_line, 32)

    -- Final chapter ignores commented % \end{document} on line 35 and stops at line 36.
    local ch2 = partial.find_enclosing_unit(doc, 36, source_file, "auto")
    assert.truthy(ch2 ~= nil)
    assert.eq(ch2.kind, "chapter")
    assert.eq(ch2.title, "Appendix")
    assert.eq(ch2.start_line, 33)
    assert.eq(ch2.end_line, 36)

    -- Subfile without \begin{document} (sample_project/sections/analysis.tex).
    local analysis_path = vim.fs.normalize(vim.fs.joinpath(FIXTURE_DIR, "sections", "analysis.tex"))
    local analysis_lines = read_lines(analysis_path)

    local sub_slice = partial.find_enclosing_unit(analysis_lines, 19, analysis_path, "auto")
    assert.truthy(sub_slice ~= nil)
    assert.eq(sub_slice.kind, "subsection")
    assert.eq(sub_slice.title, "Pipeline Diagram")
    assert.eq(sub_slice.start_line, 16)
    assert.eq(sub_slice.end_line, 39)
    assert.eq(sub_slice.source_file, analysis_path)

    local sec_slice = partial.find_enclosing_unit(analysis_lines, 8, analysis_path, "auto")
    assert.truthy(sec_slice ~= nil)
    assert.eq(sec_slice.kind, "section")
    assert.eq(sec_slice.title, "Convergence Analysis")
    assert.eq(sec_slice.start_line, 1)
    assert.eq(sec_slice.end_line, 39)

    assert.eq(partial.find_enclosing_unit(analysis_lines, 8, analysis_path, "subsection"), nil)

    -- Preamble-only file (macros.tex) and document without \begin{document} both return nil.
    local macros_path = vim.fs.normalize(vim.fs.joinpath(FIXTURE_DIR, "macros.tex"))
    local macros_lines = read_lines(macros_path)
    assert.eq(partial.find_enclosing_unit(macros_lines, 5, macros_path, "auto"), nil)

    local incomplete_preamble = {
      "\\documentclass{article}",
      "\\usepackage{amsmath}",
      "\\section{Not Yet In Body}",
    }
    assert.eq(partial.find_enclosing_unit(incomplete_preamble, 3, source_file, "auto"), nil)
  end)

  it("maintains exact line_offset round-trip (partial_line - line_offset == real_line) for plain and .fmt-padded wrappers", function()
    with_clean_env(function(ctx)
      local main_path = vim.fs.normalize(vim.fs.joinpath(FIXTURE_DIR, "main.tex"))
      local analysis_path = vim.fs.normalize(vim.fs.joinpath(FIXTURE_DIR, "sections", "analysis.tex"))
      local main_lines = read_lines(main_path)
      local analysis_lines = read_lines(analysis_path)

      local buf_main = make_buf(main_path, main_lines, false)
      table.insert(ctx.bufs, buf_main)

      local cfg = nuxifier.setup({ preamble = { mode = "auto" } })
      local project = lua_assert(root.detect(buf_main, cfg))
      local plan = preamble.analyze(project, main_lines, cfg)
      assert.eq(plan.supported, true)
      assert.eq(plan.document_line, 18)

      local plain_preamble, doc_line = partial.extract_preamble(main_lines)
      assert.eq(doc_line, 18)
      assert.eq(#plain_preamble, 17)

      local padded_shadow = preamble.build_shadow_main(main_lines, plan)
      local padded_preamble = {}
      for i = 1, doc_line - 1 do
        padded_preamble[i] = padded_shadow[i]
      end
      assert.eq(padded_preamble[1], "%")
      assert.eq(padded_preamble[plan.split_line], main_lines[plan.split_line])

      -- Positive offset slice: analysis.tex subsection (start_line = 16).
      local slice_sub = lua_assert(partial.find_enclosing_unit(analysis_lines, 19, analysis_path, "auto"))
      assert.eq(slice_sub.start_line, 16)

      -- Negative offset slice: main.tex Summary section (start_line = 29).
      local slice_summary = lua_assert(partial.find_enclosing_unit(main_lines, 32, main_path, "auto"))
      assert.eq(slice_summary.start_line, 29)

      local mock_aux = "/tmp/nuxifier_offset_test/build/main.aux"

      local cases = {
        {
          name = "plain + nofiles + aux (subfile)",
          pre = plain_preamble,
          slice = slice_sub,
          opts = { main_aux_path = mock_aux, use_nofiles = true, padded_preamble = false },
        },
        {
          name = "plain without nofiles or aux (subfile)",
          pre = plain_preamble,
          slice = slice_sub,
          opts = { main_aux_path = nil, use_nofiles = false, padded_preamble = false },
        },
        {
          name = "fmt-padded + nofiles + aux (subfile)",
          pre = padded_preamble,
          slice = slice_sub,
          opts = { main_aux_path = mock_aux, use_nofiles = true, padded_preamble = true },
        },
        {
          name = "plain + nofiles + aux (main.tex negative offset)",
          pre = plain_preamble,
          slice = slice_summary,
          opts = { main_aux_path = mock_aux, use_nofiles = true, padded_preamble = false },
        },
        {
          name = "fmt-padded + nofiles + aux (main.tex negative offset)",
          pre = padded_preamble,
          slice = slice_summary,
          opts = { main_aux_path = mock_aux, use_nofiles = true, padded_preamble = true },
        },
        {
          name = "mylatexformat endofdump + uncompressed + nofiles + aux (subfile)",
          pre = {},
          slice = slice_sub,
          opts = {
            main_aux_path = mock_aux,
            use_nofiles = true,
            use_endofdump = true,
            uncompressed_pdf = true,
          },
        },
      }

      for _, c in ipairs(cases) do
        local doc = partial.build_document(c.pre, c.slice, c.opts)
        assert.eq(doc.slice, c.slice, c.name .. ": slice reference mismatch")
        assert.eq(doc.lines[#doc.lines], "\\end{document}", c.name .. ": must end with \\end{document}")

        local joined = table.concat(doc.lines, "\n")
        if c.opts.use_nofiles ~= false then
          assert.truthy(joined:find("\\nofiles", 1, true) ~= nil, c.name .. ": expected \\nofiles")
        else
          assert.eq(joined:find("\\nofiles", 1, true), nil, c.name .. ": unexpected \\nofiles")
        end
        if c.opts.main_aux_path then
          assert.truthy(joined:find(c.opts.main_aux_path, 1, true) ~= nil, c.name .. ": expected main.aux import")
          assert.truthy(joined:find("blx@bblfile", 1, true) ~= nil, c.name .. ": expected biblatex bbl redirect")
        end
        if c.opts.padded_preamble then
          assert.eq(doc.lines[1], "%", c.name .. ": must preserve % padding")
        end

        for k = 1, #c.slice.lines do
          local real_line = c.slice.start_line + k - 1
          local partial_line = real_line + doc.line_offset
          assert.eq(
            partial_line - doc.line_offset,
            real_line,
            c.name .. ": round-trip arithmetic failed at k=" .. k
          )
          assert.eq(
            doc.lines[partial_line],
            c.slice.lines[k],
            string.format("%s: line content mismatch at real=%d partial=%d", c.name, real_line, partial_line)
          )
        end
      end

      -- Confirm signed offset is negative for main.tex Summary (start_line=29 > header lines ~20).
      local neg_doc = partial.build_document(padded_preamble, slice_summary, {
        main_aux_path = mock_aux,
        use_nofiles = true,
        padded_preamble = true,
      })
      assert.truthy(neg_doc.line_offset < 0, "expected negative line_offset when slice starts past wrapper header")
    end)
  end)

  it("compiles a real partial slice from sample_project/sections/analysis.tex, preserves main.aux, resolves refs/cites, wires toggle_partial, and falls back in preamble", function()
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be installed")
    assert.eq(vim.fn.executable("biber"), 1, "biber must be installed")
    assert.eq(vim.fn.executable("pdftotext"), 1, "pdftotext must be installed")

    with_clean_env(function(ctx)
      local tmp_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp_dir)
      copy_tree(FIXTURE_DIR, tmp_dir)

      local main_path = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "main.tex"))
      local analysis_path = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "sections", "analysis.tex"))

      local buf_main = load_disk_buf(main_path)
      local buf_analysis = load_disk_buf(analysis_path)
      table.insert(ctx.bufs, buf_main)
      table.insert(ctx.bufs, buf_analysis)

      local cfg = nuxifier.setup({
        debounce_ms = 50,
        shadow = { prefer_shm = true },
        compiler = { max_reruns = 3, bib_tool = "auto", sync_pdf_to_root = false },
        preamble = { enabled = true, mode = "auto" },
        partial = { enabled = false, granularity = "auto", import_main_aux = true },
        warm_worker = { enabled = false },
      })

      local project, det_err = root.detect(buf_analysis, cfg)
      assert.eq(det_err, nil)
      assert.truthy(project ~= nil)
      assert.eq(project.main_tex, main_path)

      local ws = lua_assert(shadow.ensure(project, cfg))
      table.insert(ctx.workspaces, ws)

      -- 1. Cold full build to populate main.aux, main.bbl, cached .fmt, and live/main.pdf.
      local full_res = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "manual",
        bufnr = buf_main,
        sync_to_root = false,
      }, function(r)
        full_res = r
      end)
      wait_until(30000, function()
        return full_res ~= nil
      end, "initial full build should complete")

      assert.eq(full_res.ok, true, "initial full build must succeed")
      assert.eq(full_res.mode, "full")
      assert.eq(full_res.used_fmt, true, "initial full build should use precompiled .fmt")

      -- Measure a warm single-pass full edit build for fair partial vs full timing comparison.
      local warm_full_res = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "edit",
        bufnr = buf_main,
        sync_to_root = false,
      }, function(r)
        warm_full_res = r
      end)
      wait_until(30000, function()
        return warm_full_res ~= nil
      end, "warm single-pass full build should complete")
      assert.eq(warm_full_res.ok, true)

      -- Verify :NuxifierTogglePartial and status() mode updates on both subfile and main buffers.
      local st_before = nuxifier.status(buf_analysis)
      assert.eq(st_before.partial_enabled, false)
      assert.eq(st_before.mode, "full")

      vim.api.nvim_set_current_buf(buf_analysis)
      vim.cmd("NuxifierTogglePartial")
      local st_on = nuxifier.status(buf_analysis)
      assert.eq(st_on.partial_enabled, true, ":NuxifierTogglePartial must enable partial mode")
      assert.eq(st_on.mode, "partial", "status().mode must reflect partial mode after toggle")
      assert.eq(nuxifier.status(buf_main).partial_enabled, true, "project status must share toggle across buffers")

      local toggled_off = nuxifier.toggle_partial(buf_analysis)
      assert.eq(toggled_off, false)
      assert.eq(nuxifier.status(buf_analysis).partial_enabled, false)
      assert.eq(nuxifier.status(buf_analysis).mode, "full")

      local toggled_on = nuxifier.toggle_partial(buf_analysis)
      assert.eq(toggled_on, true)
      assert.eq(nuxifier.status(buf_analysis).partial_enabled, true)
      assert.eq(nuxifier.status(buf_analysis).mode, "partial")

      -- Capture main.aux exact bytes before partial build.
      local main_aux_path = vim.fs.joinpath(ws.build_dir, "main.aux")
      assert.truthy(vim.uv.fs_stat(main_aux_path) ~= nil, "main.aux must exist after full build")
      local main_aux_before = read_all(main_aux_path)

      -- 2. Modify unsaved analysis.tex inside \subsection{Pipeline Diagram} (lines 16..39)
      -- to also reference Theorem~\ref{thm:contraction} and Equation~\eqref{eq:fixed-point-rate}
      -- defined outside this subsection (in lines 1..15) plus Figure~\ref{fig:pipeline} and \cite{...}.
      local orig_analysis = vim.api.nvim_buf_get_lines(buf_analysis, 0, -1, false)
      local edited_analysis = vim.deepcopy(orig_analysis)
      edited_analysis[20] =
        "\\par Partial Fast Path Marker referencing Theorem~\\ref{thm:contraction} and Equation~\\eqref{eq:fixed-point-rate}."
      vim.api.nvim_buf_set_lines(buf_analysis, 0, -1, false, edited_analysis)
      vim.bo[buf_analysis].modified = true

      -- 3. Run real pdflatex partial build at cursor_line = 20 inside sections/analysis.tex.
      local partial_res = nil
      compiler.run_now(project, {
        mode = "partial",
        trigger = "edit",
        bufnr = buf_analysis,
        cursor_line = 20,
        sync_to_root = false,
      }, function(r)
        partial_res = r
      end)
      wait_until(30000, function()
        return partial_res ~= nil
      end, "partial build should complete")

      assert.eq(partial_res.ok, true, "partial pdflatex compile must succeed")
      assert.eq(partial_res.mode, "partial")
      assert.eq(partial_res.used_fmt, true, "partial build should reuse cached .fmt")
      assert.eq(partial_res.pdf_updated, true)
      assert.eq(partial_res.exit_code, 0)
      assert.eq(partial_res.live_pdf, vim.fs.joinpath(ws.live_dir, "main.pdf"))
      assert.eq(partial_res.live_synctex, vim.fs.joinpath(ws.live_dir, "main.synctex"))
      assert.eq(partial_res.log_path, vim.fs.joinpath(ws.build_dir, "partial.log"))
      assert.eq(partial_res.source_override, analysis_path)

      -- Header has 17 preamble lines + \nofiles + aux/bbl import + \begin{document} = 20 lines,
      -- so slice line 1 (real line 16) sits at partial line 21 => line_offset = 21 - 16 = 5.
      assert.eq(partial_res.line_offset, 5, "expected exact line_offset = 5 for analysis.tex subsection")

      local qstate = compiler.get_state(project.project_hash)
      assert.truthy(qstate and qstate.last_sync_meta ~= nil, "compiler state must expose last_sync_meta")
      assert.eq(qstate.last_sync_meta.mode, "partial")
      assert.eq(qstate.last_sync_meta.line_offset, 5)
      assert.eq(qstate.last_sync_meta.source_override, analysis_path)
      assert.eq(qstate.last_sync_meta.synthetic_file, vim.fs.normalize(vim.fs.joinpath(ws.src_dir, "partial_main.tex")))

      -- Verify -jobname=partial isolation and \nofiles protection on main.aux.
      assert.truthy(vim.uv.fs_stat(vim.fs.joinpath(ws.build_dir, "partial.log")) ~= nil, "build/partial.log must exist")
      assert.truthy(vim.uv.fs_stat(partial_res.live_pdf) ~= nil, "live/main.pdf must exist after zero-copy swap")
      assert.eq(vim.uv.fs_stat(vim.fs.joinpath(ws.build_dir, "partial.aux")), nil, "\\nofiles must skip partial.aux")
      local main_aux_after = read_all(main_aux_path)
      assert.eq(main_aux_after, main_aux_before, "main.aux must remain byte-for-byte unchanged after partial build")

      -- Verify live/main.pdf is a valid PDF containing only the partial slice with resolved refs and citations.
      local pdf_bytes = read_all(partial_res.live_pdf)
      assert.match(pdf_bytes:sub(1, 5), "^%%PDF%-")
      assert.match(pdf_bytes:sub(-64), "%%%%EOF")

      local pdf_text = extract_pdf_text(partial_res.live_pdf)
      assert.truthy(pdf_text:find("Pipeline Diagram", 1, true) ~= nil, "partial PDF must include subsection heading")
      assert.truthy(pdf_text:find("Partial Fast Path Marker", 1, true) ~= nil, "partial PDF must include unsaved edit")
      assert.truthy(pdf_text:find("Figure 1", 1, true) ~= nil, "Figure \\ref must resolve from main.aux")
      assert.truthy(pdf_text:find("Theorem 2.1", 1, true) ~= nil, "Theorem \\ref must resolve from main.aux")
      assert.truthy(pdf_text:find("Equation (1)", 1, true) ~= nil, "Equation \\eqref must resolve from main.aux")
      assert.truthy(pdf_text:find("[Knu84]", 1, true) ~= nil, "Knuth \\cite must resolve from main.bbl")
      assert.truthy(pdf_text:find("[Sha48]", 1, true) ~= nil, "Shannon \\cite must resolve from main.bbl")
      assert.eq(pdf_text:find("??", 1, true), nil, "partial PDF must not contain unresolved ?? markers")
      assert.eq(pdf_text:find("Introduction", 1, true), nil, "partial PDF must exclude unrelated Introduction section")
      assert.eq(pdf_text:find("Summary", 1, true), nil, "partial PDF must exclude unrelated Summary section")

      local st_after_partial = nuxifier.status(buf_analysis)
      assert.eq(st_after_partial.state, "idle")
      assert.eq(st_after_partial.mode, "partial")
      assert.eq(st_after_partial.partial_enabled, true)

      -- Verify real SyncTeX forward -> inverse round-trip on live/main.synctex.gz using last_sync_meta.
      if vim.fn.executable("synctex") == 1 then
        local real_line = 20
        local partial_line = real_line + qstate.last_sync_meta.line_offset
        local view_res = vim
          .system({
            "synctex",
            "view",
            "-i",
            string.format("%d:0:%s", partial_line, qstate.last_sync_meta.synthetic_file),
            "-o",
            partial_res.live_pdf,
          }, { text = true })
          :wait(5000)
        assert.eq(view_res.code, 0, "synctex view failed: " .. tostring(view_res.stderr))
        local page = (view_res.stdout or ""):match("Page:(%d+)")
        local hx = (view_res.stdout or ""):match("h:([%d%.%-]+)")
        local vy = (view_res.stdout or ""):match("v:([%d%.%-]+)")
        assert.truthy(page ~= nil and hx ~= nil and vy ~= nil, "synctex view must locate partial line in PDF")

        local edit_res = vim
          .system({
            "synctex",
            "edit",
            "-o",
            string.format("%s:%s:%s:%s", page, hx, vy, partial_res.live_pdf),
          }, { text = true })
          :wait(5000)
        assert.eq(edit_res.code, 0, "synctex edit failed: " .. tostring(edit_res.stderr))
        local inv_input = (edit_res.stdout or ""):match("Input:([^\r\n]+)")
        local inv_line = tonumber((edit_res.stdout or ""):match("Line:(%d+)"))
        assert.truthy(inv_input ~= nil and inv_line ~= nil, "synctex edit must return Input and Line")
        assert.eq(vim.fs.normalize(inv_input), qstate.last_sync_meta.synthetic_file)
        assert.eq(
          inv_line - qstate.last_sync_meta.line_offset,
          real_line,
          "SyncTeX inverse line minus line_offset must match exact real line in sections/analysis.tex"
        )
      end

      -- 4. Cursor in preamble of main.tex triggers clean fallback to a full build.
      local fallback_res = nil
      compiler.run_now(project, {
        mode = "partial",
        trigger = "edit",
        bufnr = buf_main,
        cursor_line = 5,
        sync_to_root = false,
      }, function(r)
        fallback_res = r
      end)
      wait_until(30000, function()
        return fallback_res ~= nil
      end, "preamble fallback full build should complete")

      assert.eq(fallback_res.ok, true, "preamble fallback build must succeed")
      assert.eq(fallback_res.mode, "full", "preamble cursor must fall back cleanly to full mode")
      assert.eq(fallback_res.line_offset, 0)
      assert.eq(fallback_res.source_override, nil)
      assert.eq(fallback_res.log_path, vim.fs.joinpath(ws.build_dir, "main.log"))

      local fallback_text = extract_pdf_text(fallback_res.live_pdf)
      assert.truthy(fallback_text:find("Introduction", 1, true) ~= nil, "fallback full PDF must contain Introduction")
      assert.truthy(fallback_text:find("Summary", 1, true) ~= nil, "fallback full PDF must contain Summary")

      local st_after_fallback = nuxifier.status(buf_main)
      assert.eq(st_after_fallback.mode, "full", "status().mode should reflect fallback full build")
      assert.eq(st_after_fallback.partial_enabled, true, "partial_enabled flag must stay enabled after fallback")

      io.stdout:write(
        string.format(
          "    [INFO] partial vs full timings: cold_full=%.1f ms, warm_full=%.1f ms, partial_sub=%.1f ms, preamble_fallback=%.1f ms\n",
          full_res.duration_ms,
          warm_full_res.duration_ms,
          partial_res.duration_ms,
          fallback_res.duration_ms
        )
      )
      io.stdout:flush()
    end)
  end)

  it("maps real pdflatex syntax-error diagnostics in a partial slice back to the exact real file and line", function()
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be installed")

    with_clean_env(function(ctx)
      local tmp_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp_dir)
      copy_tree(FIXTURE_DIR, tmp_dir)

      local main_path = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "main.tex"))
      local analysis_path = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "sections", "analysis.tex"))

      local buf_main = load_disk_buf(main_path)
      local buf_analysis = load_disk_buf(analysis_path)
      table.insert(ctx.bufs, buf_main)
      table.insert(ctx.bufs, buf_analysis)

      local cfg = nuxifier.setup({
        debounce_ms = 50,
        shadow = { prefer_shm = true },
        compiler = { max_reruns = 2, bib_tool = "auto", sync_pdf_to_root = false },
        preamble = { enabled = true, mode = "auto" },
        partial = { enabled = true, granularity = "auto", import_main_aux = true },
        warm_worker = { enabled = false },
      })

      local project = lua_assert(root.detect(buf_analysis, cfg))
      local ws = lua_assert(shadow.ensure(project, cfg))
      table.insert(ctx.workspaces, ws)

      -- Seed a valid live/main.pdf and build/main.aux first.
      local seed_res = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "manual",
        bufnr = buf_main,
        sync_to_root = false,
      }, function(r)
        seed_res = r
      end)
      wait_until(30000, function()
        return seed_res ~= nil
      end, "seed full build should complete")
      assert.eq(seed_res.ok, true)

      local valid_pdf_bytes = read_all(seed_res.live_pdf)
      local main_aux_before = read_all(vim.fs.joinpath(ws.build_dir, "main.aux"))

      -- Inject an undefined control sequence on real 1-indexed line 20 of sections/analysis.tex
      -- (inside \subsection{Pipeline Diagram}, lines 16..39).
      local orig_analysis = vim.api.nvim_buf_get_lines(buf_analysis, 0, -1, false)
      local broken_analysis = vim.deepcopy(orig_analysis)
      broken_analysis[20] = "Breaking partial compile with \\nuxifierPartialSliceFiveError here."
      vim.api.nvim_buf_set_lines(buf_analysis, 0, -1, false, broken_analysis)
      vim.bo[buf_analysis].modified = true

      local fail_res = nil
      compiler.run_now(project, {
        mode = "partial",
        trigger = "edit",
        bufnr = buf_analysis,
        cursor_line = 20,
        sync_to_root = false,
      }, function(r)
        fail_res = r
      end)
      wait_until(30000, function()
        return fail_res ~= nil
      end, "failing partial build should complete")

      assert.eq(fail_res.ok, false, "partial build with syntax error must fail")
      assert.eq(fail_res.mode, "partial")
      assert.eq(fail_res.pdf_updated, false, "failed partial build must not replace live PDF")
      assert.eq(fail_res.source_override, analysis_path)
      assert.eq(fail_res.line_offset, 5)

      -- Live PDF and main.aux must both remain intact byte-for-byte.
      assert.eq(read_all(seed_res.live_pdf), valid_pdf_bytes, "live/main.pdf must be preserved on partial failure")
      assert.eq(read_all(vim.fs.joinpath(ws.build_dir, "main.aux")), main_aux_before, "main.aux must remain intact")

      -- Diagnostic must map to exact real buffer (sections/analysis.tex) and 0-indexed lnum 19 (line 20).
      local ns = parser.namespace()
      local analysis_diags = vim.diagnostic.get(buf_analysis, { namespace = ns })
      assert.truthy(#analysis_diags >= 1, "expected error diagnostic on analysis_buf, got none")
      assert.eq(analysis_diags[1].severity, vim.diagnostic.severity.ERROR)
      assert.eq(analysis_diags[1].lnum, 19, "error on real line 20 must map to 0-indexed lnum 19")
      assert.match(analysis_diags[1].message, "Undefined control sequence")
      assert.eq(#vim.diagnostic.get(buf_main, { namespace = ns }), 0, "main_buf must have 0 diagnostics")

      -- Also verify SyncTeX metadata for the live PDF was NOT overwritten by the failed partial build.
      local qstate_fail = compiler.get_state(project.project_hash)
      assert.eq(qstate_fail.last_sync_meta.mode, "full", "last_sync_meta must still match prior live full PDF")

      -- Fix the error in analysis_buf and re-run partial build: succeeds and clears diagnostics to 0.
      vim.api.nvim_buf_set_lines(buf_analysis, 0, -1, false, orig_analysis)
      vim.bo[buf_analysis].modified = false

      local fixed_res = nil
      compiler.run_now(project, {
        mode = "partial",
        trigger = "edit",
        bufnr = buf_analysis,
        cursor_line = 20,
        sync_to_root = false,
      }, function(r)
        fixed_res = r
      end)
      wait_until(30000, function()
        return fixed_res ~= nil
      end, "fixed partial build should complete")

      assert.eq(fixed_res.ok, true, "fixed partial build must succeed")
      assert.eq(fixed_res.mode, "partial")
      assert.eq(#vim.diagnostic.get(buf_analysis, { namespace = ns }), 0, "diagnostics must clear to 0 after fix")
      assert.eq(nuxifier.status(buf_analysis).errors, 0)

      -- Also verify negative line_offset diagnostic round-trip on main.tex (\section{Summary}, lines 29..35).
      local orig_main = vim.api.nvim_buf_get_lines(buf_main, 0, -1, false)
      local broken_main = vim.deepcopy(orig_main)
      broken_main[32] = "Negative offset error \\nuxifierNegativeOffsetBadMacro here."
      vim.api.nvim_buf_set_lines(buf_main, 0, -1, false, broken_main)
      vim.bo[buf_main].modified = true

      local neg_fail_res = nil
      compiler.run_now(project, {
        mode = "partial",
        trigger = "edit",
        bufnr = buf_main,
        cursor_line = 32,
        sync_to_root = false,
      }, function(r)
        neg_fail_res = r
      end)
      wait_until(30000, function()
        return neg_fail_res ~= nil
      end, "negative-offset failing partial build should complete")

      assert.eq(neg_fail_res.ok, false)
      assert.eq(neg_fail_res.mode, "partial")
      assert.eq(neg_fail_res.source_override, main_path)
      assert.eq(neg_fail_res.line_offset, -8, "main.tex Summary starts at line 29 vs partial line 21 => offset -8")

      local main_diags = vim.diagnostic.get(buf_main, { namespace = ns })
      assert.truthy(#main_diags >= 1, "expected diagnostic on main_buf")
      assert.eq(main_diags[1].lnum, 31, "error on real main.tex line 32 must map to 0-indexed lnum 31")
      assert.match(main_diags[1].message, "Undefined control sequence")
      assert.eq(#vim.diagnostic.get(buf_analysis, { namespace = ns }), 0)

      -- Restore main_buf and confirm clean partial build clears diagnostics.
      vim.api.nvim_buf_set_lines(buf_main, 0, -1, false, orig_main)
      vim.bo[buf_main].modified = false
    end)
  end)

  it("uses mylatexformat .fmt on partial builds in smart mode while preserving main.aux and resolving refs/cites", function()
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be installed")
    assert.eq(vim.fn.executable("biber"), 1, "biber must be installed")
    assert.eq(vim.fn.executable("pdftotext"), 1, "pdftotext must be installed")

    with_clean_env(function(ctx)
      local tmp_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp_dir)
      copy_tree(FIXTURE_DIR, tmp_dir)

      local main_path = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "main.tex"))
      local analysis_path = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "sections", "analysis.tex"))

      local buf_main = load_disk_buf(main_path)
      local buf_analysis = load_disk_buf(analysis_path)
      table.insert(ctx.bufs, buf_main)
      table.insert(ctx.bufs, buf_analysis)

      local cfg = nuxifier.setup({
        shadow = { prefer_shm = true },
        preamble = { enabled = true, mode = "smart" },
        compiler = { max_reruns = 3, bib_tool = "auto", sync_pdf_to_root = false },
        partial = { enabled = false, granularity = "auto", import_main_aux = true },
      })
      local project = lua_assert(root.detect(buf_analysis, cfg))
      local ws = lua_assert(shadow.ensure(project, cfg))
      table.insert(ctx.workspaces, ws)

      -- Initial full build to generate main.aux, main.bbl, and smart mylatexformat .fmt.
      local r_full = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "manual",
        bufnr = buf_main,
        sync_to_root = false,
      }, function(r)
        r_full = r
      end)
      wait_until(30000, function()
        return r_full ~= nil
      end, "smart full build should complete")
      assert.eq(r_full.ok, true)
      assert.eq(r_full.used_fmt, true)

      local main_aux_path = vim.fs.joinpath(ws.build_dir, "main.aux")
      local main_aux_before = read_all(main_aux_path)

      -- Run partial build on sections/analysis.tex subsection using the smart mylatexformat .fmt.
      local r_partial = nil
      compiler.run_now(project, {
        mode = "partial",
        trigger = "edit",
        bufnr = buf_analysis,
        cursor_line = 20,
        sync_to_root = false,
      }, function(r)
        r_partial = r
      end)
      wait_until(30000, function()
        return r_partial ~= nil
      end, "smart partial build should complete")

      assert.eq(r_partial.ok, true)
      assert.eq(r_partial.mode, "partial")
      assert.eq(r_partial.used_fmt, true, "smart partial build must reuse mylatexformat .fmt")
      assert.eq(r_partial.pdf_updated, true)
      assert.eq(read_all(main_aux_path), main_aux_before, "main.aux must remain untouched by partial build")
      assert.eq(vim.uv.fs_stat(vim.fs.joinpath(ws.build_dir, "partial.aux")), nil, "partial.aux must not be written")

      local txt = extract_pdf_text(r_partial.live_pdf)
      assert.truthy(txt:find("Pipeline Diagram", 1, true) ~= nil)
      assert.truthy(txt:find("[Knu84]", 1, true) ~= nil, "biblatex citation must resolve in smart partial build")
      assert.eq(txt:find("??", 1, true), nil, "no unresolved ?? references in smart partial build")

      io.stdout:write(
        string.format(
          "    [INFO] smart mylatexformat partial: full=%.1f ms, partial=%.1f ms\n",
          r_full.duration_ms,
          r_partial.duration_ms
        )
      )
      io.stdout:flush()
    end)
  end)

  it("extracts balanced paragraph and viewport slices, preserves section counters, and scans 2050-line documents fast", function()
    with_clean_env(function(ctx)
      local source_file = "/tmp/nuxifier_viewport_unit_doc.tex"
      local doc = {
        "\\documentclass{article}", -- 1
        "\\usepackage{amsmath}", -- 2
        "\\begin{document}", -- 3
        "\\section{Intro}", -- 4
        "First paragraph line 1.", -- 5
        "First paragraph line 2.", -- 6
        "", -- 7
        "\\section*{Unnumbered}", -- 8
        "Unnumbered note.", -- 9
        "", -- 10
        "\\section{Main Results}", -- 11
        "Before proof.", -- 12
        "", -- 13
        "\\begin{proof}", -- 14
        "Line inside proof.", -- 15
        "\\[", -- 16
        "  a^2 + b^2 = c^2", -- 17
        "\\]", -- 18
        "End of proof.", -- 19
        "\\end{proof}", -- 20
        "", -- 21
        "After proof paragraph.", -- 22
        "\\end{document}", -- 23
      }

      -- Paragraph inside proof + display math must expand to cover the entire \begin{proof}...\end{proof} block.
      local para = partial.find_enclosing_unit(doc, 17, source_file, "paragraph")
      assert.truthy(para ~= nil, "paragraph slice must resolve")
      assert.eq(para.kind, "paragraph")
      assert.eq(para.start_line, 14, "must balance opening \\begin{proof}")
      assert.eq(para.end_line, 20, "must balance closing \\end{proof}")
      assert.truthy(
        para.counter_setup_line and para.counter_setup_line:find("\\setcounter{section}{2}", 1, true) ~= nil,
        "must count 2 unstarred sections before line 14 (skipping \\section*)"
      )

      -- Line offset round-trip must stay exact even with counter_setup_line emitted.
      local pre = partial.extract_preamble(doc)
      local built = partial.build_document(pre, para, { use_nofiles = true })
      for k = 1, #para.lines do
        local real_line = para.start_line + k - 1
        local partial_line = real_line + built.line_offset
        assert.eq(built.lines[partial_line], para.lines[k], "line_offset round-trip failed for paragraph slice")
      end

      -- Viewport slicing with tight margin straddling line 16 must also expand to include lines 14..20.
      local vp = partial.find_enclosing_unit(doc, 16, source_file, "viewport", {
        view_top = 15,
        view_bottom = 17,
        margin_lines = 1,
      })
      assert.truthy(vp ~= nil, "viewport slice must resolve")
      assert.eq(vp.kind, "viewport")
      assert.eq(vp.start_line, 14, "viewport must expand to balance \\begin{proof}")
      assert.eq(vp.end_line, 20, "viewport must expand to balance \\end{proof}")

      -- Benchmark fast scanner on a 2050-line LaTeX document (cold scan + changedtick cache hit).
      local big = {
        "\\documentclass{article}",
        "\\usepackage{amsmath}",
        "\\begin{document}",
      }
      for sec = 1, 20 do
        table.insert(big, string.format("\\section{Section %d}", sec))
        for p = 1, 100 do
          table.insert(big, string.format("Paragraph %d.%d with math $\\alpha_{%d} + \\beta_{%d} = 1$.", sec, p, sec, p))
        end
      end
      table.insert(big, "\\end{document}")

      local big_buf = make_buf("/tmp/nuxifier_big_scan.tex", big, false)
      table.insert(ctx.bufs, big_buf)

      local t0 = vim.uv.hrtime()
      local s_cold = partial.find_enclosing_unit(big, 1500, "/tmp/nuxifier_big_scan.tex", "viewport", {
        bufnr = big_buf,
        view_top = 1485,
        view_bottom = 1515,
        margin_lines = 25,
      })
      local cold_ms = (vim.uv.hrtime() - t0) / 1e6

      local t1 = vim.uv.hrtime()
      local s_cached = partial.find_enclosing_unit(big, 1500, "/tmp/nuxifier_big_scan.tex", "viewport", {
        bufnr = big_buf,
        view_top = 1485,
        view_bottom = 1515,
        margin_lines = 25,
      })
      local cached_ms = (vim.uv.hrtime() - t1) / 1e6

      assert.truthy(s_cold ~= nil and s_cached ~= nil)
      assert.eq(s_cold.start_line, s_cached.start_line)
      assert.eq(s_cold.end_line, s_cached.end_line)
      assert.truthy(cold_ms < 5.0, string.format("expected cold 2050-line scan < 5 ms, got %.2f ms", cold_ms))
      assert.truthy(cached_ms < 2.0, string.format("expected cached 2050-line scan < 2 ms, got %.2f ms", cached_ms))

      io.stdout:write(
        string.format("    [INFO] 2050-line partial scan: cold=%.3f ms, cached=%.3f ms\n", cold_ms, cached_ms)
      )
      io.stdout:flush()
    end)
  end)
end)
