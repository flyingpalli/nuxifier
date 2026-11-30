local lua_assert = assert
local t = _G.nuxifier_test
local describe, it, assert = t.describe, t.it, t.assert

local nuxifier = require("nuxifier")
local compiler = require("nuxifier.compiler")
local config = require("nuxifier.config")
local parser = require("nuxifier.parser")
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
---@param content string
local function write_bytes(path, content)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fd = lua_assert(io.open(path, "wb"))
  fd:write(content)
  fd:close()
end

---@param path string
---@param lines string[]
local function write_lines(path, lines)
  write_bytes(path, table.concat(lines, "\n") .. "\n")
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
  local text = read_all(path)
  local lines = vim.split(text:gsub("\n$", ""), "\n", { plain = true })
  return make_buf(path, lines, false)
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

---Wrap a string into 79-byte chunks mimicking pdfTeX's max_print_line=79 output.
---@param line string
---@return string
local function wrap_79(line)
  local parts = {}
  local i = 1
  while i <= #line do
    table.insert(parts, line:sub(i, i + 78))
    i = i + 79
  end
  return table.concat(parts, "\n")
end

---@param fn fun(ctx: { bufs: integer[], workspaces: NuxifierWorkspace[], tmp_dirs: string[] })
local function with_clean_env(fn)
  compiler.reset()
  parser.clear_diagnostics()
  config.reset()
  nuxifier.setup({})
  pcall(vim.cmd, "cclose")
  vim.fn.setqflist({}, "r")

  local ctx = {
    bufs = {},
    workspaces = {},
    tmp_dirs = {},
  }

  local ok, err = pcall(fn, ctx)

  pcall(vim.cmd, "cclose")
  vim.fn.setqflist({}, "r")
  compiler.reset()
  parser.clear_diagnostics()
  delete_bufs(ctx.bufs)
  for _, ws in ipairs(ctx.workspaces) do
    pcall(shadow.cleanup, ws, true)
  end
  for _, dir in ipairs(ctx.tmp_dirs) do
    vim.fn.delete(dir, "rf")
  end
  config.reset()
  nuxifier.setup({})

  if not ok then
    error(err, 0)
  end
end

describe("Slice 4: TeX/Biber log parser, diagnostics, :NuxifierLog, and :NuxifierOutline", function()
  it("parses multi-file errors, 79-col wrapped lines, file-stack warnings, Biber/BibTeX logs, and hbox filtering", function()
    with_clean_env(function()
      local root_dir = "/tmp/nuxifier_unit_project"
      local src_dir = "/dev/shm/nuxifier-nvim/deadbeef00112233/src"
      ---@type NuxifierWorkspace
      local ws = {
        project_hash = "deadbeef00112233",
        root_dir = root_dir,
        base_dir = "/dev/shm/nuxifier-nvim/deadbeef00112233",
        src_dir = src_dir,
        build_dir = "/dev/shm/nuxifier-nvim/deadbeef00112233/build",
        fmt_dir = "/dev/shm/nuxifier-nvim/deadbeef00112233/fmt",
        live_dir = "/dev/shm/nuxifier-nvim/deadbeef00112233/live",
        using_shm = true,
        shadowed_files = {
          [root_dir .. "/main.tex"] = src_dir .. "/main.tex",
          [root_dir .. "/sections/deep_directory_name_for_wrapping_test/analysis.tex"] = src_dir
            .. "/sections/deep_directory_name_for_wrapping_test/analysis.tex",
        },
      }

      local long_subfile_open = "("
        .. src_dir
        .. "/sections/deep_directory_name_for_wrapping_test/analysis.tex"
      local long_subfile_err = src_dir
        .. "/sections/deep_directory_name_for_wrapping_test/analysis.tex:18: Undefined control sequence."
      local long_warn = "LaTeX Warning: Reference `eq:extremely-long-fixed-point-convergence-bound-label' on page 2 undefined on input line 27."

      local tex_log = table.concat({
        "This is pdfTeX, Version 3.141592653-2.6-1.40.24 (TeX Live 2022/Debian) (preloaded format=pdflatex 2026.1.1)",
        "(" .. src_dir .. "/main.tex",
        "(/usr/share/texlive/texmf-dist/tex/latex/base/article.cls",
        "Document Class: article 2021/10/04 v1.4n Standard LaTeX document class",
        "(/usr/share/texlive/texmf-dist/tex/latex/base/size11.clo))",
        "Package hyperref Warning: Token not allowed in a PDF string (Unicode):",
        "(hyperref)                removing `\\\\' on input line 14.",
        wrap_79(long_subfile_open),
        wrap_79(long_warn),
        "Overfull \\hbox (14.234pt too wide) in paragraph at lines 29--31",
        "[]\\T1/cmr/m/n/10 Some overfull text with unbalanced ( paren",
        wrap_79(long_subfile_err),
        "l.18 \\badmacro",
        src_dir .. "/sections/deep_directory_name_for_wrapping_test/analysis.tex:18:  ==> Fatal error occurred, no output PDF file produced!",
        ")",
        "Underfull \\hbox (badness 10000) in paragraph at lines 35--36",
        "Class memoir Warning: Deprecated command \\bf",
        "(memoir)              on input line 33.",
        src_dir .. "/main.tex:40: Missing $ inserted.",
        "l.40 x_1",
        ")",
      }, "\n")

      -- Default config: show_warnings = true, show_hbox_warnings = false.
      local default_cfg = config.get()
      local items = parser.parse_log_text(tex_log, ws, nil, default_cfg)

      local err_items = {}
      local warn_items = {}
      for _, it_diag in ipairs(items) do
        if it_diag.severity == vim.diagnostic.severity.ERROR then
          table.insert(err_items, it_diag)
        elseif it_diag.severity == vim.diagnostic.severity.WARN then
          table.insert(warn_items, it_diag)
        end
      end

      -- Boilerplate `==> Fatal error occurred` should be suppressed when real errors exist.
      assert.eq(#err_items, 2, "expected 2 TeX errors, got: " .. vim.inspect(err_items))
      assert.eq(err_items[1].file, root_dir .. "/sections/deep_directory_name_for_wrapping_test/analysis.tex")
      assert.eq(err_items[1].lnum, 17, "line 18 must map to 0-indexed lnum 17")
      assert.match(err_items[1].message, "Undefined control sequence")
      assert.eq(err_items[1].source, "nuxifier")

      assert.eq(err_items[2].file, root_dir .. "/main.tex")
      assert.eq(err_items[2].lnum, 39, "line 40 must map to 0-indexed lnum 39")
      assert.match(err_items[2].message, "Missing %$ inserted")

      -- Warnings: hyperref on main.tex:14, wrapped LaTeX Warning on analysis.tex:27, memoir on main.tex:33.
      -- Hbox warnings must be filtered out when show_hbox_warnings = false.
      assert.eq(#warn_items, 3, "expected 3 warnings without hbox, got: " .. vim.inspect(warn_items))
      assert.eq(warn_items[1].file, root_dir .. "/main.tex")
      assert.eq(warn_items[1].lnum, 13)
      assert.match(warn_items[1].message, "Package hyperref Warning")
      assert.match(warn_items[1].message, "removing")

      assert.eq(warn_items[2].file, root_dir .. "/sections/deep_directory_name_for_wrapping_test/analysis.tex")
      assert.eq(warn_items[2].lnum, 26, "wrapped warning on line 27 must attribute to analysis.tex lnum 26")
      assert.match(warn_items[2].message, "eq:extremely%-long%-fixed%-point%-convergence%-bound%-label")

      assert.eq(warn_items[3].file, root_dir .. "/main.tex", "stack pop ')' must restore main.tex")
      assert.eq(warn_items[3].lnum, 32)
      assert.match(warn_items[3].message, "Class memoir Warning")

      -- Enable show_hbox_warnings = true: both Overfull and Underfull hbox warnings appear.
      local hbox_cfg = vim.deepcopy(default_cfg)
      hbox_cfg.diagnostics.show_hbox_warnings = true
      local hbox_items = parser.parse_log_text(tex_log, ws, nil, hbox_cfg)
      local hbox_matches = {}
      for _, d in ipairs(hbox_items) do
        if d.message:find("hbox", 1, true) then
          table.insert(hbox_matches, d)
        end
      end
      assert.eq(#hbox_matches, 2, "expected 2 hbox warnings when show_hbox_warnings=true")
      assert.eq(hbox_matches[1].file, root_dir .. "/sections/deep_directory_name_for_wrapping_test/analysis.tex")
      assert.eq(hbox_matches[1].lnum, 28, "at lines 29--31 -> lnum 28")
      assert.eq(hbox_matches[2].file, root_dir .. "/main.tex")
      assert.eq(hbox_matches[2].lnum, 34, "at lines 35--36 -> lnum 34")

      -- Disable show_warnings = false: warnings omitted, errors preserved.
      local no_warn_cfg = vim.deepcopy(default_cfg)
      no_warn_cfg.diagnostics.show_warnings = false
      local err_only = parser.parse_log_text(tex_log, ws, nil, no_warn_cfg)
      assert.eq(#err_only, 2, "show_warnings=false should keep only the 2 errors")

      -- Biber and BibTeX fixture parsing.
      local biber_log = table.concat({
        "INFO - This is Biber 2.18",
        "INFO - Logfile is '/dev/shm/nuxifier-nvim/deadbeef00112233/build/main.blg'",
        "INFO - Found BibTeX data source '" .. src_dir .. "/refs.bib'",
        "WARN - I didn't find a database entry for 'missing2026' (section 0)",
        "ERROR - BibTeX subsystem: /tmp/biber_tmp_xyz/refs.bib_4321.utf8, line 12, syntax error: found \"foo\", expected \",\"",
      }, "\n")
      local biber_items = parser.parse_log_text(biber_log, ws, nil, default_cfg)
      assert.eq(#biber_items, 2, "expected 1 Biber WARN + 1 Biber ERROR, got: " .. vim.inspect(biber_items))
      assert.eq(biber_items[1].source, "biber")
      assert.eq(biber_items[1].severity, vim.diagnostic.severity.WARN)
      assert.match(biber_items[1].message, "missing2026")
      assert.eq(biber_items[2].source, "biber")
      assert.eq(biber_items[2].severity, vim.diagnostic.severity.ERROR)
      assert.eq(biber_items[2].file, root_dir .. "/refs.bib", "Biber temp bib path should resolve to real refs.bib")
      assert.eq(biber_items[2].lnum, 11, "Biber line 12 -> 0-indexed lnum 11")

      local bibtex_log = table.concat({
        "Database file #1: refs.bib",
        'Warning--I didn\'t find a database entry for "ghost2026"',
        "You're missing a field name---line 10 of file refs.bib",
        "Illegal end of database file",
        "---line 22 of file refs.bib",
      }, "\n")
      local bibtex_items = parser.parse_log_text(bibtex_log, ws, nil, default_cfg)
      assert.eq(#bibtex_items, 3, "expected 1 BibTeX WARN + 2 BibTeX ERRORs, got: " .. vim.inspect(bibtex_items))
      assert.eq(bibtex_items[1].source, "bibtex")
      assert.eq(bibtex_items[1].severity, vim.diagnostic.severity.WARN)
      assert.eq(bibtex_items[2].source, "bibtex")
      assert.eq(bibtex_items[2].severity, vim.diagnostic.severity.ERROR)
      assert.eq(bibtex_items[2].file, root_dir .. "/refs.bib")
      assert.eq(bibtex_items[2].lnum, 9)
      assert.eq(bibtex_items[3].source, "bibtex")
      assert.eq(bibtex_items[3].severity, vim.diagnostic.severity.ERROR)
      assert.eq(bibtex_items[3].file, root_dir .. "/refs.bib")
      assert.eq(bibtex_items[3].lnum, 21)
    end)
  end)

  it("translates shadow paths and partial line offsets, reads logs async, and publishes/clears vim.diagnostic on real buffers", function()
    with_clean_env(function(ctx)
      local tmp_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp_dir)
      copy_tree(FIXTURE_DIR, tmp_dir)

      local main_path = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "main.tex"))
      local analysis_path = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "sections", "analysis.tex"))
      local macros_path = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "macros.tex"))

      local main_buf = load_disk_buf(main_path)
      local analysis_buf = load_disk_buf(analysis_path)
      local macros_buf = load_disk_buf(macros_path)
      table.insert(ctx.bufs, main_buf)
      table.insert(ctx.bufs, analysis_buf)
      table.insert(ctx.bufs, macros_buf)

      local project, det_err = root.detect(main_buf, config.get())
      assert.truthy(project ~= nil, "root.detect failed: " .. tostring(det_err))
      local ws, ws_err = shadow.ensure(project, config.get())
      assert.truthy(ws ~= nil, "shadow.ensure failed: " .. tostring(ws_err))
      table.insert(ctx.workspaces, ws)

      -- Write a realistic partial-build log where synthetic_file has line_offset = 12
      -- while macros.tex (in shadow src_dir) must translate path WITHOUT applying partial offset.
      local synthetic_path = vim.fs.normalize(vim.fs.joinpath(ws.src_dir, "partial_main.tex"))
      local shadow_macros = vim.fs.normalize(vim.fs.joinpath(ws.src_dir, "macros.tex"))
      ws.shadowed_files[macros_path] = shadow_macros

      ---@type NuxifierSyncMeta
      local partial_meta = {
        mode = "partial",
        live_pdf = vim.fs.joinpath(ws.live_dir, "main.pdf"),
        line_offset = 12,
        source_override = analysis_path,
        synthetic_file = synthetic_path,
      }

      local log_path = vim.fs.joinpath(ws.build_dir, "partial.log")
      write_lines(log_path, {
        "(" .. synthetic_path,
        "(" .. shadow_macros,
        shadow_macros .. ":6: Undefined control sequence.",
        ")",
        "LaTeX Warning: Citation `unknown' on page 1 undefined on input line 20.",
        synthetic_path .. ":25: Extra alignment tab has been changed to \\cr.",
        ")",
      })

      local async_items = nil
      local async_err = nil
      local invoked_sync = true
      parser.parse_log_async(log_path, ws, partial_meta, config.get(), function(items, err)
        async_items = items
        async_err = err
      end)
      -- Confirm callback did not run synchronously on the calling stack.
      if async_items ~= nil then
        invoked_sync = true
      else
        invoked_sync = false
      end
      assert.falsy(invoked_sync, "parse_log_async must deliver results asynchronously")

      wait_until(5000, function()
        return async_items ~= nil
      end, "parse_log_async completion")
      assert.eq(async_err, nil, "parse_log_async returned error: " .. tostring(async_err))
      assert.eq(#async_items, 3, "expected 3 diagnostics from partial log, got: " .. vim.inspect(async_items))

      -- macros.tex error: translated from src_dir -> root_dir, line 6 unchanged (lnum = 5).
      assert.eq(async_items[1].file, macros_path)
      assert.eq(async_items[1].lnum, 5)
      assert.eq(async_items[1].severity, vim.diagnostic.severity.ERROR)

      -- Warning in synthetic_file at line 20 -> real line 20 - 12 = 8 (lnum = 7) in sections/analysis.tex.
      assert.eq(async_items[2].file, analysis_path)
      assert.eq(async_items[2].lnum, 7)
      assert.eq(async_items[2].severity, vim.diagnostic.severity.WARN)

      -- Error in synthetic_file at line 25 -> real line 25 - 12 = 13 (lnum = 12) in sections/analysis.tex.
      assert.eq(async_items[3].file, analysis_path)
      assert.eq(async_items[3].lnum, 12)
      assert.eq(async_items[3].severity, vim.diagnostic.severity.ERROR)

      -- Publish diagnostics to real loaded buffers and verify via vim.diagnostic.get().
      local counts = parser.publish_diagnostics(async_items, project.root_dir)
      assert.eq(counts.errors, 2)
      assert.eq(counts.warnings, 1)

      local ns = parser.namespace()
      local analysis_diags = vim.diagnostic.get(analysis_buf, { namespace = ns })
      local macros_diags = vim.diagnostic.get(macros_buf, { namespace = ns })
      local main_diags = vim.diagnostic.get(main_buf, { namespace = ns })

      assert.eq(#analysis_diags, 2, "analysis_buf should receive 2 diagnostics")
      assert.eq(analysis_diags[1].lnum, 7)
      assert.eq(analysis_diags[1].severity, vim.diagnostic.severity.WARN)
      assert.eq(analysis_diags[2].lnum, 12)
      assert.eq(analysis_diags[2].severity, vim.diagnostic.severity.ERROR)

      assert.eq(#macros_diags, 1, "macros_buf should receive 1 diagnostic")
      assert.eq(macros_diags[1].lnum, 5)
      assert.eq(#main_diags, 0, "main_buf should have 0 diagnostics")

      -- Clean build publish clears stale diagnostics across all project buffers.
      local clean_counts = parser.publish_diagnostics({}, project.root_dir)
      assert.eq(clean_counts.errors, 0)
      assert.eq(clean_counts.warnings, 0)
      assert.eq(#vim.diagnostic.get(analysis_buf, { namespace = ns }), 0)
      assert.eq(#vim.diagnostic.get(macros_buf, { namespace = ns }), 0)
    end)
  end)

  it("publishes diagnostics and status counts on real pdflatex failure, opens :NuxifierLog, and clears to 0 after fix", function()
    with_clean_env(function(ctx)
      local tmp_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp_dir)
      copy_tree(FIXTURE_DIR, tmp_dir)

      local main_path = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "main.tex"))
      local analysis_path = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "sections", "analysis.tex"))

      local main_buf = load_disk_buf(main_path)
      local analysis_buf = load_disk_buf(analysis_path)
      table.insert(ctx.bufs, main_buf)
      table.insert(ctx.bufs, analysis_buf)

      local project, det_err = root.detect(main_buf, config.get())
      assert.truthy(project ~= nil, "root.detect failed: " .. tostring(det_err))
      local ws = shadow.ensure(project, config.get())
      if ws then
        table.insert(ctx.workspaces, ws)
      end

      -- Inject an undefined control sequence on line 5 of the unsaved analysis.tex buffer.
      local orig_analysis = vim.api.nvim_buf_get_lines(analysis_buf, 0, -1, false)
      local broken_analysis = vim.deepcopy(orig_analysis)
      broken_analysis[5] = "Triggering error \\nuxifierUndefinedMacroForSliceFourTest here."
      vim.api.nvim_buf_set_lines(analysis_buf, 0, -1, false, broken_analysis)
      vim.bo[analysis_buf].modified = true

      local fail_res = nil
      local started, start_err = nuxifier.full_build(main_buf, function(res)
        fail_res = res
      end)
      assert.truthy(started, "full_build failed to start: " .. tostring(start_err))

      wait_until(30000, function()
        return fail_res ~= nil
      end, "failing pdflatex build")

      assert.eq(fail_res.ok, false, "build with undefined macro must fail")

      local ns = parser.namespace()
      local diags = vim.diagnostic.get(analysis_buf, { namespace = ns })
      assert.truthy(#diags >= 1, "expected diagnostic attached to real analysis.tex buffer, got none")
      assert.eq(diags[1].severity, vim.diagnostic.severity.ERROR)
      assert.eq(diags[1].lnum, 4, "error on 1-indexed line 5 must attach to 0-indexed lnum 4")
      assert.match(diags[1].message, "Undefined control sequence")

      local st_fail = nuxifier.status(main_buf)
      assert.eq(st_fail.state, "error")
      assert.truthy(st_fail.errors >= 1, "status().errors should be >= 1 after failing build")

      -- Verify :NuxifierLog / open_log() populates quickfix cleanly in headless Neovim.
      local log_view = nuxifier.open_log(main_buf)
      assert.truthy(log_view ~= nil, "open_log() must return view metadata")
      assert.eq(log_view.kind, "quickfix")
      local qf = vim.fn.getqflist({ title = 1, items = 1 })
      assert.eq(qf.title, "Nuxifier Log")
      assert.truthy(#qf.items >= 1, "quickfix list should contain error entry")
      assert.eq(qf.items[1].lnum, 5, "quickfix entry lnum must be 1-indexed line 5")
      assert.eq(qf.items[1].type, "E")
      pcall(vim.cmd, "cclose")

      -- Fix the error in analysis_buf and rebuild.
      vim.api.nvim_buf_set_lines(analysis_buf, 0, -1, false, orig_analysis)
      vim.bo[analysis_buf].modified = false

      local ok_res = nil
      local started2, start_err2 = nuxifier.full_build(main_buf, function(res)
        ok_res = res
      end)
      assert.truthy(started2, "second full_build failed to start: " .. tostring(start_err2))

      wait_until(30000, function()
        return ok_res ~= nil
      end, "fixed pdflatex build")

      assert.eq(ok_res.ok, true, "fixed build must succeed")
      assert.eq(#vim.diagnostic.get(analysis_buf, { namespace = ns }), 0, "diagnostics must clear to 0 after clean build")
      assert.eq(#vim.diagnostic.get(main_buf, { namespace = ns }), 0, "main_buf diagnostics must be 0 after clean build")

      local st_ok = nuxifier.status(main_buf)
      assert.eq(st_ok.state, "idle")
      assert.eq(st_ok.errors, 0, "status().errors must reset to 0 after clean build")

      -- Verify :NuxifierLog on clean build opens read-only scratch buffer and loads log async.
      local clean_view = nuxifier.open_log(main_buf)
      assert.truthy(clean_view ~= nil)
      if clean_view.kind == "log_buffer" then
        assert.truthy(vim.api.nvim_buf_is_valid(clean_view.bufnr))
        wait_until(5000, function()
          local first = vim.api.nvim_buf_get_lines(clean_view.bufnr, 0, 1, false)[1] or ""
          return not vim.startswith(first, "Loading ")
        end, "async log scratch buffer load")
        assert.eq(vim.bo[clean_view.bufnr].modifiable, false, "log buffer must be read-only")
        pcall(vim.api.nvim_buf_delete, clean_view.bufnr, { force = true })
      else
        assert.eq(clean_view.kind, "quickfix")
      end

      io.stdout:write(
        string.format(
          "    [INFO] e2e diagnostics cycle: fail=%.1f ms (%d err), fixed=%.1f ms (%d err, %d warn)\n",
          fail_res.duration_ms,
          st_fail.errors,
          ok_res.duration_ms,
          st_ok.errors,
          st_ok.warnings
        )
      )
      io.stdout:flush()
    end)
  end)

  it("extracts ordered outline entries across sample_project, handles Beamer frames & cycles, and runs :NuxifierOutline", function()
    with_clean_env(function(ctx)
      local main_path = vim.fs.normalize(vim.fs.joinpath(FIXTURE_DIR, "main.tex"))
      local analysis_path = vim.fs.normalize(vim.fs.joinpath(FIXTURE_DIR, "sections", "analysis.tex"))

      local main_buf = load_disk_buf(main_path)
      table.insert(ctx.bufs, main_buf)

      local project, det_err = root.detect(main_buf, config.get())
      assert.truthy(project ~= nil, "root.detect failed: " .. tostring(det_err))

      local outline = parser.extract_outline(project)
      local expected = {
        { kind = "section", text = "Introduction", file = main_path, lnum = 21 },
        { kind = "label", text = "sec:intro", file = main_path, lnum = 22 },
        { kind = "section", text = "Convergence Analysis", file = analysis_path, lnum = 1 },
        { kind = "label", text = "sec:analysis", file = analysis_path, lnum = 2 },
        { kind = "label", text = "thm:contraction", file = analysis_path, lnum = 7 },
        { kind = "label", text = "eq:fixed-point-rate", file = analysis_path, lnum = 12 },
        { kind = "subsection", text = "Pipeline Diagram", file = analysis_path, lnum = 16 },
        { kind = "label", text = "subsec:diagram", file = analysis_path, lnum = 17 },
        { kind = "label", text = "fig:pipeline", file = analysis_path, lnum = 38 },
        { kind = "section", text = "Summary", file = main_path, lnum = 29 },
        { kind = "label", text = "sec:summary", file = main_path, lnum = 30 },
      }

      assert.eq(outline, expected, "outline entries from sample_project did not match expected order/lines")

      -- Verify :NuxifierOutline works cleanly in headless fallback mode (populates quickfix).
      vim.api.nvim_set_current_buf(main_buf)
      local cmd_ok, cmd_err = pcall(vim.cmd, "NuxifierOutline")
      assert.truthy(cmd_ok, ":NuxifierOutline failed in headless mode: " .. tostring(cmd_err))
      local qf = vim.fn.getqflist({ title = 1, items = 1 })
      assert.eq(qf.title, "Nuxifier Outline")
      assert.eq(#qf.items, #expected)
      assert.eq(qf.items[3].lnum, 1)
      pcall(vim.cmd, "cclose")

      -- Verify custom vim.ui.select integration jumps to chosen file and line.
      local orig_select = vim.ui.select
      local select_called = false
      vim.ui.select = function(items, opts, on_choice)
        select_called = true
        assert.truthy(type(opts.format_item) == "function")
        assert.match(opts.format_item(items[7]), "Pipeline Diagram")
        on_choice(items[7]) -- subsection "Pipeline Diagram" at sections/analysis.tex:16
      end
      local ok_sel, sel_err = pcall(nuxifier.outline, main_buf)
      vim.ui.select = orig_select
      assert.truthy(ok_sel, "outline() with custom vim.ui.select failed: " .. tostring(sel_err))
      assert.truthy(select_called, "custom vim.ui.select should be invoked when overridden")
      assert.eq(vim.fs.normalize(vim.api.nvim_buf_get_name(0)), analysis_path)
      assert.eq(vim.api.nvim_win_get_cursor(0)[1], 16)
      table.insert(ctx.bufs, vim.api.nvim_get_current_buf())

      -- Verify chapters, subsubsections, Beamer frames, comment ignoring, and \input cycle guard.
      local cyc_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, cyc_dir)
      local a_path = vim.fs.normalize(vim.fs.joinpath(cyc_dir, "a.tex"))
      local b_path = vim.fs.normalize(vim.fs.joinpath(cyc_dir, "b.tex"))
      write_lines(a_path, {
        "\\documentclass{beamer}",
        "\\begin{document}",
        "% \\section{Commented Out}",
        "\\chapter[Short]{Foundations}",
        "\\begin{frame}[fragile]{Inline Frame Title}",
        "\\end{frame}",
        "\\begin{frame}",
        "  \\frametitle{Deferred Frame Title}",
        "\\end{frame}",
        "\\input{b}",
        "\\subsubsection*{Final Notes}",
        "\\end{document}",
      })
      write_lines(b_path, {
        "\\section{Cyclic Section}",
        "\\input{a}",
      })

      local cyc_proj = {
        root_dir = cyc_dir,
        main_tex = a_path,
        jobname = "a",
        engine = "pdflatex",
        project_hash = "0000111122223333",
      }
      local cyc_outline = parser.extract_outline(cyc_proj)
      assert.eq(cyc_outline, {
        { kind = "chapter", text = "Foundations", file = a_path, lnum = 4 },
        { kind = "frame", text = "Inline Frame Title", file = a_path, lnum = 5 },
        { kind = "frame", text = "Deferred Frame Title", file = a_path, lnum = 7 },
        { kind = "section", text = "Cyclic Section", file = b_path, lnum = 1 },
        { kind = "subsubsection", text = "Final Notes", file = a_path, lnum = 11 },
      })
    end)
  end)
end)
