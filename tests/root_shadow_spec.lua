local lua_assert = assert
local t = _G.nuxifier_test
local describe, it, assert = t.describe, t.it, t.assert

local config = require("nuxifier.config")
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

---@param path string
---@return string
local function read_all(path)
  local fd = lua_assert(io.open(path, "rb"))
  local data = fd:read("*a")
  fd:close()
  return data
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

---@param bufs integer[]
local function delete_bufs(bufs)
  for _, b in ipairs(bufs) do
    if vim.api.nvim_buf_is_valid(b) then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
end

---@param fn fun(tmp_dir: string, created_bufs: integer[])
local function with_temp_env(fn)
  local tmp_dir = vim.fn.tempname()
  vim.fn.mkdir(tmp_dir, "p")
  local bufs = {}
  local ok, err = pcall(fn, tmp_dir, bufs)
  delete_bufs(bufs)
  vim.fn.delete(tmp_dir, "rf")
  if not ok then
    error(err, 0)
  end
end

describe("Slice 1: root detection and engine resolution", function()
  it("parses % !TEX root and % !TEX program / TS-program within the first 20 lines", function()
    local mc = root.parse_magic_comments({
      "% !TEX root = ../main.tex",
      "  % !TeX TS-program = LuaLaTeX  ",
      "\\section{Intro}",
    })
    assert.eq(mc.root, "../main.tex")
    assert.eq(mc.program, "lualatex")

    -- Quoted root path and double-percent prefix.
    local mc_quoted = root.parse_magic_comments({
      '%% !tex ROOT = "../my main.tex"',
      "% !tex program = XeLaTeX",
    })
    assert.eq(mc_quoted.root, "../my main.tex")
    assert.eq(mc_quoted.program, "xelatex")

    -- Directives after line 20 must be ignored.
    local lines = {}
    for i = 1, 20 do
      lines[i] = "% comment line " .. i
    end
    lines[21] = "% !TEX root = ../late.tex"
    lines[22] = "% !TEX program = xelatex"
    local mc_late = root.parse_magic_comments(lines)
    assert.eq(mc_late.root, nil)
    assert.eq(mc_late.program, nil)
  end)

  it("resolves main_tex from % !TEX root, \\documentclass, and upward scan with deterministic hash", function()
    with_temp_env(function(tmp_dir, bufs)
      -- Project with nested subfiles and explicit % !TEX root (including chained root).
      local proj = vim.fs.joinpath(tmp_dir, "proj_magic")
      local main_path = vim.fs.joinpath(proj, "main.tex")
      local sec_path = vim.fs.joinpath(proj, "sections", "sec1.tex")
      local sub_path = vim.fs.joinpath(proj, "sections", "nested", "leaf.tex")

      write_lines(main_path, {
        "% !TEX program = pdflatex",
        "\\documentclass{article}",
        "\\begin{document}",
        "\\input{sections/sec1}",
        "\\end{document}",
      })
      write_lines(sec_path, {
        "% !TEX root = ../main.tex",
        "\\section{One}",
        "\\input{sections/nested/leaf}",
      })
      write_lines(sub_path, {
        "% !TEX root = ../sec1.tex",
        "\\subsection{Leaf}",
      })

      local b_main = make_buf(main_path, {
        "% !TEX program = pdflatex",
        "\\documentclass{article}",
        "\\begin{document}",
        "\\end{document}",
      }, false)
      local b_sec = make_buf(sec_path, {
        "% !TEX root = ../main.tex",
        "\\section{One}",
      }, false)
      local b_leaf = make_buf(sub_path, {
        "% !TEX root = ../sec1.tex",
        "\\subsection{Leaf}",
      }, false)
      table.insert(bufs, b_main)
      table.insert(bufs, b_sec)
      table.insert(bufs, b_leaf)

      local p_main, err1 = root.detect(b_main)
      assert.eq(err1, nil)
      assert.truthy(p_main ~= nil)
      assert.eq(p_main.main_tex, vim.fs.normalize(main_path))
      assert.eq(p_main.root_dir, vim.fs.normalize(proj))
      assert.eq(p_main.jobname, "main")
      assert.eq(p_main.engine, "pdflatex")
      assert.match(p_main.project_hash, "^[0-9a-f]+$")
      assert.eq(#p_main.project_hash, 16)

      local p_sec, err2 = root.detect(b_sec)
      assert.eq(err2, nil)
      assert.eq(p_sec.main_tex, p_main.main_tex)
      assert.eq(p_sec.root_dir, p_main.root_dir)
      assert.eq(p_sec.project_hash, p_main.project_hash)

      local p_leaf, err3 = root.detect(b_leaf)
      assert.eq(err3, nil)
      assert.eq(p_leaf.main_tex, p_main.main_tex)
      assert.eq(p_leaf.project_hash, p_main.project_hash)

      -- Cyclic % !TEX root should return a clean error instead of infinite recursion.
      local cyc_a = vim.fs.joinpath(tmp_dir, "cycle", "a.tex")
      local cyc_b = vim.fs.joinpath(tmp_dir, "cycle", "b.tex")
      write_lines(cyc_a, { "% !TEX root = b.tex" })
      write_lines(cyc_b, { "% !TEX root = a.tex" })
      local b_cyc = make_buf(cyc_a, { "% !TEX root = b.tex" }, false)
      table.insert(bufs, b_cyc)
      local p_cyc, cyc_err = root.detect(b_cyc)
      assert.eq(p_cyc, nil)
      assert.match(cyc_err, "cyclic")

      -- Unnamed buffer returns an error cleanly.
      local b_unnamed = vim.api.nvim_create_buf(false, true)
      table.insert(bufs, b_unnamed)
      local p_unnamed, unnamed_err = root.detect(b_unnamed)
      assert.eq(p_unnamed, nil)
      assert.truthy(unnamed_err ~= nil)
    end)

    -- Upward scan on the real sample_project fixture (analysis.tex has no magic root comment).
    local fixture_dir = vim.fs.normalize(vim.fs.joinpath(vim.fn.getcwd(), "tests", "fixtures", "sample_project"))
    local analysis_path = vim.fs.joinpath(fixture_dir, "sections", "analysis.tex")
    local main_path = vim.fs.joinpath(fixture_dir, "main.tex")

    local analysis_lines = vim.split(read_all(analysis_path), "\n", { plain = true })
    local buf = make_buf(analysis_path, analysis_lines, false)
    local ok, err = pcall(function()
      local proj, derr = root.detect(buf)
      assert.eq(derr, nil)
      assert.truthy(proj ~= nil)
      assert.eq(proj.main_tex, main_path)
      assert.eq(proj.root_dir, fixture_dir)
      assert.eq(proj.jobname, "main")
      assert.eq(proj.engine, "pdflatex")
      assert.eq(proj.project_hash, root.hash_project(fixture_dir, main_path))
    end)
    delete_bufs({ buf })
    if not ok then
      error(err, 0)
    end
  end)

  it("detects engine across config override, magic comments, package heuristics, and default fallback", function()
    config.reset()
    local auto_cfg = config.setup({ compiler = { engine = "auto" } })
    local forced_xe_cfg = vim.tbl_deep_extend("force", {}, auto_cfg, { compiler = { engine = "xelatex" } })

    -- 1. Config override beats magic comments and packages.
    assert.eq(
      root.detect_engine("/tmp/doc.tex", {
        "% !TEX program = lualatex",
        "\\documentclass{article}",
        "\\usepackage{luacode}",
      }, forced_xe_cfg),
      "xelatex"
    )

    -- 2. Magic comment beats package heuristic.
    assert.eq(
      root.detect_engine("/tmp/doc.tex", {
        "% !TEX TS-program = xelatex",
        "\\documentclass{article}",
        "\\usepackage{luacode}",
      }, auto_cfg),
      "xelatex"
    )

    -- 3. Lua-specific packages choose lualatex.
    assert.eq(
      root.detect_engine("/tmp/doc.tex", {
        "\\documentclass{article}",
        "\\usepackage{luacode}",
        "\\begin{document}",
      }, auto_cfg),
      "lualatex"
    )

    -- 4. Xe-specific packages choose xelatex.
    assert.eq(
      root.detect_engine("/tmp/doc.tex", {
        "\\documentclass{article}",
        "\\usepackage{fontspec}",
        "\\usepackage{xeCJK}",
        "\\begin{document}",
      }, auto_cfg),
      "xelatex"
    )

    -- 5. fontspec / unicode-math / polyglossia choose lualatex when available, else xelatex.
    local expected_unicode_engine = (vim.fn.executable("lualatex") == 1) and "lualatex" or "xelatex"
    assert.eq(
      root.detect_engine("/tmp/doc.tex", {
        "\\documentclass{article}",
        "\\usepackage[\n  no-math\n]{fontspec, unicode-math}",
        "\\begin{document}",
      }, auto_cfg),
      expected_unicode_engine
    )
    assert.eq(
      root.detect_engine("/tmp/doc.tex", {
        "\\documentclass{article}",
        "\\RequirePackage{polyglossia}",
        "\\begin{document}",
      }, auto_cfg),
      expected_unicode_engine
    )

    -- 6. Commented-out packages and packages after \begin{document} are ignored -> pdflatex default.
    assert.eq(
      root.detect_engine("/tmp/doc.tex", {
        "\\documentclass{article}",
        "% \\usepackage{fontspec}",
        "\\usepackage{amsmath} % \\usepackage{luacode}",
        "\\begin{document}",
        "\\usepackage{luacode}",
        "\\end{document}",
      }, auto_cfg),
      "pdflatex"
    )
  end)
end)

describe("Slice 1: shadow workspace, buffer sync, and kpathsea env", function()
  it("selects /dev/shm when available and falls back cleanly on prefer_shm=false or insufficient free space", function()
    with_temp_env(function(tmp_dir)
      local fallback = vim.fs.joinpath(tmp_dir, "cache_fallback")
      local cfg_shm = config.setup({
        shadow = {
          prefer_shm = true,
          shm_dir = "/dev/shm/nuxifier-nvim",
          fallback_dir = fallback,
          min_shm_free_mb = 256,
        },
      })

      local base_shm, using_shm = shadow.resolve_base_dir(cfg_shm)
      assert.eq(using_shm, true, "/dev/shm should be selected on host with ample free RAM")
      assert.eq(base_shm, "/dev/shm/nuxifier-nvim")

      -- Fallback when prefer_shm = false.
      local cfg_no_shm = vim.tbl_deep_extend("force", {}, cfg_shm, {
        shadow = { prefer_shm = false },
      })
      local base_fb1, using_fb1 = shadow.resolve_base_dir(cfg_no_shm)
      assert.eq(using_fb1, false)
      assert.eq(base_fb1, vim.fs.normalize(fallback))

      -- Fallback when min_shm_free_mb exceeds available space (mocked via fs_statfs).
      local orig_statfs = vim.uv.fs_statfs
      vim.uv.fs_statfs = function()
        return { bavail = 1024, bsize = 4096 } -- 4 MiB free < 256 MiB threshold
      end
      local ok, err = pcall(function()
        local base_fb2, using_fb2 = shadow.resolve_base_dir(cfg_shm)
        assert.eq(using_fb2, false)
        assert.eq(base_fb2, vim.fs.normalize(fallback))
      end)
      vim.uv.fs_statfs = orig_statfs
      if not ok then
        error(err, 0)
      end

      -- Fallback when shm_dir parent does not exist.
      local cfg_missing = vim.tbl_deep_extend("force", {}, cfg_shm, {
        shadow = { shm_dir = vim.fs.joinpath(tmp_dir, "missing_parent", "shm_dir") },
      })
      local base_fb3, using_fb3 = shadow.resolve_base_dir(cfg_missing)
      assert.eq(using_fb3, false)
      assert.eq(base_fb3, vim.fs.normalize(fallback))

      config.setup({})
    end)
  end)

  it("creates workspace layout, syncs modified buffers, removes stale shadows, creates include dirs, and cleans up", function()
    with_temp_env(function(tmp_dir, bufs)
      local proj_root = vim.fs.joinpath(tmp_dir, "my_project")
      local sec_file = vim.fs.joinpath(proj_root, "sections", "analysis.tex")
      local untouched_file = vim.fs.joinpath(proj_root, "refs.bib")
      local external_file = vim.fs.joinpath(tmp_dir, "outside", "other.tex")

      write_lines(sec_file, { "\\section{Original Disk Version}" })
      write_lines(untouched_file, { "@book{a, title={A}}" })
      write_lines(external_file, { "\\section{Outside}" })

      local fallback = vim.fs.joinpath(tmp_dir, "shadow_root")
      local cfg = config.setup({
        shadow = {
          prefer_shm = false,
          fallback_dir = fallback,
        },
      })

      local project = {
        root_dir = proj_root,
        main_tex = vim.fs.joinpath(proj_root, "main.tex"),
        jobname = "main",
        engine = "pdflatex",
        project_hash = root.hash_project(proj_root, vim.fs.joinpath(proj_root, "main.tex")),
      }

      local ws, err = shadow.ensure(project, cfg)
      assert.eq(err, nil)
      assert.truthy(ws ~= nil)
      assert.eq(ws.using_shm, false)
      assert.eq(vim.uv.fs_stat(ws.src_dir).type, "directory")
      assert.eq(vim.uv.fs_stat(ws.build_dir).type, "directory")
      assert.eq(vim.uv.fs_stat(ws.fmt_dir).type, "directory")
      assert.eq(vim.uv.fs_stat(ws.live_dir).type, "directory")

      -- Verify TEXINPUTS / BIBINPUTS / BSTINPUTS ordering.
      local orig_texinputs = vim.env.TEXINPUTS
      local orig_bibinputs = vim.env.BIBINPUTS
      local orig_bstinputs = vim.env.BSTINPUTS
      vim.env.TEXINPUTS = nil
      vim.env.BIBINPUTS = nil
      vim.env.BSTINPUTS = nil
      local env = shadow.build_env(ws)
      vim.env.TEXINPUTS = orig_texinputs
      vim.env.BIBINPUTS = orig_bibinputs
      vim.env.BSTINPUTS = orig_bstinputs

      local expected_path = ws.src_dir .. "//:" .. ws.root_dir .. "//:"
      assert.eq(env.TEXINPUTS, expected_path)
      assert.eq(env.BIBINPUTS, expected_path)
      assert.eq(env.BSTINPUTS, expected_path)

      -- Modified project buffer gets shadowed; external modified buffer is ignored; untouched assets stay only on disk.
      local b_sec = make_buf(sec_file, { "\\section{Unsaved Buffer Edit}" }, true)
      local b_ext = make_buf(external_file, { "\\section{Modified External}" }, true)
      table.insert(bufs, b_sec)
      table.insert(bufs, b_ext)

      local shadowed, sync_err = shadow.sync_buffers(ws)
      assert.eq(sync_err, nil)
      local norm_sec = vim.fs.normalize(sec_file)
      local expected_shadow_sec = vim.fs.joinpath(ws.src_dir, "sections", "analysis.tex")
      assert.eq(shadowed[norm_sec], expected_shadow_sec)
      assert.eq(shadowed[vim.fs.normalize(external_file)], nil)
      assert.eq(read_all(expected_shadow_sec), "\\section{Unsaved Buffer Edit}\n")
      assert.eq(vim.uv.fs_stat(vim.fs.joinpath(ws.src_dir, "refs.bib")), nil)

      -- Once buffer is no longer modified (e.g. saved or reset), stale shadow copy must be removed.
      vim.bo[b_sec].modified = false
      local shadowed_after, sync_err2 = shadow.sync_buffers(ws, { b_sec })
      assert.eq(sync_err2, nil)
      assert.eq(shadowed_after[norm_sec], nil)
      assert.eq(vim.uv.fs_stat(expected_shadow_sec), nil, "stale shadow file should be removed")

      -- Re-modify, sync, then delete the buffer and confirm sync_buffers cleans up the orphaned shadow file.
      vim.bo[b_sec].modified = true
      local shadowed_re, sync_err3 = shadow.sync_buffers(ws)
      assert.eq(sync_err3, nil)
      assert.eq(shadowed_re[norm_sec], expected_shadow_sec)
      vim.api.nvim_buf_delete(b_sec, { force = true })
      local shadowed_del, sync_err4 = shadow.sync_buffers(ws)
      assert.eq(sync_err4, nil)
      assert.eq(shadowed_del[norm_sec], nil)
      assert.eq(vim.uv.fs_stat(expected_shadow_sec), nil, "deleted buffer shadow file should be removed")

      -- write_entrypoint writes synthetic file and rejects path traversal.
      local ep_path, ep_err = shadow.write_entrypoint(ws, "partial_main.tex", { "\\documentclass{article}", "\\end{document}" })
      assert.eq(ep_err, nil)
      assert.eq(ep_path, vim.fs.joinpath(ws.src_dir, "partial_main.tex"))
      assert.match(read_all(ep_path), "\\documentclass{article}")

      local bad_ep, bad_ep_err = shadow.write_entrypoint(ws, "../escape.tex", { "bad" })
      assert.eq(bad_ep, nil)
      assert.truthy(bad_ep_err ~= nil)

      -- ensure_include_dirs creates matching empty subdirectories under build_dir.
      local inc_ok, inc_err = shadow.ensure_include_dirs(ws, {
        "chapters/part1/intro",
        "sections/analysis.tex",
        "appendix/",
        "top_level.tex",
      })
      assert.eq(inc_ok, true)
      assert.eq(inc_err, nil)
      assert.eq(vim.uv.fs_stat(vim.fs.joinpath(ws.build_dir, "chapters", "part1")).type, "directory")
      assert.eq(vim.uv.fs_stat(vim.fs.joinpath(ws.build_dir, "sections")).type, "directory")
      assert.eq(vim.uv.fs_stat(vim.fs.joinpath(ws.build_dir, "appendix")).type, "directory")

      local bad_inc, bad_inc_err = shadow.ensure_include_dirs(ws, { "../../etc/passwd" })
      assert.eq(bad_inc, false)
      assert.truthy(bad_inc_err ~= nil)

      -- cleanup(ws, false) keeps fmt_dir, cleanup(ws, true) removes everything.
      write_lines(vim.fs.joinpath(ws.fmt_dir, "dummy.fmt"), { "fmt" })
      local cl_ok1, cl_err1 = shadow.cleanup(ws, false)
      assert.eq(cl_ok1, true)
      assert.eq(cl_err1, nil)
      assert.eq(vim.uv.fs_stat(ws.src_dir), nil)
      assert.eq(vim.uv.fs_stat(ws.build_dir), nil)
      assert.eq(vim.uv.fs_stat(ws.live_dir), nil)
      assert.truthy(vim.uv.fs_stat(vim.fs.joinpath(ws.fmt_dir, "dummy.fmt")) ~= nil)

      local cl_ok2, cl_err2 = shadow.cleanup(ws, true)
      assert.eq(cl_ok2, true)
      assert.eq(cl_err2, nil)
      assert.eq(vim.uv.fs_stat(ws.base_dir), nil)

      config.setup({})
    end)
  end)

  it("compiles sample_project with real pdflatex and biber using shadowed analysis.tex and root refs.bib", function()
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be installed")
    assert.eq(vim.fn.executable("biber"), 1, "biber must be installed")

    local fixture_dir = vim.fs.normalize(vim.fs.joinpath(vim.fn.getcwd(), "tests", "fixtures", "sample_project"))
    local analysis_path = vim.fs.joinpath(fixture_dir, "sections", "analysis.tex")
    local orig_analysis_disk = read_all(analysis_path)

    -- Create an unsaved modified buffer shadowing sections/analysis.tex without touching disk.
    local shadow_lines = {
      "\\section{Shadowed Convergence Override}",
      "\\label{sec:analysis}",
      "",
      "Shadow marker token: NUXIFIER\\_SHADOW\\_VERIFIED.",
      "\\begin{theorem}[Shadow Bound]",
      "\\label{thm:contraction}",
      "\\begin{equation}",
      "  \\norm{x_k - x^\\star} \\le \\rho^k.",
      "  \\label{eq:fixed-point-rate}",
      "\\end{equation}",
      "\\end{theorem}",
      "Citation check: \\cite{knuth1984texbook,shannon1948mathematical}.",
    }

    local buf = make_buf(analysis_path, shadow_lines, true)
    local ws = nil

    local ok, err = pcall(function()
      local cfg = config.setup({
        shadow = {
          prefer_shm = true,
          shm_dir = "/dev/shm/nuxifier-nvim",
        },
      })

      local project, derr = root.detect(buf, cfg)
      assert.eq(derr, nil)
      assert.truthy(project ~= nil)
      assert.eq(project.root_dir, fixture_dir)
      assert.eq(project.main_tex, vim.fs.joinpath(fixture_dir, "main.tex"))

      local serr
      ws, serr = shadow.ensure(project, cfg)
      assert.eq(serr, nil)
      assert.truthy(ws ~= nil)
      assert.eq(ws.using_shm, true)

      local shadowed, sync_err = shadow.sync_buffers(ws, { buf })
      assert.eq(sync_err, nil)
      local shadow_analysis = vim.fs.joinpath(ws.src_dir, "sections", "analysis.tex")
      assert.eq(shadowed[analysis_path], shadow_analysis)
      assert.truthy(vim.uv.fs_stat(shadow_analysis) ~= nil)
      assert.eq(vim.uv.fs_stat(vim.fs.joinpath(ws.src_dir, "refs.bib")), nil, "refs.bib should stay zero-copy in root_dir")

      local env = shadow.build_env(ws)

      -- Pass 1: pdflatex using shadow.build_env(ws).
      local t0 = vim.uv.hrtime()
      local p1 = vim
        .system({
          "pdflatex",
          "-synctex=1",
          "-interaction=nonstopmode",
          "-file-line-error",
          "-halt-on-error",
          "-output-directory=" .. ws.build_dir,
          project.main_tex,
        }, {
          cwd = ws.build_dir,
          env = env,
          text = true,
        })
        :wait(30000)
      local p1_ms = (vim.uv.hrtime() - t0) / 1e6
      assert.eq(p1.code, 0, "pdflatex failed:\n" .. (p1.stdout or "") .. (p1.stderr or ""))

      local log_text = read_all(vim.fs.joinpath(ws.build_dir, "main.log"))
      assert.truthy(
        log_text:find(shadow_analysis, 1, true) ~= nil,
        "pdflatex log must confirm shadowed sections/analysis.tex was loaded from ws.src_dir"
      )
      assert.eq(
        log_text:find(analysis_path, 1, true),
        nil,
        "pdflatex must not have loaded the unshadowed on-disk sections/analysis.tex"
      )

      -- Biber pass: resolves refs.bib from root_dir via BIBINPUTS while reading main.bcf from build_dir.
      local t_bib = vim.uv.hrtime()
      local bib = vim
        .system({
          "biber",
          "--output-directory",
          ws.build_dir,
          project.jobname,
        }, {
          cwd = ws.build_dir,
          env = env,
          text = true,
        })
        :wait(30000)
      local bib_ms = (vim.uv.hrtime() - t_bib) / 1e6
      assert.eq(bib.code, 0, "biber failed:\n" .. (bib.stdout or "") .. (bib.stderr or ""))
      assert.truthy(
        (bib.stdout or ""):find(vim.fs.joinpath(fixture_dir, "refs.bib"), 1, true) ~= nil,
        "biber should resolve refs.bib directly from fixture root_dir via BIBINPUTS"
      )
      assert.truthy(vim.uv.fs_stat(vim.fs.joinpath(ws.build_dir, "main.bbl")) ~= nil, "main.bbl must be generated")

      -- Pass 2: pdflatex with generated .bbl so citations resolve and PDF is valid.
      local t2 = vim.uv.hrtime()
      local p2 = vim
        .system({
          "pdflatex",
          "-synctex=1",
          "-interaction=nonstopmode",
          "-file-line-error",
          "-halt-on-error",
          "-output-directory=" .. ws.build_dir,
          project.main_tex,
        }, {
          cwd = ws.build_dir,
          env = env,
          text = true,
        })
        :wait(30000)
      local p2_ms = (vim.uv.hrtime() - t2) / 1e6
      assert.eq(p2.code, 0, "second pdflatex pass failed:\n" .. (p2.stdout or "") .. (p2.stderr or ""))

      local pdf_path = vim.fs.joinpath(ws.build_dir, "main.pdf")
      local pdf_data = read_all(pdf_path)
      assert.match(pdf_data:sub(1, 5), "^%%PDF%-")
      assert.match(pdf_data:sub(-64), "%%%%EOF")

      -- Confirm fixture directory on disk was untouched and stayed clean.
      assert.eq(read_all(analysis_path), orig_analysis_disk, "on-disk analysis.tex must remain untouched")
      assert.eq(vim.uv.fs_stat(vim.fs.joinpath(fixture_dir, "main.pdf")), nil, "no main.pdf leaked into root_dir")
      assert.eq(vim.uv.fs_stat(vim.fs.joinpath(fixture_dir, "main.aux")), nil, "no main.aux leaked into root_dir")

      io.stdout:write(
        string.format(
          "    [INFO] shadow /dev/shm smoke compile: pass1=%.1f ms, biber=%.1f ms, pass2=%.1f ms (%d bytes)\n",
          p1_ms,
          bib_ms,
          p2_ms,
          #pdf_data
        )
      )
      io.stdout:flush()
    end)

    delete_bufs({ buf })
    if ws then
      shadow.cleanup(ws, true)
    end
    config.setup({})

    if not ok then
      error(err, 0)
    end
  end)
end)
