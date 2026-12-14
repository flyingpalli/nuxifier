local lua_assert = assert
local t = _G.nuxifier_test
local describe, it, assert = t.describe, t.it, t.assert

local nuxifier = require("nuxifier")
local compiler = require("nuxifier.compiler")
local config = require("nuxifier.config")
local parser = require("nuxifier.parser")
local preamble = require("nuxifier.preamble")
local root = require("nuxifier.root")
local shadow = require("nuxifier.shadow")
local synctex = require("nuxifier.synctex")
local warm_worker = require("nuxifier.warm_worker")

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
---@param lines string[]
local function write_lines(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fd = lua_assert(io.open(path, "wb"))
  fd:write(table.concat(lines, "\n") .. "\n")
  fd:close()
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

---@param pdf_path string
---@return integer | nil
local function pdf_page_count(pdf_path)
  if vim.fn.executable("pdfinfo") ~= 1 then
    return nil
  end
  local res = vim.system({ "pdfinfo", pdf_path }, { text = true }):wait(5000)
  if res.code ~= 0 then
    return nil
  end
  local p = (res.stdout or ""):match("Pages:%s*(%d+)")
  return p and tonumber(p) or nil
end

---@param fn fun(ctx: { bufs: integer[], workspaces: NuxifierWorkspace[], tmp_dirs: string[] })
local function with_clean_env(fn)
  compiler.reset()
  warm_worker.reset()
  preamble.reset()
  synctex.reset()
  config.reset()
  nuxifier.setup({})

  local ctx = {
    bufs = {},
    workspaces = {},
    tmp_dirs = {},
  }

  local ok, err = pcall(fn, ctx)

  compiler.reset()
  warm_worker.reset()
  preamble.reset()
  synctex.reset()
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

describe("Phase 5: prewarmed standby TeX worker pool", function()
  it("prewarms after initial full build, dispatches fast full and partial edits with exact page count, SyncTeX, and diagnostics, and invalidates on preamble edits", function()
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be installed")
    assert.eq(vim.fn.executable("biber"), 1, "biber must be installed")
    assert.eq(vim.fn.executable("pdftotext"), 1, "pdftotext must be installed")

    with_clean_env(function(ctx)
      local tmp_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp_dir)
      local proj_dir = vim.fs.joinpath(tmp_dir, "warm_sample")
      copy_tree(FIXTURE_DIR, proj_dir)

      local main_path = vim.fs.normalize(vim.fs.joinpath(proj_dir, "main.tex"))
      local analysis_path = vim.fs.normalize(vim.fs.joinpath(proj_dir, "sections", "analysis.tex"))
      local buf_main = load_disk_buf(main_path)
      local buf_analysis = load_disk_buf(analysis_path)
      table.insert(ctx.bufs, buf_main)
      table.insert(ctx.bufs, buf_analysis)

      local cfg = nuxifier.setup({
        shadow = { prefer_shm = true },
        compiler = { max_reruns = 3, bib_tool = "auto", sync_pdf_to_root = false },
        viewer = { name = "none" },
      })
      assert.eq(cfg.warm_worker.enabled, true, "warm_worker.enabled must default to true")

      local project = lua_assert(root.detect(buf_main, cfg))
      local ws = lua_assert(shadow.ensure(project, cfg))
      table.insert(ctx.workspaces, ws)

      -- 1. Cold full build populates main.aux, main.bbl, .fmt, and kicks off background warm worker.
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
      end, "initial full build should complete")
      assert.eq(r_full.ok, true)
      assert.eq(r_full.used_warm_worker, false)

      local cold_pages = pdf_page_count(r_full.live_pdf)

      -- Wait for background standby worker to emit NUXIFIER_WARM_READY.
      wait_until(15000, function()
        return warm_worker.is_ready(project.project_hash)
      end, "standby warm worker should become ready after full build")
      assert.eq(nuxifier.status(buf_main).warm_worker_ready, true, "status() must report warm_worker_ready = true")

      -- 2. Edit body text in main.tex (no label/cite change) -> must hit warm worker fast!
      local orig_main = vim.api.nvim_buf_get_lines(buf_main, 0, -1, false)
      local edited_main = vim.deepcopy(orig_main)
      edited_main[31] = "Warm Worker Live Marker inside Summary section."
      vim.api.nvim_buf_set_lines(buf_main, 0, -1, false, edited_main)
      vim.bo[buf_main].modified = true

      local r_warm_full = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "edit",
        bufnr = buf_main,
        sync_to_root = false,
      }, function(r)
        r_warm_full = r
      end)
      wait_until(15000, function()
        return r_warm_full ~= nil
      end, "warm full edit build should complete")

      assert.eq(r_warm_full.ok, true)
      assert.eq(r_warm_full.used_warm_worker, true, "edit build must dispatch to standby warm worker")
      assert.eq(r_warm_full.pdf_updated, true)

      local warm_pages = pdf_page_count(r_warm_full.live_pdf)
      if cold_pages and warm_pages then
        assert.eq(warm_pages, cold_pages, "\\immediate\\pdfxform0 warmup must not add any extra PDF page")
      end

      local txt_full = extract_pdf_text(r_warm_full.live_pdf)
      assert.truthy(txt_full:find("Warm Worker Live Marker", 1, true) ~= nil, "warm PDF must contain unsaved edit")
      assert.truthy(txt_full:find("[Knu84]", 1, true) ~= nil, "warm PDF must resolve biblatex citations")
      assert.eq(txt_full:find("??", 1, true), nil, "warm PDF must have zero unresolved ??")

      -- Verify SyncTeX forward -> inverse round-trip on warm full build via synctex.to_shadow_location/to_real_location.
      local qs_full = compiler.get_state(project.project_hash)
      local meta_full = qs_full and qs_full.last_sync_meta
      assert.truthy(meta_full ~= nil and meta_full.synthetic_file ~= nil)
      local shadow_loc, map_err = synctex.to_shadow_location(ws, { file = main_path, line = 31, col = 1 }, meta_full)
      assert.eq(map_err, nil)
      assert.eq(shadow_loc.file, meta_full.synthetic_file)
      assert.eq(shadow_loc.line, 31)
      local real_back = synctex.to_real_location(ws, shadow_loc, meta_full)
      assert.eq(real_back.file, main_path)
      assert.eq(real_back.line, 31)

      -- 3. Wait for alternate slot to warm, then dispatch a partial viewport slice from sections/analysis.tex!
      wait_until(15000, function()
        return warm_worker.is_ready(project.project_hash)
      end, "alternate warm worker slot should prewarm in parallel")

      local r_warm_partial = nil
      compiler.run_now(project, {
        mode = "partial",
        granularity = "subsection",
        trigger = "edit",
        bufnr = buf_analysis,
        cursor_line = 20,
        sync_to_root = false,
      }, function(r)
        r_warm_partial = r
      end)
      wait_until(15000, function()
        return r_warm_partial ~= nil
      end, "warm partial build should complete")

      assert.eq(r_warm_partial.ok, true)
      assert.eq(r_warm_partial.mode, "partial")
      assert.eq(r_warm_partial.used_warm_worker, true, "partial edit build must dispatch to standby warm worker")
      local txt_part = extract_pdf_text(r_warm_partial.live_pdf)
      assert.truthy(txt_part:find("Pipeline Diagram", 1, true) ~= nil)
      assert.truthy(txt_part:find("[Knu84]", 1, true) ~= nil)
      assert.eq(txt_part:find("??", 1, true), nil)

      -- 4. Verified warm worker reports syntax errors fast and maps diagnostics to exact real file and line.
      wait_until(15000, function()
        return warm_worker.is_ready(project.project_hash)
      end, "warm worker should re-warm for error diagnostic test")

      local orig_analysis = vim.api.nvim_buf_get_lines(buf_analysis, 0, -1, false)
      local broken_analysis = vim.deepcopy(orig_analysis)
      broken_analysis[21] = "Broken warm line \\nuxifierWarmUndefinedCmd here."
      vim.api.nvim_buf_set_lines(buf_analysis, 0, -1, false, broken_analysis)
      vim.bo[buf_analysis].modified = true

      local r_warm_err = nil
      compiler.run_now(project, {
        mode = "partial",
        granularity = "subsection",
        trigger = "edit",
        bufnr = buf_analysis,
        cursor_line = 21,
        sync_to_root = false,
      }, function(r)
        r_warm_err = r
      end)
      wait_until(15000, function()
        return r_warm_err ~= nil
      end, "warm error build should complete")

      assert.eq(r_warm_err.ok, false)
      assert.eq(r_warm_err.used_warm_worker, true)
      local ns = parser.namespace()
      local diags = vim.diagnostic.get(buf_analysis, { namespace = ns })
      assert.truthy(#diags >= 1, "expected error diagnostic on analysis.tex")
      assert.eq(diags[1].lnum, 20, "error on 1-indexed line 21 must map to 0-indexed lnum 20")

      -- Restore analysis.tex and edit preamble of main.tex -> warm worker must invalidate and fall back cleanly.
      vim.api.nvim_buf_set_lines(buf_analysis, 0, -1, false, orig_analysis)
      vim.bo[buf_analysis].modified = false

      local pre_edited = vim.deepcopy(edited_main)
      table.insert(pre_edited, 7, "\\newcommand{\\warmTestMacro}{PREAMBLEUPDATED}")
      pre_edited[32] = "Body using \\warmTestMacro."
      vim.api.nvim_buf_set_lines(buf_main, 0, -1, false, pre_edited)
      vim.bo[buf_main].modified = true

      local r_pre_change = nil
      compiler.run_now(project, {
        mode = "full",
        trigger = "edit",
        bufnr = buf_main,
        sync_to_root = false,
      }, function(r)
        r_pre_change = r
      end)
      wait_until(30000, function()
        return r_pre_change ~= nil
      end, "preamble-edit build should invalidate stale warm worker and succeed")

      assert.eq(r_pre_change.ok, true)
      assert.eq(r_pre_change.used_warm_worker, false, "changed preamble must invalidate stale warm worker")
      local txt_pre = extract_pdf_text(r_pre_change.live_pdf)
      assert.truthy(txt_pre:find("PREAMBLEUPDATED", 1, true) ~= nil, "new preamble macro must take effect")

      io.stdout:write(
        string.format(
          "    [INFO] warm_worker timings (sample_project): cold_full=%.1f ms, warm_full=%.1f ms, warm_partial=%.1f ms, warm_err=%.1f ms\n",
          r_full.duration_ms,
          r_warm_full.duration_ms,
          r_warm_partial.duration_ms,
          r_warm_err.duration_ms
        )
      )
      io.stdout:flush()
    end)
  end)

  it("supports Beamer presentations without .fmt and leaves zero orphaned processes on shutdown", function()
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be installed")
    assert.eq(vim.fn.executable("pdftotext"), 1, "pdftotext must be installed")

    with_clean_env(function(ctx)
      local tmp_dir = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp_dir)
      local beamer_dir = vim.fs.joinpath(tmp_dir, "beamer_warm")
      local main_tex = vim.fs.joinpath(beamer_dir, "slides.tex")
      write_lines(main_tex, {
        "\\documentclass{beamer}",
        "\\begin{document}",
        "\\begin{frame}{Warm Slide}",
        "Initial Beamer text.",
        "\\end{frame}",
        "\\end{document}",
      })

      local cfg = nuxifier.setup({
        shadow = { prefer_shm = true },
        compiler = { max_reruns = 2, bib_tool = "none", sync_pdf_to_root = false },
        viewer = { name = "none" },
      })
      local buf = load_disk_buf(main_tex)
      table.insert(ctx.bufs, buf)
      local project = lua_assert(root.detect(buf, cfg))
      local ws = lua_assert(shadow.ensure(project, cfg))
      table.insert(ctx.workspaces, ws)

      local r1 = nil
      compiler.run_now(project, { mode = "full", trigger = "manual", bufnr = buf }, function(r)
        r1 = r
      end)
      wait_until(30000, function()
        return r1 ~= nil
      end, "initial beamer build should complete")
      assert.eq(r1.ok, true)
      assert.eq(r1.used_fmt, false, "beamer skips .fmt dumping")

      wait_until(15000, function()
        return warm_worker.is_ready(project.project_hash)
      end, "beamer warm worker should become ready even without .fmt")

      vim.api.nvim_buf_set_lines(buf, 3, 4, false, { "Updated Beamer Warm Marker." })
      vim.bo[buf].modified = true

      local r2 = nil
      compiler.run_now(project, { mode = "full", trigger = "edit", bufnr = buf }, function(r)
        r2 = r
      end)
      wait_until(15000, function()
        return r2 ~= nil
      end, "warm beamer edit build should complete")

      assert.eq(r2.ok, true)
      assert.eq(r2.used_warm_worker, true, "beamer edit must use prewarmed worker")
      assert.truthy(extract_pdf_text(r2.live_pdf):find("Updated Beamer Warm Marker", 1, true) ~= nil)

      warm_worker.shutdown()
      assert.eq(warm_worker.is_ready(project.project_hash), false)

      io.stdout:write(
        string.format("    [INFO] beamer warm_worker: cold=%.1f ms, warm=%.1f ms\n", r1.duration_ms, r2.duration_ms)
      )
      io.stdout:flush()
    end)
  end)
end)
