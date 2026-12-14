local lua_assert = assert
local t = _G.nuxifier_test
local describe, it, assert = t.describe, t.it, t.assert

local nuxifier = require("nuxifier")
local compiler = require("nuxifier.compiler")
local config = require("nuxifier.config")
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
local function with_clean_preamble_env(fn)
  compiler.reset()
  preamble.reset()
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
  delete_bufs(ctx.bufs)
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

---@param list string[]
---@param target string
---@return boolean
local function contains(list, target)
  for _, item in ipairs(list) do
    if item == target then
      return true
    end
  end
  return false
end

describe("Slice 3: preamble analysis, dependency hashing, .fmt dumping, and poison fallback", function()
  it("computes prefix split and preserves exact 1-to-1 line numbers on sample_project (default and % !nuxifier-endofdump)", function()
    with_clean_preamble_env(function(ctx)
      local main_tex = vim.fs.joinpath(FIXTURE_DIR, "main.tex")
      local orig_lines = read_lines(main_tex)
      local buf_main = make_buf(main_tex, orig_lines, false)
      table.insert(ctx.bufs, buf_main)

      local cfg = nuxifier.setup({ preamble = { mode = "auto" } })
      local project = lua_assert(root.detect(buf_main, cfg))

      -- 1. Default quarantine mode splits immediately before \usepackage{tikz} (line 9), keeping \input{macros} (line 8).
      local plan_default = preamble.analyze(project, orig_lines, cfg)
      assert.eq(plan_default.supported, true, "default plan should be supported")
      assert.eq(plan_default.reason, nil)
      assert.eq(plan_default.document_line, 18, "\\begin{document} is on line 18")
      assert.eq(plan_default.split_line, 9, "default split must stop right before \\usepackage{tikz} on line 9")
      assert.eq(#plan_default.dumped_lines, 8)
      assert.eq(plan_default.dumped_lines[8], "\\input{macros}")
      assert.eq(#plan_default.tail_lines, 9)
      assert.eq(plan_default.tail_lines[1], "\\usepackage{tikz}")
      assert.match(plan_default.hash, "^[0-9a-f]+$")
      assert.eq(#plan_default.hash, 64)
      assert.truthy(
        contains(plan_default.dependencies, vim.fs.joinpath(FIXTURE_DIR, "macros.tex")),
        "default plan must include local macros.tex dependency"
      )

      -- Verify exact 1-to-1 line preservation in build_shadow_main.
      local shadow_default = preamble.build_shadow_main(orig_lines, plan_default)
      assert.eq(#shadow_default, #orig_lines, "shadow main must preserve total line count")
      for i = 1, plan_default.split_line - 1 do
        assert.eq(shadow_default[i], "%", "dumped prefix line " .. i .. " must be replaced with %")
      end
      for i = plan_default.split_line, #orig_lines do
        assert.eq(shadow_default[i], orig_lines[i], "line " .. i .. " must remain identical")
      end
      assert.eq(shadow_default[18], "\\begin{document}")

      -- 2. Explicit % !nuxifier-endofdump placed right before \begin{document} (line 17) dumps full preamble.
      local full_marker_lines = vim.deepcopy(orig_lines)
      full_marker_lines[17] = "% !nuxifier-endofdump"
      local plan_full_marker = preamble.analyze(project, full_marker_lines, cfg)
      assert.eq(plan_full_marker.supported, true)
      assert.eq(plan_full_marker.document_line, 18)
      assert.eq(plan_full_marker.split_line, 18, "split_line must be immediately after marker line 17")
      assert.eq(#plan_full_marker.dumped_lines, 17)
      assert.eq(#plan_full_marker.tail_lines, 0)
      assert.truthy(plan_full_marker.hash ~= plan_default.hash, "different dumped prefix must change hash")

      local shadow_full_marker = preamble.build_shadow_main(full_marker_lines, plan_full_marker)
      assert.eq(#shadow_full_marker, #full_marker_lines)
      for i = 1, 17 do
        assert.eq(shadow_full_marker[i], "%")
      end
      for i = 18, #full_marker_lines do
        assert.eq(shadow_full_marker[i], full_marker_lines[i])
      end

      -- 3. Explicit % !nuxifier-endofdump placed after tikz (before biblatex) splits after marker without reordering.
      local mid_marker_lines = vim.deepcopy(orig_lines)
      table.insert(mid_marker_lines, 11, "  % !nuxifier-endofdump  ")
      local plan_mid = preamble.analyze(project, mid_marker_lines, cfg)
      assert.eq(plan_mid.supported, true)
      assert.eq(plan_mid.document_line, 19)
      assert.eq(plan_mid.split_line, 12, "split_line must be line 12 right after marker on line 11")
      assert.eq(plan_mid.tail_lines[1], "\\usepackage[backend=biber,style=alphabetic]{biblatex}")

      local shadow_mid = preamble.build_shadow_main(mid_marker_lines, plan_mid)
      assert.eq(#shadow_mid, #mid_marker_lines)
      assert.eq(shadow_mid[11], "%")
      assert.eq(shadow_mid[12], mid_marker_lines[12])
      assert.eq(shadow_mid[19], "\\begin{document}")

      -- 4. Multi-line unsafe \usepackage and \addbibresource / \bibliography split cleanly before command start.
      local multiline_lines = {
        "\\documentclass{article}",
        "\\usepackage{amsmath}",
        "\\usepackage[",
        "  backend=biber,",
        "]{biblatex}",
        "\\begin{document}",
        "Hello",
        "\\end{document}",
      }
      local plan_multi = preamble.analyze(project, multiline_lines, cfg)
      assert.eq(plan_multi.supported, true)
      assert.eq(plan_multi.split_line, 3, "multiline unsafe \\usepackage must split at its opening line")

      local bib_cmd_lines = {
        "\\documentclass{article}",
        "\\usepackage{amsmath}",
        "\\addbibresource{refs.bib}",
        "\\begin{document}",
        "Hello",
        "\\end{document}",
      }
      local plan_bib_cmd = preamble.analyze(project, bib_cmd_lines, cfg)
      assert.eq(plan_bib_cmd.supported, true)
      assert.eq(plan_bib_cmd.split_line, 3, "must split before \\addbibresource")

      local legacy_bib_lines = {
        "\\documentclass{article}",
        "\\usepackage{amsmath}",
        "\\bibliography{refs}",
        "\\begin{document}",
        "Hello",
        "\\end{document}",
      }
      local plan_legacy_bib = preamble.analyze(project, legacy_bib_lines, cfg)
      assert.eq(plan_legacy_bib.supported, true)
      assert.eq(plan_legacy_bib.split_line, 3, "must split before \\bibliography")
    end)
  end)

  it("invalidates hash on dirty macros.tex edits, resolves recursive .sty/.cls deps, and guards against \\input cycles", function()
    with_clean_preamble_env(function(ctx)
      local main_tex = vim.fs.joinpath(FIXTURE_DIR, "main.tex")
      local macros_tex = vim.fs.joinpath(FIXTURE_DIR, "macros.tex")
      local main_lines = read_lines(main_tex)
      local macros_lines = read_lines(macros_tex)

      local buf_main = make_buf(main_tex, main_lines, false)
      local buf_macros = make_buf(macros_tex, macros_lines, false)
      table.insert(ctx.bufs, buf_main)
      table.insert(ctx.bufs, buf_macros)

      local cfg = nuxifier.setup({ preamble = { mode = "auto" } })
      local project = lua_assert(root.detect(buf_main, cfg))

      local plan_base = preamble.analyze(project, main_lines, cfg)
      assert.eq(plan_base.supported, true)
      assert.truthy(contains(plan_base.dependencies, macros_tex))

      -- Modify macros.tex in memory (dirty buffer, disk untouched) -> hash must change.
      local edited_macros = vim.deepcopy(macros_lines)
      table.insert(edited_macros, "\\newcommand{\\Z}{\\mathbb{Z}}")
      vim.api.nvim_buf_set_lines(buf_macros, 0, -1, false, edited_macros)
      vim.bo[buf_macros].modified = true

      local plan_dirty = preamble.analyze(project, main_lines, cfg)
      assert.eq(plan_dirty.supported, true)
      assert.truthy(plan_dirty.hash ~= plan_base.hash, "dirty buffer edit in macros.tex must invalidate preamble hash")

      -- Reset dirty buffer -> hash must match original baseline deterministically.
      vim.api.nvim_buf_set_lines(buf_macros, 0, -1, false, macros_lines)
      vim.bo[buf_macros].modified = false
      local plan_restored = preamble.analyze(project, main_lines, cfg)
      assert.eq(plan_restored.hash, plan_base.hash, "restoring macros.tex must reproduce original hash")

      -- Editing a preamble line in main.tex must also invalidate the hash.
      local edited_main = vim.deepcopy(main_lines)
      edited_main[6] = "\\usepackage[margin=1.2in]{geometry}"
      local plan_edited_main = preamble.analyze(project, edited_main, cfg)
      assert.truthy(plan_edited_main.hash ~= plan_base.hash, "preamble line edit must invalidate hash")

      -- NUL bytes in lines must hash cleanly without raising Vim:E976.
      local nul_hash = preamble.compute_hash("pdflatex", { "\\documentclass{article}", "a\0b" }, {})
      assert.match(nul_hash, "^[0-9a-f]+$")
      assert.eq(#nul_hash, 64)

      -- Recursive local .cls -> .sty -> cyclic \input stubs -> leaf \InputIfFileExists.
      local tmp_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp_dir)
      local my_cls = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "mycls.cls"))
      local my_sty = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "localpkg.sty"))
      local cyc_a = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "cycle_a.tex"))
      local cyc_b = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "cycle_b.tex"))
      local leaf = vim.fs.normalize(vim.fs.joinpath(tmp_dir, "sub", "leaf.tex"))

      write_lines(my_cls, {
        "\\LoadClass{article}",
        "\\RequirePackage{localpkg}",
      })
      write_lines(my_sty, {
        "\\RequirePackage{amsmath}",
        "\\input{cycle_a}",
      })
      write_lines(cyc_a, {
        "% Mutually recursive input stub A",
        "\\input{cycle_b}",
      })
      write_lines(cyc_b, {
        "% Mutually recursive input stub B",
        "\\input{cycle_a}",
        "\\InputIfFileExists{sub/leaf}{}{}",
      })
      write_lines(leaf, {
        "\\newcommand{\\leafval}{v1}",
      })

      local cyc_preamble = {
        "\\documentclass{mycls}",
        "\\usepackage{amsmath}",
      }
      local deps = preamble.collect_dependencies(tmp_dir, cyc_preamble)
      assert.eq(#deps, 5, "should resolve all 5 local files and terminate cleanly despite cycle")
      assert.truthy(contains(deps, my_cls))
      assert.truthy(contains(deps, my_sty))
      assert.truthy(contains(deps, cyc_a))
      assert.truthy(contains(deps, cyc_b))
      assert.truthy(contains(deps, leaf))

      local h1 = preamble.compute_hash("pdflatex", cyc_preamble, deps)
      write_lines(leaf, { "\\newcommand{\\leafval}{v2}" })
      local h2 = preamble.compute_hash("pdflatex", cyc_preamble, deps)
      assert.truthy(h1 ~= h2, "editing deeply nested dependency leaf.tex must change hash")
    end)
  end)

  it("skips .fmt dumping for lualatex, xelatex, beamer, standalone, and disabled config", function()
    with_clean_preamble_env(function()
      local cfg = nuxifier.setup({})
      local article_lines = {
        "\\documentclass{article}",
        "\\usepackage{amsmath}",
        "\\begin{document}",
        "Hello",
        "\\end{document}",
      }

      local proj_lua = {
        root_dir = FIXTURE_DIR,
        main_tex = vim.fs.joinpath(FIXTURE_DIR, "main.tex"),
        jobname = "main",
        engine = "lualatex",
        project_hash = "aaaaaaaaaaaaaaaa",
      }
      local plan_lua = preamble.analyze(proj_lua, article_lines, cfg)
      assert.eq(plan_lua.supported, false)
      assert.match(plan_lua.reason, "engine")

      local proj_xe = vim.deepcopy(proj_lua)
      proj_xe.engine = "xelatex"
      local plan_xe = preamble.analyze(proj_xe, article_lines, cfg)
      assert.eq(plan_xe.supported, false)
      assert.match(plan_xe.reason, "engine")

      local proj_pdf = vim.deepcopy(proj_lua)
      proj_pdf.engine = "pdflatex"

      local beamer_lines = {
        "\\documentclass[",
        "  aspectratio=169",
        "]{beamer}",
        "\\usepackage{amsmath}",
        "% !nuxifier-endofdump",
        "\\begin{document}",
        "\\begin{frame}Hi\\end{frame}",
        "\\end{document}",
      }
      local plan_beamer = preamble.analyze(proj_pdf, beamer_lines, cfg)
      assert.eq(plan_beamer.supported, false, "beamer must be skipped even with explicit marker")
      assert.match(plan_beamer.reason, "beamer")

      local standalone_lines = {
        "\\documentclass{standalone}",
        "\\usepackage{amsmath}",
        "\\begin{document}",
        "Hi",
        "\\end{document}",
      }
      local plan_standalone = preamble.analyze(proj_pdf, standalone_lines, cfg)
      assert.eq(plan_standalone.supported, false, "standalone must be skipped")
      assert.match(plan_standalone.reason, "standalone")

      -- Config toggle checks.
      local cfg_disabled = vim.tbl_deep_extend("force", {}, cfg, { preamble = { enabled = false } })
      assert.eq(preamble.analyze(proj_pdf, article_lines, cfg_disabled).supported, false)

      local cfg_off = vim.tbl_deep_extend("force", {}, cfg, { preamble = { mode = "off" } })
      assert.eq(preamble.analyze(proj_pdf, article_lines, cfg_off).supported, false)

      -- build_shadow_main leaves unsupported documents unchanged.
      assert.eq(preamble.build_shadow_main(beamer_lines, plan_beamer), beamer_lines)
    end)
  end)

  it("dumps real .fmt via pdftex -ini, reuses cached .fmt, preserves SyncTeX lines, and benchmarks cold vs .fmt compile", function()
    assert.eq(vim.fn.executable("pdftex"), 1, "pdftex must be installed")
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be installed")
    assert.eq(vim.fn.executable("biber"), 1, "biber must be installed")
    assert.eq(vim.fn.executable("pdftotext"), 1, "pdftotext must be installed")

    with_clean_preamble_env(function(ctx)
      -- Part A: Direct ensure_format + full compiler integration on sample_project (default quarantine split).
      local main_tex = vim.fs.joinpath(FIXTURE_DIR, "main.tex")
      local main_lines = read_lines(main_tex)
      local buf_main = make_buf(main_tex, main_lines, false)
      table.insert(ctx.bufs, buf_main)

      local cfg = nuxifier.setup({
        shadow = { prefer_shm = true },
        preamble = { enabled = true, mode = "auto" },
        compiler = { max_reruns = 3, bib_tool = "auto" },
        warm_worker = { enabled = false },
      })
      local project = lua_assert(root.detect(buf_main, cfg))
      local ws = lua_assert(shadow.ensure(project, cfg))
      table.insert(ctx.workspaces, ws)

      local plan = preamble.analyze(project, main_lines, cfg)
      assert.eq(plan.supported, true)
      assert.eq(plan.split_line, 9)

      -- Direct ensure_format cold dump -> cached reuse.
      local fmt_res1 = nil
      preamble.ensure_format(project, ws, plan, cfg, function(r)
        fmt_res1 = r
      end)
      wait_until(30000, function()
        return fmt_res1 ~= nil
      end, "cold pdftex -ini dump should finish")

      assert.eq(fmt_res1.ok, true, "cold dump failed: " .. tostring(fmt_res1.err))
      assert.eq(fmt_res1.cached, false, "first dump must not report cached")
      assert.truthy(fmt_res1.fmt_path ~= nil and vim.uv.fs_stat(fmt_res1.fmt_path).size > 100000)

      local fmt_res2 = nil
      preamble.ensure_format(project, ws, plan, cfg, function(r)
        fmt_res2 = r
      end)
      wait_until(5000, function()
        return fmt_res2 ~= nil
      end, "cached ensure_format should return immediately")

      assert.eq(fmt_res2.ok, true)
      assert.eq(fmt_res2.cached, true, "second ensure_format with identical hash must hit cache")
      assert.eq(fmt_res2.fmt_path, fmt_res1.fmt_path)

      -- Clear fmt cache and run through compiler.run_now to verify dumping_preamble state and cached reuse.
      preamble.clear_cache(ws)
      local saw_dumping = false
      local build1 = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "manual",
        bufnr = buf_main,
        sync_to_root = false,
      }, function(r)
        build1 = r
      end)
      wait_until(30000, function()
        if nuxifier.status(buf_main).state == "dumping_preamble" then
          saw_dumping = true
        end
        return build1 ~= nil
      end, "default-split full build should complete")

      assert.eq(build1.ok, true)
      assert.eq(build1.used_fmt, true, "compiler build must use dumped .fmt")
      assert.eq(build1.pdf_updated, true)
      assert.truthy(saw_dumping, "status() should transition through dumping_preamble on cold dump")
      local st_default = nuxifier.status(buf_main)
      assert.eq(st_default.state, "idle")
      assert.eq(st_default.preamble_cached, true)
      assert.eq(st_default.preamble_poisoned, false)
      assert.eq(compiler.get_state(project.project_hash).preamble_dumps, 1)

      local pdf_text_default = extract_pdf_text(build1.live_pdf)
      assert.truthy(pdf_text_default:find("Theorem 2.1", 1, true) ~= nil)
      assert.truthy(pdf_text_default:find("[Knu84]", 1, true) ~= nil)
      assert.eq(pdf_text_default:find("??", 1, true), nil)

      -- Second single-pass edit build reuses cached .fmt without re-dumping.
      local build_default_cached = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "edit",
        bufnr = buf_main,
        sync_to_root = false,
      }, function(r)
        build_default_cached = r
      end)
      wait_until(30000, function()
        return build_default_cached ~= nil
      end, "cached default-split single-pass edit build should complete")

      assert.eq(build_default_cached.ok, true)
      assert.eq(build_default_cached.used_fmt, true)
      assert.eq(compiler.get_state(project.project_hash).preamble_dumps, 1, "cached .fmt must not re-dump")

      -- Verify SyncTeX 1-to-1 line number mapping on padded shadow main.tex line 25.
      if vim.fn.executable("synctex") == 1 then
        local shadow_main = vim.fs.joinpath(ws.src_dir, "main.tex")
        local st_res = vim
          .system({ "synctex", "view", "-i", "25:1:" .. shadow_main, "-o", build_default_cached.live_pdf }, { text = true })
          :wait(5000)
        assert.eq(st_res.code, 0)
        assert.truthy((st_res.stdout or ""):find("Page:1", 1, true) ~= nil, "SyncTeX line 25 must map to Page 1")
      end

      -- Part B: Benchmark cold plain pdflatex vs cached .fmt (with % !nuxifier-endofdump before \begin{document}).
      local tmp_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp_dir)
      local bench_dir = vim.fs.joinpath(tmp_dir, "bench_sample")
      copy_tree(FIXTURE_DIR, bench_dir)
      local bench_main = vim.fs.joinpath(bench_dir, "main.tex")
      local bench_lines = read_lines(bench_main)
      bench_lines[17] = "% !nuxifier-endofdump"
      write_lines(bench_main, bench_lines)

      local buf_bench = load_disk_buf(bench_main)
      table.insert(ctx.bufs, buf_bench)

      -- 1. Plain pdflatex baseline (preamble disabled): prime aux/bbl, then measure single-pass plain compile.
      local cfg_plain = nuxifier.setup({
        shadow = { prefer_shm = true },
        preamble = { enabled = false },
        compiler = { max_reruns = 3, bib_tool = "auto" },
      })
      local proj_bench = lua_assert(root.detect(buf_bench, cfg_plain))
      local ws_bench = lua_assert(shadow.ensure(proj_bench, cfg_plain))
      table.insert(ctx.workspaces, ws_bench)

      local plain_full = nil
      compiler.run_now(proj_bench, {
        mode = "full",
        trigger = "manual",
        bufnr = buf_bench,
        sync_to_root = false,
      }, function(r)
        plain_full = r
      end)
      wait_until(30000, function()
        return plain_full ~= nil
      end, "plain full baseline should complete")
      assert.eq(plain_full.ok, true)
      assert.eq(plain_full.used_fmt, false)

      local plain_single = nil
      compiler.run_now(proj_bench, {
        mode = "full",
        trigger = "edit",
        bufnr = buf_bench,
        sync_to_root = false,
      }, function(r)
        plain_single = r
      end)
      wait_until(30000, function()
        return plain_single ~= nil
      end, "plain single-pass baseline should complete")
      assert.eq(plain_single.ok, true)
      assert.eq(plain_single.used_fmt, false)

      -- 2. Enable .fmt with % !nuxifier-endofdump: cold dump + single-pass, then cached single-pass.
      nuxifier.setup({
        shadow = { prefer_shm = true },
        preamble = { enabled = true, mode = "auto" },
        compiler = { max_reruns = 3, bib_tool = "auto" },
      })

      local fmt_cold = nil
      compiler.run_now(proj_bench, {
        mode = "full",
        trigger = "edit",
        bufnr = buf_bench,
        sync_to_root = false,
      }, function(r)
        fmt_cold = r
      end)
      wait_until(30000, function()
        return fmt_cold ~= nil
      end, "cold endofdump .fmt compile should complete")
      assert.eq(fmt_cold.ok, true)
      assert.eq(fmt_cold.used_fmt, true)

      local fmt_cached = nil
      compiler.run_now(proj_bench, {
        mode = "full",
        trigger = "edit",
        bufnr = buf_bench,
        sync_to_root = false,
      }, function(r)
        fmt_cached = r
      end)
      wait_until(30000, function()
        return fmt_cached ~= nil
      end, "cached endofdump .fmt compile should complete")
      assert.eq(fmt_cached.ok, true)
      assert.eq(fmt_cached.used_fmt, true)

      local pdf_text_bench = extract_pdf_text(fmt_cached.live_pdf)
      assert.truthy(pdf_text_bench:find("Theorem 2.1", 1, true) ~= nil)
      assert.truthy(pdf_text_bench:find("[Knu84]", 1, true) ~= nil)
      assert.eq(pdf_text_bench:find("??", 1, true), nil)

      local speedup_pct = ((plain_single.duration_ms - fmt_cached.duration_ms) / plain_single.duration_ms) * 100
      assert.truthy(
        fmt_cached.duration_ms < plain_single.duration_ms,
        string.format(
          "expected cached endofdump .fmt (%.1f ms) to be faster than plain pdflatex (%.1f ms)",
          fmt_cached.duration_ms,
          plain_single.duration_ms
        )
      )

      io.stdout:write(
        string.format(
          "    [INFO] benchmark sample_project: plain_single=%.1f ms, default_fmt_single=%.1f ms (dump=%.1f ms), endofdump_fmt_cold=%.1f ms, endofdump_fmt_cached=%.1f ms (%.1f%% faster)\n",
          plain_single.duration_ms,
          build_default_cached.duration_ms,
          fmt_res1.duration_ms,
          fmt_cold.duration_ms,
          fmt_cached.duration_ms,
          speedup_pct
        )
      )
      io.stdout:flush()
    end)
  end)

  it("poisons failing dumps and corrupted .fmt files, falls back to plain pdflatex, and recovers via :NuxifierRebuildPreamble", function()
    assert.eq(vim.fn.executable("pdftex"), 1, "pdftex must be installed")
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be installed")

    with_clean_preamble_env(function(ctx)
      local tmp_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp_dir)

      local cfg = nuxifier.setup({
        shadow = { prefer_shm = true },
        preamble = { enabled = true, mode = "auto" },
        compiler = { max_reruns = 2, bib_tool = "auto", sync_pdf_to_root = false },
      })

      -- Part A: Failing pdftex -ini dump (\dump inside an open \begingroup) poisons hash and succeeds via plain fallback.
      local group_dir = vim.fs.joinpath(tmp_dir, "group_fail")
      local group_main = vim.fs.joinpath(group_dir, "main.tex")
      local group_lines = {
        "\\documentclass{article}",
        "\\usepackage{amsmath}",
        "\\begingroup",
        "% !nuxifier-endofdump",
        "\\endgroup",
        "\\begin{document}",
        "Plain fallback works even when initex dump fails inside a group.",
        "\\end{document}",
      }
      write_lines(group_main, group_lines)
      local buf_group = load_disk_buf(group_main)
      table.insert(ctx.bufs, buf_group)

      local proj_group = lua_assert(root.detect(buf_group, cfg))
      local ws_group = lua_assert(shadow.ensure(proj_group, cfg))
      table.insert(ctx.workspaces, ws_group)
      local plan_group = preamble.analyze(proj_group, group_lines, cfg)
      assert.eq(plan_group.supported, true)

      local res_group = nil
      compiler.run_now(proj_group, {
        mode = "full",
        trigger = "manual",
        bufnr = buf_group,
        sync_to_root = false,
      }, function(r)
        res_group = r
      end)
      wait_until(30000, function()
        return res_group ~= nil
      end, "dump-failure plain fallback build should complete")

      assert.eq(res_group.ok, true, "plain pdflatex fallback must succeed after failing dump")
      assert.eq(res_group.used_fmt, false, "fallback build must report used_fmt = false")
      assert.eq(res_group.pdf_updated, true)
      assert.eq(preamble.is_poisoned(proj_group.project_hash, plan_group.hash), true, "failed dump hash must be poisoned")
      local st_group = nuxifier.status(buf_group)
      assert.eq(st_group.preamble_poisoned, true)
      assert.eq(st_group.preamble_cached, false)

      -- Also verify direct invalid macro in preamble fails ensure_format and poisons the hash.
      local bad_macro_lines = {
        "\\documentclass{article}",
        "\\undefinednuxifierpreamblemacro",
        "\\begin{document}",
        "Hi",
        "\\end{document}",
      }
      local plan_bad = preamble.analyze(proj_group, bad_macro_lines, cfg)
      assert.eq(plan_bad.supported, true)
      local bad_fmt_res = nil
      preamble.ensure_format(proj_group, ws_group, plan_bad, cfg, function(r)
        bad_fmt_res = r
      end)
      wait_until(20000, function()
        return bad_fmt_res ~= nil
      end, "invalid macro dump should fail")
      assert.eq(bad_fmt_res.ok, false)
      assert.eq(preamble.is_poisoned(proj_group.project_hash, plan_bad.hash), true)

      -- Part A2: Valid .fmt that fails at runtime on first use triggers plain fallback and poisons the hash.
      local hook_dir = vim.fs.joinpath(tmp_dir, "first_use_fail")
      local hook_main = vim.fs.joinpath(hook_dir, "main.tex")
      local hook_lines = {
        "\\documentclass{article}",
        "\\let\\nuxorigdump\\dump",
        "\\def\\dump{\\gdef\\nuxwasdumped{1}\\nuxorigdump}",
        "% !nuxifier-endofdump",
        "\\begin{document}",
        "\\ifdefined\\nuxwasdumped\\errmessage{Simulated dump-incompatible hook}\\fi",
        "Plain fallback recovers from first-use format compile error.",
        "\\end{document}",
      }
      write_lines(hook_main, hook_lines)
      local buf_hook = load_disk_buf(hook_main)
      table.insert(ctx.bufs, buf_hook)

      local proj_hook = lua_assert(root.detect(buf_hook, cfg))
      local ws_hook = lua_assert(shadow.ensure(proj_hook, cfg))
      table.insert(ctx.workspaces, ws_hook)
      local plan_hook = preamble.analyze(proj_hook, hook_lines, cfg)
      assert.eq(plan_hook.supported, true)

      local res_hook = nil
      compiler.run_now(proj_hook, {
        mode = "full",
        trigger = "manual",
        bufnr = buf_hook,
        sync_to_root = false,
      }, function(r)
        res_hook = r
      end)
      wait_until(30000, function()
        return res_hook ~= nil
      end, "first-use .fmt failure should retry with plain pdflatex and succeed")

      assert.eq(res_hook.ok, true, "plain pdflatex retry must succeed on first-use .fmt runtime error")
      assert.eq(res_hook.used_fmt, false)
      assert.eq(res_hook.pdf_updated, true)
      assert.eq(preamble.is_poisoned(proj_hook.project_hash, plan_hook.hash), true)
      assert.eq(nuxifier.status(buf_hook).preamble_poisoned, true)
      assert.eq(nuxifier.status(buf_hook).preamble_cached, false)

      -- Part B: Corrupted .fmt on sample_project copy -> plain fallback succeeds -> poison set -> :NuxifierRebuildPreamble recovers.
      local corrupt_dir = vim.fs.joinpath(tmp_dir, "corrupt_sample")
      copy_tree(FIXTURE_DIR, corrupt_dir)
      local corrupt_main = vim.fs.joinpath(corrupt_dir, "main.tex")
      local buf_corrupt = load_disk_buf(corrupt_main)
      table.insert(ctx.bufs, buf_corrupt)

      local proj_corrupt = lua_assert(root.detect(buf_corrupt, cfg))
      local ws_corrupt = lua_assert(shadow.ensure(proj_corrupt, cfg))
      table.insert(ctx.workspaces, ws_corrupt)
      local plan_corrupt = preamble.analyze(proj_corrupt, read_lines(corrupt_main), cfg)
      assert.eq(plan_corrupt.supported, true)

      -- Pre-seed a corrupted .fmt file at the exact cache path so first compile using .fmt fails.
      local fmt_path = preamble.resolve_fmt_path(ws_corrupt, proj_corrupt, plan_corrupt.hash)
      write_bytes(fmt_path, "CORRUPTED_NUXIFIER_FMT_DATA")

      local res_corrupt = nil
      compiler.run_now(proj_corrupt, {
        mode = "full",
        trigger = "manual",
        bufnr = buf_corrupt,
        sync_to_root = false,
      }, function(r)
        res_corrupt = r
      end)
      wait_until(30000, function()
        return res_corrupt ~= nil
      end, "corrupted .fmt fallback build should complete")

      assert.eq(res_corrupt.ok, true, "automatic plain pdflatex retry must succeed after corrupted .fmt")
      assert.eq(res_corrupt.used_fmt, false)
      assert.eq(res_corrupt.pdf_updated, true)
      assert.eq(
        preamble.is_poisoned(proj_corrupt.project_hash, plan_corrupt.hash),
        true,
        "corrupted .fmt must poison (project_hash, preamble_hash)"
      )
      local st_poisoned = nuxifier.status(buf_corrupt)
      assert.eq(st_poisoned.preamble_poisoned, true)
      assert.eq(st_poisoned.preamble_cached, false)

      -- Subsequent build while poisoned skips .fmt and succeeds via plain pdflatex.
      local res_still_poisoned = nil
      compiler.run_now(proj_corrupt, {
        mode = "full",
        trigger = "edit",
        bufnr = buf_corrupt,
        sync_to_root = false,
      }, function(r)
        res_still_poisoned = r
      end)
      wait_until(30000, function()
        return res_still_poisoned ~= nil
      end, "poisoned build should skip .fmt and succeed")
      assert.eq(res_still_poisoned.ok, true)
      assert.eq(res_still_poisoned.used_fmt, false)

      -- Recover via :NuxifierRebuildPreamble user command on the active buffer.
      local prev_runs = compiler.get_state(proj_corrupt.project_hash).run_count
      vim.api.nvim_set_current_buf(buf_corrupt)
      vim.cmd("NuxifierRebuildPreamble")

      wait_until(30000, function()
        local qs = compiler.get_state(proj_corrupt.project_hash)
        return qs ~= nil and qs.run_count > prev_runs and not qs.has_active_run and qs.last_result ~= nil
      end, ":NuxifierRebuildPreamble should clear poison, re-dump .fmt, and finish compiling")

      local qs_after = compiler.get_state(proj_corrupt.project_hash)
      assert.eq(qs_after.last_result.ok, true, "rebuild after :NuxifierRebuildPreamble must succeed")
      assert.eq(qs_after.last_result.used_fmt, true, "rebuild must compile using fresh .fmt")
      assert.eq(preamble.is_poisoned(proj_corrupt.project_hash, plan_corrupt.hash), false, "poison must be cleared")

      local st_recovered = nuxifier.status(buf_corrupt)
      assert.eq(st_recovered.state, "idle")
      assert.eq(st_recovered.preamble_poisoned, false)
      assert.eq(st_recovered.preamble_cached, true)

      local rebuilt_stat = vim.uv.fs_stat(fmt_path)
      assert.truthy(
        rebuilt_stat ~= nil and rebuilt_stat.size > 100000,
        "rebuilt .fmt on disk must replace corrupted bytes with a valid format"
      )

      io.stdout:write(
        string.format(
          "    [INFO] poison fallback & recovery: dump-fail fallback=%.1f ms, corrupt-fmt fallback=%.1f ms, rebuild=%.1f ms (%d bytes .fmt)\n",
          res_group.duration_ms,
          res_corrupt.duration_ms,
          qs_after.last_result.duration_ms,
          rebuilt_stat.size
        )
      )
      io.stdout:flush()
    end)
  end)

  it("defaults to smart preamble mode, dumps full preamble via mylatexformat, and caches across full and edit builds", function()
    assert.eq(vim.fn.executable("pdftex"), 1, "pdftex must be installed")
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be installed")
    assert.eq(vim.fn.executable("biber"), 1, "biber must be installed")
    assert.eq(vim.fn.executable("pdftotext"), 1, "pdftotext must be installed")

    with_clean_preamble_env(function(ctx)
      local tmp_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp_dir)
      local proj_dir = vim.fs.joinpath(tmp_dir, "smart_sample")
      copy_tree(FIXTURE_DIR, proj_dir)
      local main_tex = vim.fs.joinpath(proj_dir, "main.tex")
      local main_lines = read_lines(main_tex)
      local buf_main = load_disk_buf(main_tex)
      table.insert(ctx.bufs, buf_main)

      local cfg = nuxifier.setup({
        shadow = { prefer_shm = true },
        compiler = { max_reruns = 3, bib_tool = "auto", sync_pdf_to_root = false },
      })
      assert.eq(cfg.preamble.mode, "smart", "default preamble.mode should be smart")
      assert.eq(cfg.preamble.optimistic_dump, true, "default preamble.optimistic_dump should be true")

      local project = lua_assert(root.detect(buf_main, cfg))
      local ws = lua_assert(shadow.ensure(project, cfg))
      table.insert(ctx.workspaces, ws)

      local plan = preamble.analyze(project, main_lines, cfg)
      assert.eq(plan.supported, true)
      assert.eq(plan.strategy, "mylatexformat")
      assert.eq(plan.split_line, 18, "smart mode without marker should plan full preamble dump")
      assert.eq(plan.optimistic_split_line, 11, "optimistic fallback should keep tikz and stop before biblatex")
      assert.eq(plan.conservative_split_line, 9, "conservative fallback should stop before tikz")

      -- Explicit % !nuxifier-endofdump marker still forces native prefix-split strategy in smart mode.
      local marked = vim.deepcopy(main_lines)
      table.insert(marked, 11, "% !nuxifier-endofdump")
      local plan_marked = preamble.analyze(project, marked, cfg)
      assert.eq(plan_marked.supported, true)
      assert.eq(plan_marked.strategy, "native")
      assert.eq(plan_marked.split_line, 12)

      -- Full build + biber + cached edit build using smart mode on sample_project.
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
      end, "smart mode initial full build should complete")
      assert.eq(r_full.ok, true)
      assert.eq(r_full.used_fmt, true)

      local txt1 = extract_pdf_text(r_full.live_pdf)
      assert.truthy(txt1:find("Theorem 2.1", 1, true) ~= nil)
      assert.truthy(txt1:find("[Knu84]", 1, true) ~= nil)
      assert.eq(txt1:find("??", 1, true), nil)

      local r_edit = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "edit",
        bufnr = buf_main,
        sync_to_root = false,
      }, function(r)
        r_edit = r
      end)
      wait_until(30000, function()
        return r_edit ~= nil
      end, "smart mode cached edit build should complete")
      assert.eq(r_edit.ok, true)
      assert.eq(r_edit.used_fmt, true)
      assert.eq(compiler.get_state(project.project_hash).preamble_dumps, 1, "smart mode cached edit must not re-dump")
      local txt2 = extract_pdf_text(r_edit.live_pdf)
      assert.truthy(txt2:find("[Knu84]", 1, true) ~= nil)
      assert.eq(txt2:find("??", 1, true), nil)

      io.stdout:write(
        string.format(
          "    [INFO] smart preamble mode: cold_full=%.1f ms, cached_edit=%.1f ms\n",
          r_full.duration_ms,
          r_edit.duration_ms
        )
      )
      io.stdout:flush()
    end)
  end)
end)
