local lua_assert = assert
local t = _G.nuxifier_test
local describe, it, assert = t.describe, t.it, t.assert

local nuxifier = require("nuxifier")
local compiler = require("nuxifier.compiler")
local config = require("nuxifier.config")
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

---@param pdf_path string
---@return string
local function extract_pdf_text(pdf_path)
  local res = vim.system({ "pdftotext", pdf_path, "-" }, { text = true }):wait(10000)
  assert.eq(res.code, 0, "pdftotext failed: " .. tostring(res.stderr))
  return res.stdout or ""
end

---@param dir string
---@return string[]
local function find_temp_files(dir)
  local found = {}
  local handle = vim.uv.fs_scandir(dir)
  if not handle then
    return found
  end
  while true do
    local name = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if name:find(".nuxifier.tmp.", 1, true) then
      table.insert(found, name)
    end
  end
  return found
end

---@param pid integer
---@return boolean
local function is_pid_alive(pid)
  if type(pid) ~= "number" or pid <= 1 then
    return false
  end
  local res = vim.uv.kill(pid, 0)
  return res == 0
end

---@param fn fun(ctx: { bufs: integer[], workspaces: NuxifierWorkspace[], tmp_dirs: string[] })
local function with_clean_compiler_env(fn)
  compiler.reset()
  config.reset()
  nuxifier.setup({})

  local ctx = {
    bufs = {},
    workspaces = {},
    tmp_dirs = {},
  }

  local ok, err = pcall(fn, ctx)

  compiler.reset()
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

describe("Slice 2: compiler queue, bibliography pipeline, cancellation, and atomic PDF swap", function()
  it("runs full pdflatex + biber + rerun pipeline on sample_project and caches bibliography state", function()
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be installed")
    assert.eq(vim.fn.executable("biber"), 1, "biber must be installed")
    assert.eq(vim.fn.executable("pdftotext"), 1, "pdftotext must be installed")

    with_clean_compiler_env(function(ctx)
      local main_tex = vim.fs.joinpath(FIXTURE_DIR, "main.tex")
      local refs_bib = vim.fs.joinpath(FIXTURE_DIR, "refs.bib")
      local buf_main = load_disk_buf(main_tex)
      table.insert(ctx.bufs, buf_main)

      local cfg = nuxifier.setup({
        debounce_ms = 50,
        shadow = { prefer_shm = true },
        compiler = { max_reruns = 3, bib_tool = "auto" },
      })

      local project, derr = root.detect(buf_main, cfg)
      assert.eq(derr, nil)
      assert.truthy(project ~= nil)

      local ws = lua_assert(shadow.ensure(project, cfg))
      table.insert(ctx.workspaces, ws)

      -- Initial status before any build is idle.
      assert.eq(nuxifier.status(buf_main).state, "idle")

      -- 1. First full build: should execute pdflatex -> biber -> pdflatex -> pdflatex.
      local res1 = nil
      local saw_compiling = false
      compiler.run_now(project, {
        mode = "full",
        trigger = "manual",
        bufnr = buf_main,
        sync_to_root = false,
      }, function(r)
        res1 = r
      end)

      if nuxifier.status(buf_main).state == "compiling" then
        saw_compiling = true
      end

      wait_until(30000, function()
        if nuxifier.status(buf_main).state == "compiling" then
          saw_compiling = true
        end
        return res1 ~= nil
      end, "first full build should complete")

      assert.truthy(saw_compiling, "status() should transition through 'compiling'")
      assert.eq(res1.ok, true, "first full build must succeed")
      assert.eq(res1.cancelled, false)
      assert.eq(res1.pdf_updated, true)
      assert.eq(res1.exit_code, 0)
      assert.eq(res1.mode, "full")
      assert.eq(res1.engine, "pdflatex")
      assert.truthy(res1.duration_ms > 0, "duration_ms must be positive")
      assert.eq(res1.live_pdf, vim.fs.joinpath(ws.live_dir, "main.pdf"))
      assert.eq(res1.live_synctex, vim.fs.joinpath(ws.live_dir, "main.synctex.gz"))

      -- Verify live PDF header/trailer and paired synctex.gz.
      local pdf_bytes = read_all(res1.live_pdf)
      assert.match(pdf_bytes:sub(1, 5), "^%%PDF%-")
      assert.match(pdf_bytes:sub(-64), "%%%%EOF")
      local sync_stat = vim.uv.fs_stat(res1.live_synctex)
      assert.truthy(sync_stat ~= nil and sync_stat.size > 0, "live/main.synctex.gz must exist")
      assert.eq(#find_temp_files(ws.live_dir), 0, "no leftover staging files in live_dir")

      -- Verify biber ran and resolved all citations and cross-references.
      local qstate1 = compiler.get_state(project.project_hash)
      assert.eq(qstate1.bib_tool, "biber")
      assert.eq(qstate1.bib_invocations, 1)
      assert.truthy(vim.uv.fs_stat(vim.fs.joinpath(ws.build_dir, "main.bbl")) ~= nil, "main.bbl must exist")

      local log_text = read_all(res1.log_path)
      assert.eq(log_text:find("LaTeX Warning: Citation", 1, true), nil, "citations must be resolved")
      assert.eq(log_text:find("LaTeX Warning: Reference", 1, true), nil, "references must be resolved")
      assert.eq(log_text:find("Empty bibliography", 1, true), nil, "bibliography must not be empty")
      assert.eq(log_text:find("Please rerun LaTeX", 1, true), nil, "no pending biblatex reruns")
      assert.eq(log_text:find("Rerun to get cross-references right", 1, true), nil, "no pending cross-ref reruns")

      local pdf_text = extract_pdf_text(res1.live_pdf)
      assert.truthy(pdf_text:find("Theorem 2.1", 1, true) ~= nil, "PDF must contain resolved Theorem 2.1")
      assert.truthy(pdf_text:find("Equation (1)", 1, true) ~= nil, "PDF must contain resolved Equation (1)")
      assert.truthy(pdf_text:find("Figure 1", 1, true) ~= nil, "PDF must contain resolved Figure 1")
      assert.truthy(pdf_text:find("[Knu84]", 1, true) ~= nil, "PDF must contain resolved [Knu84] citation")
      assert.truthy(pdf_text:find("[Sha48]", 1, true) ~= nil, "PDF must contain resolved [Sha48] citation")
      assert.truthy(pdf_text:find("Donald E. Knuth", 1, true) ~= nil, "PDF must contain Knuth bibliography entry")
      assert.truthy(pdf_text:find("Claude E. Shannon", 1, true) ~= nil, "PDF must contain Shannon bibliography entry")
      assert.eq(pdf_text:find("??", 1, true), nil, "PDF must not contain unresolved ?? references")

      -- Status API reflects completed idle build with timing metadata.
      local st1 = nuxifier.status(buf_main)
      assert.eq(st1.state, "idle")
      assert.eq(st1.engine, "pdflatex")
      assert.eq(st1.root, project.root_dir)
      assert.eq(st1.mode, "full")
      assert.truthy(type(st1.last_duration_ms) == "number" and st1.last_duration_ms > 0)

      -- Fixture root directory stays clean when sync_to_root = false.
      assert.eq(vim.uv.fs_stat(vim.fs.joinpath(FIXTURE_DIR, "main.pdf")), nil, "fixture root must stay clean")

      -- 2. Second full build without changes skips redundant biber execution.
      local res2 = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "manual",
        bufnr = buf_main,
        sync_to_root = false,
      }, function(r)
        res2 = r
      end)
      wait_until(30000, function()
        return res2 ~= nil
      end, "second full build should complete")

      assert.eq(res2.ok, true)
      local qstate2 = compiler.get_state(project.project_hash)
      assert.eq(qstate2.bib_invocations, 1, "unchanged bibliography should not re-run biber")

      -- 3. Modifying refs.bib in an unsaved shadowed buffer invalidates bib signature and re-runs biber.
      local orig_bib_text = read_all(refs_bib)
      local edited_bib_text = orig_bib_text:gsub("The {\\TeX}book", "The {\\TeX}book Shadow Edition", 1)
      local buf_bib = make_buf(refs_bib, vim.split(edited_bib_text:gsub("\n$", ""), "\n", { plain = true }), true)
      table.insert(ctx.bufs, buf_bib)

      local res3 = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "manual",
        bufnr = buf_main,
        sync_to_root = false,
      }, function(r)
        res3 = r
      end)
      wait_until(30000, function()
        return res3 ~= nil
      end, "third full build after refs.bib edit should complete")

      assert.eq(res3.ok, true)
      local qstate3 = compiler.get_state(project.project_hash)
      assert.eq(qstate3.bib_invocations, 2, "shadowed refs.bib edit should trigger biber rerun")
      local pdf_text3 = extract_pdf_text(res3.live_pdf)
      assert.truthy(pdf_text3:find("Shadow Edition", 1, true) ~= nil, "PDF should reflect shadowed refs.bib edit")

      io.stdout:write(
        string.format(
          "    [INFO] full pipeline build: cold=%.1f ms (%d bytes, %d engine passes), cached-bib=%.1f ms, bib-edit=%.1f ms\n",
          res1.duration_ms,
          #pdf_bytes,
          qstate1.engine_invocations,
          res2.duration_ms,
          res3.duration_ms
        )
      )
      io.stdout:flush()
    end)
  end)

  it("supports bibtex auto-detection, optional sync_to_root, and nuxifier.full_build()", function()
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be installed")
    assert.eq(vim.fn.executable("bibtex"), 1, "bibtex must be installed")

    with_clean_compiler_env(function(ctx)
      local tmp_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp_dir)

      -- Part A: Classic BibTeX project with nuxifier.full_build() and sync_pdf_to_root = true.
      local bibtex_proj_dir = vim.fs.joinpath(tmp_dir, "bibtex_proj")
      local doc_tex = vim.fs.joinpath(bibtex_proj_dir, "doc.tex")
      local bib_file = vim.fs.joinpath(bibtex_proj_dir, "refs.bib")

      write_lines(bib_file, {
        "@book{knuth1984,",
        "  author = {Donald E. Knuth},",
        "  title = {The TeXbook},",
        "  year = {1984},",
        "  publisher = {Addison-Wesley},",
        "}",
      })
      write_lines(doc_tex, {
        "\\documentclass{article}",
        "\\begin{document}",
        "See \\cite{knuth1984} and Section~\\ref{sec:two}.",
        "\\section{One}",
        "\\section{Two}\\label{sec:two}",
        "\\bibliographystyle{plain}",
        "\\bibliography{refs}",
        "\\end{document}",
      })

      local cfg = nuxifier.setup({
        compiler = {
          bib_tool = "auto",
          sync_pdf_to_root = true,
          max_reruns = 3,
        },
      })

      local buf_doc = load_disk_buf(doc_tex)
      table.insert(ctx.bufs, buf_doc)

      local proj_bib = lua_assert(root.detect(buf_doc, cfg))
      local ws_bib = lua_assert(shadow.ensure(proj_bib, cfg))
      table.insert(ctx.workspaces, ws_bib)

      local res_bib = nil
      local started, start_err = nuxifier.full_build(buf_doc, function(r)
        res_bib = r
      end)
      assert.eq(started, true, "full_build should start: " .. tostring(start_err))
      assert.eq(start_err, nil)

      wait_until(30000, function()
        return res_bib ~= nil
      end, "bibtex full_build should complete")

      assert.eq(res_bib.ok, true)
      assert.eq(res_bib.pdf_updated, true)
      local st_bib = compiler.get_state(proj_bib.project_hash)
      assert.eq(st_bib.bib_tool, "bibtex")
      assert.eq(st_bib.bib_invocations, 1)

      local bib_log = read_all(res_bib.log_path)
      assert.eq(bib_log:find("LaTeX Warning: Citation", 1, true), nil)
      assert.eq(bib_log:find("LaTeX Warning: Reference", 1, true), nil)

      local root_pdf = vim.fs.joinpath(bibtex_proj_dir, "doc.pdf")
      assert.truthy(vim.uv.fs_stat(root_pdf) ~= nil, "sync_to_root must write <root_dir>/doc.pdf")
      assert.eq(read_all(root_pdf), read_all(res_bib.live_pdf), "root PDF must match live PDF byte-for-byte")
      assert.eq(#find_temp_files(bibtex_proj_dir), 0, "no stray temp files left in root_dir")

      local bib_pdf_text = extract_pdf_text(root_pdf)
      assert.truthy(bib_pdf_text:find("Donald E. Knuth", 1, true) ~= nil, "BibTeX citation must appear in PDF")
      assert.truthy(bib_pdf_text:find("[1]", 1, true) ~= nil, "BibTeX numeric cite label must resolve")

      -- Part B: Copy of sample_project verifying sync_pdf_to_root = false leaves root clean.
      local sample_copy = vim.fs.joinpath(tmp_dir, "sample_copy")
      copy_tree(FIXTURE_DIR, sample_copy)
      nuxifier.setup({
        compiler = { sync_pdf_to_root = false },
      })
      local copy_main = vim.fs.joinpath(sample_copy, "main.tex")
      local buf_copy = load_disk_buf(copy_main)
      table.insert(ctx.bufs, buf_copy)
      local proj_copy = lua_assert(root.detect(buf_copy))
      local ws_copy = lua_assert(shadow.ensure(proj_copy))
      table.insert(ctx.workspaces, ws_copy)

      local res_copy = nil
      local started2 = nuxifier.full_build(buf_copy, function(r)
        res_copy = r
      end)
      assert.eq(started2, true)
      wait_until(30000, function()
        return res_copy ~= nil
      end, "sample_copy full_build should complete")

      assert.eq(res_copy.ok, true)
      assert.eq(vim.uv.fs_stat(vim.fs.joinpath(sample_copy, "main.pdf")), nil, "root PDF must not be written when disabled")

      io.stdout:write(
        string.format(
          "    [INFO] bibtex + sync_to_root build: %.1f ms; sample_copy full_build: %.1f ms\n",
          res_bib.duration_ms,
          res_copy.duration_ms
        )
      )
      io.stdout:flush()
    end)
  end)

  it("preserves prior live/main.pdf byte-for-byte on syntax errors and rejects invalid PDFs in stage_and_swap_pdf", function()
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be installed")

    with_clean_compiler_env(function(ctx)
      local analysis_path = vim.fs.joinpath(FIXTURE_DIR, "sections", "analysis.tex")
      local buf_analysis = load_disk_buf(analysis_path)
      table.insert(ctx.bufs, buf_analysis)

      local cfg = nuxifier.setup({
        shadow = { prefer_shm = true },
        compiler = { max_reruns = 3 },
      })
      local project = lua_assert(root.detect(buf_analysis, cfg))
      local ws = lua_assert(shadow.ensure(project, cfg))
      table.insert(ctx.workspaces, ws)

      -- Step 1: Produce a known-good live/main.pdf and live/main.synctex.gz.
      local res_ok = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "manual",
        bufnr = buf_analysis,
        sync_to_root = false,
      }, function(r)
        res_ok = r
      end)
      wait_until(30000, function()
        return res_ok ~= nil
      end, "baseline valid build should finish")

      assert.eq(res_ok.ok, true)
      assert.eq(res_ok.pdf_updated, true)
      local valid_pdf_bytes = read_all(res_ok.live_pdf)
      local valid_synctex_bytes = read_all(res_ok.live_synctex)
      assert.truthy(#valid_pdf_bytes > 10000)

      -- Step 2: Inject a LaTeX syntax error into the shadowed buffer (disk remains untouched).
      vim.api.nvim_buf_set_lines(buf_analysis, 0, -1, false, {
        "\\section{Broken Syntax}",
        "\\undefinednuxifiermacro{unclosed",
        "\\end{nonexistentenv}",
      })
      vim.bo[buf_analysis].modified = true

      local res_fail = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "manual",
        bufnr = buf_analysis,
        sync_to_root = false,
      }, function(r)
        res_fail = r
      end)
      wait_until(30000, function()
        return res_fail ~= nil
      end, "failing build should finish")

      assert.eq(res_fail.ok, false, "syntax error build must report ok = false")
      assert.eq(res_fail.cancelled, false)
      assert.eq(res_fail.pdf_updated, false, "failed build must not mark pdf_updated")
      assert.truthy(res_fail.exit_code ~= 0, "failed build must report non-zero exit_code")

      -- Live PDF and SyncTeX must remain byte-for-byte identical to the previous valid build.
      assert.eq(read_all(res_ok.live_pdf), valid_pdf_bytes, "live/main.pdf bytes must be preserved on syntax error")
      assert.eq(
        read_all(res_ok.live_synctex),
        valid_synctex_bytes,
        "live/main.synctex.gz bytes must be preserved on syntax error"
      )

      -- Status API must report error state and record last_duration_ms.
      local st_err = nuxifier.status(buf_analysis)
      assert.eq(st_err.state, "error")
      assert.truthy(type(st_err.last_duration_ms) == "number" and st_err.last_duration_ms > 0)

      -- Step 3: Direct unit tests for compiler.stage_and_swap_pdf validation gate.
      local tmp_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp_dir)
      local live_target = vim.fs.joinpath(tmp_dir, "live", "doc.pdf")
      local root_target = vim.fs.joinpath(tmp_dir, "root", "doc.pdf")
      local sentinel = "%PDF-1.4\n%sentinel valid content\n%%EOF\n"
      write_bytes(live_target, sentinel)

      -- Missing source PDF fails and preserves live_target.
      local ok_missing, err_missing = compiler.stage_and_swap_pdf(vim.fs.joinpath(tmp_dir, "nope.pdf"), live_target, nil)
      assert.eq(ok_missing, false)
      assert.truthy(err_missing ~= nil)
      assert.eq(read_all(live_target), sentinel)

      -- Missing %%EOF fails and preserves live_target.
      local bad_eof = vim.fs.joinpath(tmp_dir, "build", "bad_eof.pdf")
      write_bytes(bad_eof, "%PDF-1.5\ntruncated stream without trailer")
      local ok_eof, err_eof = compiler.stage_and_swap_pdf(bad_eof, live_target, root_target)
      assert.eq(ok_eof, false)
      assert.match(err_eof, "%%EOF")
      assert.eq(read_all(live_target), sentinel)
      assert.eq(vim.uv.fs_stat(root_target), nil)

      -- Missing %PDF- header fails and preserves live_target.
      local bad_hdr = vim.fs.joinpath(tmp_dir, "build", "bad_hdr.pdf")
      write_bytes(bad_hdr, "NOTPDF-1.5\nbody\n%%EOF\n")
      local ok_hdr, err_hdr = compiler.stage_and_swap_pdf(bad_hdr, live_target, nil)
      assert.eq(ok_hdr, false)
      assert.match(err_hdr, "%%PDF%-")
      assert.eq(read_all(live_target), sentinel)

      -- Valid PDF + synctex + root sync swaps atomically and leaves no temp files.
      local good_src = vim.fs.joinpath(tmp_dir, "build", "good.pdf")
      local good_sync = vim.fs.joinpath(tmp_dir, "build", "good.synctex.gz")
      local good_bytes = "%PDF-1.7\n%updated body\n%%EOF\n"
      write_bytes(good_src, good_bytes)
      write_bytes(good_sync, "SYNCTEX_PAYLOAD")

      local ok_good, err_good = compiler.stage_and_swap_pdf(good_src, live_target, root_target)
      assert.eq(ok_good, true, tostring(err_good))
      assert.eq(err_good, nil)
      assert.eq(read_all(live_target), good_bytes)
      assert.eq(read_all(vim.fs.joinpath(tmp_dir, "live", "doc.synctex.gz")), "SYNCTEX_PAYLOAD")
      assert.eq(read_all(root_target), good_bytes)
      assert.eq(#find_temp_files(vim.fs.joinpath(tmp_dir, "live")), 0)
      assert.eq(#find_temp_files(vim.fs.joinpath(tmp_dir, "root")), 0)

      io.stdout:write(
        string.format(
          "    [INFO] non-destructive failure test: valid=%.1f ms, syntax-error=%.1f ms (preserved %d bytes)\n",
          res_ok.duration_ms,
          res_fail.duration_ms,
          #valid_pdf_bytes
        )
      )
      io.stdout:flush()
    end)
  end)

  it("coalesces 5 rapid schedule() calls within 50 ms into <= 2 runs reflecting the latest edit", function()
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be installed")
    assert.eq(vim.fn.executable("pdftotext"), 1, "pdftotext must be installed")

    with_clean_compiler_env(function(ctx)
      local analysis_path = vim.fs.joinpath(FIXTURE_DIR, "sections", "analysis.tex")
      local orig_lines = vim.split(read_all(analysis_path):gsub("\n$", ""), "\n", { plain = true })
      local buf_analysis = make_buf(analysis_path, orig_lines, true)
      table.insert(ctx.bufs, buf_analysis)

      local cfg = nuxifier.setup({
        debounce_ms = 80,
        shadow = { prefer_shm = true },
        compiler = { max_reruns = 3 },
      })
      local project = lua_assert(root.detect(buf_analysis, cfg))
      local ws = lua_assert(shadow.ensure(project, cfg))
      table.insert(ctx.workspaces, ws)

      -- Verify request coalescing semantics (full > partial, sticky rebuild_preamble and sync_to_root, manual > save > edit).
      compiler.schedule(project, {
        mode = "partial",
        trigger = "edit",
        rebuild_preamble = false,
        sync_to_root = false,
      })
      compiler.schedule(project, {
        mode = "full",
        trigger = "save",
        rebuild_preamble = true,
        sync_to_root = false,
      })
      compiler.schedule(project, {
        mode = "partial",
        trigger = "edit",
        rebuild_preamble = false,
        sync_to_root = true,
      })
      local st_coalesce = compiler.get_state(project.project_hash)
      assert.eq(st_coalesce.state, "debouncing")
      assert.eq(nuxifier.status(buf_analysis).state, "debouncing")
      assert.eq(st_coalesce.pending_req.mode, "full", "full must beat partial")
      assert.eq(st_coalesce.pending_req.rebuild_preamble, true, "rebuild_preamble must remain sticky")
      assert.eq(st_coalesce.pending_req.sync_to_root, true, "sync_to_root must remain sticky")
      assert.eq(st_coalesce.pending_req.trigger, "save", "save must beat edit")
      assert.eq(compiler.cancel(project.project_hash), true)
      assert.eq(nuxifier.status(buf_analysis).state, "idle")

      -- Fire 5 rapid compiler.schedule calls spaced 8 ms apart (total ~32 ms < 50 ms).
      local results = {}
      local scheduled_count = 0
      local burst_t0 = vim.uv.hrtime()

      local function edit_with_token(step)
        local lines = vim.deepcopy(orig_lines)
        table.insert(lines, "")
        table.insert(lines, string.format("Coalesce marker token: NUXIFIER\\_COALESCE\\_STEP\\_%d.", step))
        vim.api.nvim_buf_set_lines(buf_analysis, 0, -1, false, lines)
        vim.bo[buf_analysis].modified = true
      end

      local burst_timer = vim.uv.new_timer()
      local function emit_step()
        scheduled_count = scheduled_count + 1
        local step = scheduled_count
        edit_with_token(step)
        compiler.schedule(project, {
          mode = (step == 2) and "full" or "partial",
          trigger = "edit",
          rebuild_preamble = (step == 3),
          sync_to_root = false,
          bufnr = buf_analysis,
        }, function(r)
          table.insert(results, r)
        end)
        if scheduled_count < 5 then
          burst_timer:start(8, 0, function()
            vim.schedule(emit_step)
          end)
        else
          burst_timer:stop()
          burst_timer:close()
        end
      end

      emit_step()

      wait_until(5000, function()
        return scheduled_count == 5
      end, "all 5 rapid schedule calls should be emitted")

      local burst_ms = (vim.uv.hrtime() - burst_t0) / 1e6
      assert.truthy(burst_ms <= 200, "5 rapid schedule calls should complete quickly")

      wait_until(30000, function()
        return #results == 5
      end, "coalesced build should notify all 5 callbacks")

      local qstate = compiler.get_state(project.project_hash)
      assert.truthy(
        qstate.run_count >= 1 and qstate.run_count <= 2,
        "expected at most 1-2 compiler runs for 5 rapid calls, got " .. tostring(qstate.run_count)
      )

      local final_res = results[#results]
      assert.eq(final_res.ok, true)
      assert.eq(final_res.mode, "full", "coalesced mode should preserve full over partial")
      assert.eq(final_res.pdf_updated, true)
      assert.eq(nuxifier.status(buf_analysis).state, "idle")

      local pdf_text = extract_pdf_text(final_res.live_pdf)
      assert.truthy(
        pdf_text:find("NUXIFIER_COALESCE_STEP_5", 1, true) ~= nil,
        "final PDF must reflect latest edit (STEP_5)"
      )
      assert.eq(
        pdf_text:find("NUXIFIER_COALESCE_STEP_1", 1, true),
        nil,
        "final PDF must not contain stale STEP_1 token"
      )

      -- Preemption test (with cancel_on_edit = true): an edit arriving during an active draft build cancels the stale draft and runs once more.
      nuxifier.setup({
        debounce_ms = 80,
        shadow = { prefer_shm = true },
        compiler = { max_reruns = 3, cancel_on_edit = true },
      })
      local runs_before_preempt = qstate.run_count
      edit_with_token(10)
      local stale_res = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "edit",
        bufnr = buf_analysis,
        sync_to_root = false,
      }, function(r)
        stale_res = r
      end)

      wait_until(5000, function()
        local s = compiler.get_state(project.project_hash)
        return s ~= nil and s.active_pid ~= nil
      end, "stale draft build should spawn pdflatex")

      local latest_res = nil
      edit_with_token(99)
      compiler.schedule(project, {
        mode = "full",
        trigger = "edit",
        bufnr = buf_analysis,
        sync_to_root = false,
      }, function(r)
        latest_res = r
      end)

      wait_until(30000, function()
        return stale_res ~= nil and latest_res ~= nil
      end, "preempted draft and replacement build should finish")

      assert.eq(stale_res.cancelled, true, "stale draft build must be cancelled when new edit arrives")
      assert.eq(latest_res.ok, true, "replacement build must succeed")
      local runs_after_preempt = compiler.get_state(project.project_hash).run_count
      assert.eq(runs_after_preempt - runs_before_preempt, 2, "preemption should execute stale + 1 replacement run")

      local pdf_text_latest = extract_pdf_text(latest_res.live_pdf)
      assert.truthy(
        pdf_text_latest:find("NUXIFIER_COALESCE_STEP_99", 1, true) ~= nil,
        "PDF after preemption must reflect STEP_99"
      )

      io.stdout:write(
        string.format(
          "    [INFO] single-flight coalescing: 5 calls in %.1f ms -> %d run(s) (%.1f ms); preemption replacement=%.1f ms\n",
          burst_ms,
          qstate.run_count,
          final_res.duration_ms,
          latest_res.duration_ms
        )
      )
      io.stdout:flush()
    end)
  end)

  it("cancels active pdflatex process groups cleanly and escalates to SIGKILL on stubborn children", function()
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be installed")

    with_clean_compiler_env(function(ctx)
      -- Part A: Cancel a real running pdflatex build on sample_project.
      local main_tex = vim.fs.joinpath(FIXTURE_DIR, "main.tex")
      local buf_main = load_disk_buf(main_tex)
      table.insert(ctx.bufs, buf_main)

      local cfg = nuxifier.setup({
        debounce_ms = 200,
        shadow = { prefer_shm = true },
        compiler = { cancel_grace_ms = 150 },
      })
      local project = lua_assert(root.detect(buf_main, cfg))
      local ws = lua_assert(shadow.ensure(project, cfg))
      table.insert(ctx.workspaces, ws)

      local cancel_res = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "manual",
        bufnr = buf_main,
        sync_to_root = false,
      }, function(r)
        cancel_res = r
      end)

      local captured_pid = nil
      wait_until(5000, function()
        local s = compiler.get_state(project.project_hash)
        if s and s.active_pid then
          captured_pid = s.active_pid
          return true
        end
        return false
      end, "pdflatex subprocess should spawn and report active_pid")

      assert.truthy(is_pid_alive(captured_pid), "pdflatex process should be alive before cancel()")

      local t_cancel = vim.uv.hrtime()
      local did_cancel = compiler.cancel(project.project_hash)
      assert.eq(did_cancel, true, "compiler.cancel() must return true for an active build")

      wait_until(5000, function()
        return cancel_res ~= nil
      end, "cancelled build callback must fire")
      local cancel_ms = (vim.uv.hrtime() - t_cancel) / 1e6

      assert.eq(cancel_res.cancelled, true, "callback must receive cancelled = true")
      assert.eq(cancel_res.ok, false)
      assert.eq(is_pid_alive(captured_pid), false, "cancelled pdflatex child process must be dead")
      assert.eq(compiler.get_state(project.project_hash).active_pid, nil)
      assert.eq(nuxifier.status(buf_main).state, "idle")

      -- Part B: Verify SIGTERM -> cancel_grace_ms -> SIGKILL escalation kills entire detached process group
      -- (including grandchildren) via compiler.cancel_all().
      local tmp_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp_dir)
      local fake_bin = vim.fs.joinpath(tmp_dir, "bin")
      local fake_pdflatex = vim.fs.joinpath(fake_bin, "pdflatex")
      write_bytes(fake_pdflatex, "#!/usr/bin/env sh\ntrap '' TERM\nsleep 30 &\nwait\n")
      lua_assert(vim.uv.fs_chmod(fake_pdflatex, 493)) -- 0755

      local orig_path = vim.env.PATH
      vim.env.PATH = fake_bin .. ":" .. (orig_path or "")

      local ok_sub, err_sub = pcall(function()
        nuxifier.setup({
          debounce_ms = 500,
          compiler = { cancel_grace_ms = 80 },
        })

        local stubborn_proj = {
          root_dir = tmp_dir,
          main_tex = vim.fs.joinpath(tmp_dir, "stubborn.tex"),
          jobname = "stubborn",
          engine = "pdflatex",
          project_hash = root.hash_project(tmp_dir, vim.fs.joinpath(tmp_dir, "stubborn.tex")),
        }
        write_lines(stubborn_proj.main_tex, { "\\documentclass{article}\\begin{document}x\\end{document}" })
        local ws_stub = lua_assert(shadow.ensure(stubborn_proj))
        table.insert(ctx.workspaces, ws_stub)

        -- Also schedule a second debouncing project so cancel_all() cleans both active and pending timers.
        local pending_proj = {
          root_dir = tmp_dir,
          main_tex = vim.fs.joinpath(tmp_dir, "pending.tex"),
          jobname = "pending",
          engine = "pdflatex",
          project_hash = root.hash_project(tmp_dir, vim.fs.joinpath(tmp_dir, "pending.tex")),
        }
        local pending_cb_res = nil
        compiler.schedule(pending_proj, { mode = "full", trigger = "edit" }, function(r)
          pending_cb_res = r
        end)

        local stubborn_res = nil
        compiler.run_now(stubborn_proj, { mode = "full", trigger = "manual" }, function(r)
          stubborn_res = r
        end)

        local pgid = nil
        wait_until(5000, function()
          local s = compiler.get_state(stubborn_proj.project_hash)
          if s and s.active_pid then
            pgid = s.active_pid
            return true
          end
          return false
        end, "stubborn process group should spawn")

        -- Wait briefly so the child `sleep 30` is spawned inside the process group.
        vim.wait(40, function()
          return false
        end, 10)

        local t_kill = vim.uv.hrtime()
        compiler.cancel_all()

        wait_until(5000, function()
          return stubborn_res ~= nil and pending_cb_res ~= nil
        end, "cancel_all() must terminate stubborn process group via SIGKILL and cancel pending timer")
        local kill_ms = (vim.uv.hrtime() - t_kill) / 1e6

        assert.eq(stubborn_res.cancelled, true)
        assert.eq(pending_cb_res.cancelled, true)
        assert.eq(is_pid_alive(pgid), false, "stubborn process leader must be dead")

        -- Confirm zero lingering processes remain in the detached process group.
        local ps = vim.system({ "ps", "-o", "pid=", "-g", tostring(pgid) }, { text = true }):wait(5000)
        assert.eq(vim.trim(ps.stdout or ""), "", "zero lingering child processes allowed in cancelled process group")

        io.stdout:write(
          string.format(
            "    [INFO] cancellation timings: real pdflatex SIGTERM=%.1f ms, stubborn pgid SIGKILL=%.1f ms\n",
            cancel_ms,
            kill_ms
          )
        )
        io.stdout:flush()
      end)

      vim.env.PATH = orig_path
      if not ok_sub then
        error(err_sub, 0)
      end
    end)
  end)
end)
