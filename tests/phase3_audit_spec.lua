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
local shortcuts = require("nuxifier.shortcuts")
local synctex = require("nuxifier.synctex")
local viewer = require("nuxifier.viewer")
local zathura = require("nuxifier.viewer.zathura")

local FIXTURE_DIR = vim.fs.normalize(vim.fs.joinpath(vim.fn.getcwd(), "tests", "fixtures", "sample_project"))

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

---@param path string
---@return string
local function read_bytes(path)
  local fd = lua_assert(io.open(path, "rb"))
  local data = fd:read("*a")
  fd:close()
  return data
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

---@param timeout_ms integer
---@param pred fun(): boolean
---@param msg string
local function wait_until(timeout_ms, pred, msg)
  local ok = vim.wait(timeout_ms, pred, 10)
  assert.truthy(ok, "timed out after " .. tostring(timeout_ms) .. " ms: " .. msg)
end

---@param fn fun(ctx: { bufs: integer[], tmp_dirs: string[], workspaces: NuxifierWorkspace[] })
local function with_clean_env(fn)
  compiler.reset()
  preamble.reset()
  parser.clear_diagnostics()
  shortcuts.reset()
  synctex.reset()
  viewer.reset()
  config.reset()
  nuxifier.setup({})

  local ctx = {
    bufs = {},
    tmp_dirs = {},
    workspaces = {},
  }

  local ok, err = pcall(fn, ctx)

  compiler.reset()
  preamble.reset()
  parser.clear_diagnostics()
  shortcuts.reset()
  synctex.reset()
  viewer.reset()
  config.reset()
  nuxifier.setup({})

  pcall(vim.cmd, "silent! cclose")
  pcall(vim.cmd, "silent! only")
  for _, b in ipairs(ctx.bufs) do
    if vim.api.nvim_buf_is_valid(b) then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  for _, ws in ipairs(ctx.workspaces) do
    pcall(shadow.cleanup, ws, true)
  end
  for _, dir in ipairs(ctx.tmp_dirs) do
    pcall(vim.fn.delete, dir, "rf")
  end

  if not ok then
    error(err, 0)
  end
end

describe("Phase 3 audit regressions: kpathsea env, compiler flags, and cancellation races", function()
  it("preserves trailing kpathsea colons when TEXINPUTS/BIBINPUTS/BSTINPUTS lack empty segments", function()
    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)
      local custom_tex = vim.fs.joinpath(tmp, "custom_macros")
      local proj_dir = vim.fs.joinpath(tmp, "proj")
      vim.fn.mkdir(custom_tex, "p")
      write_lines(vim.fs.joinpath(proj_dir, "main.tex"), {
        "\\documentclass{article}",
        "\\begin{document}",
        "System article.cls remains searchable.",
        "\\end{document}",
      })

      local orig_tex = vim.env.TEXINPUTS
      local orig_bib = vim.env.BIBINPUTS
      local orig_bst = vim.env.BSTINPUTS

      local ok, err = pcall(function()
        -- Case 1: Existing env without trailing colon must receive a trailing colon so system TeX paths work.
        vim.env.TEXINPUTS = custom_tex
        vim.env.BIBINPUTS = custom_tex
        vim.env.BSTINPUTS = custom_tex

        local proj = {
          root_dir = proj_dir,
          main_tex = vim.fs.joinpath(proj_dir, "main.tex"),
          jobname = "main",
          engine = "pdflatex",
          project_hash = root.hash_project(proj_dir, vim.fs.joinpath(proj_dir, "main.tex")),
        }
        local ws = lua_assert(shadow.ensure(proj))
        table.insert(ctx.workspaces, ws)

        local env = shadow.build_env(ws)
        assert.truthy(vim.endswith(env.TEXINPUTS, ":"), "TEXINPUTS must end with colon when existing lacks empty slot")
        assert.truthy(vim.endswith(env.BIBINPUTS, ":"), "BIBINPUTS must end with colon when existing lacks empty slot")
        assert.truthy(vim.endswith(env.BSTINPUTS, ":"), "BSTINPUTS must end with colon when existing lacks empty slot")

        -- Verify real pdflatex still locates system article.cls under this env.
        local res = vim
          .system({
            "pdflatex",
            "-interaction=nonstopmode",
            "-halt-on-error",
            "-output-directory=" .. ws.build_dir,
            proj.main_tex,
          }, {
            cwd = ws.build_dir,
            env = env,
            text = true,
          })
          :wait(15000)
        assert.eq(res.code, 0, "pdflatex must find article.cls when parent TEXINPUTS had no trailing colon")

        -- Case 2: Existing env with leading colon or :: keeps exact single empty slot without extra trailing colon.
        vim.env.TEXINPUTS = ":" .. custom_tex
        local env_leading = shadow.build_env(ws)
        assert.eq(env_leading.TEXINPUTS, ws.src_dir .. "//:" .. ws.root_dir .. "//::" .. custom_tex)
      end)

      vim.env.TEXINPUTS = orig_tex
      vim.env.BIBINPUTS = orig_bib
      vim.env.BSTINPUTS = orig_bst
      if not ok then
        error(err, 0)
      end
    end)
  end)

  it("preserves core non-interactive TeX flags when compiler.extra_args is customized and aborts swap on cancel", function()
    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)
      local proj_dir = vim.fs.joinpath(tmp, "custom_args_proj")
      local main_tex = vim.fs.joinpath(proj_dir, "main.tex")
      write_lines(main_tex, {
        "\\documentclass{article}",
        "\\begin{document}",
        "\\undefinedmacrowithcustomextraargs",
        "\\end{document}",
      })

      -- User overrides compiler.extra_args with only "-recorder" (omitting -interaction=nonstopmode / -halt-on-error).
      local cfg = nuxifier.setup({
        preamble = { enabled = false },
        compiler = {
          extra_args = { "-recorder" },
          timeout_ms = 5000,
          sync_pdf_to_root = false,
        },
        viewer = { name = "none" },
      })

      vim.cmd.edit(vim.fn.fnameescape(main_tex))
      local buf = vim.api.nvim_get_current_buf()
      table.insert(ctx.bufs, buf)

      local proj = lua_assert(root.detect(buf, cfg))
      local ws = lua_assert(shadow.ensure(proj, cfg))
      table.insert(ctx.workspaces, ws)

      -- Must fail quickly in nonstopmode with -file-line-error diagnostics instead of hanging on stdin.
      local res = nil
      compiler.run_now(proj, { mode = "full", trigger = "manual", bufnr = buf }, function(r)
        res = r
      end)
      wait_until(8000, function()
        return res ~= nil
      end, "build with custom extra_args should terminate promptly in nonstopmode")
      assert.eq(res.ok, false)
      assert.truthy(vim.uv.fs_stat(vim.fs.joinpath(ws.build_dir, "main.fls")) ~= nil, "-recorder flag must be honored")
      local diags = vim.diagnostic.get(buf, { namespace = parser.namespace() })
      assert.truthy(#diags >= 1, "-file-line-error diagnostics must still be parsed")

      -- Also verify cancelling during async PDF staging never overwrites live/main.pdf.
      local sentinel = "%PDF-1.4\n%sentinel\n%%EOF\n"
      local live_pdf = vim.fs.joinpath(ws.live_dir, "main.pdf")
      write_bytes(live_pdf, sentinel)
      write_lines(main_tex, {
        "\\documentclass{article}",
        "\\begin{document}",
        "Updated body text.",
        "\\end{document}",
      })
      vim.cmd("edit!")

      local orig_copyfile = vim.uv.fs_copyfile
      local cancelled_in_copy = false
      vim.uv.fs_copyfile = function(src, dst, flags_or_cb, maybe_cb)
        local cb = type(flags_or_cb) == "function" and flags_or_cb or maybe_cb
        if type(cb) == "function" and tostring(dst):find(".nuxifier.tmp.", 1, true) and not cancelled_in_copy then
          cancelled_in_copy = true
          return orig_copyfile(src, dst, function(copy_err)
            compiler.cancel(proj.project_hash)
            cb(copy_err)
          end)
        end
        return orig_copyfile(src, dst, flags_or_cb, maybe_cb)
      end

      local cancel_swap_res = nil
      local ok_run, run_err = pcall(function()
        compiler.run_now(proj, { mode = "full", trigger = "manual", bufnr = buf }, function(r)
          cancel_swap_res = r
        end)
        wait_until(10000, function()
          return cancel_swap_res ~= nil
        end, "cancelled staging run completion")
      end)
      vim.uv.fs_copyfile = orig_copyfile
      if not ok_run then
        error(run_err, 0)
      end

      assert.eq(cancelled_in_copy, true)
      assert.eq(cancel_swap_res.cancelled, true)
      assert.eq(cancel_swap_res.pdf_updated, false)
      assert.eq(read_bytes(live_pdf), sentinel, "cancelled build during fs_copyfile must leave live_pdf untouched")
    end)
  end)

  it("streams updates without cancelling active drafts when cancel_on_edit = false and caps wait with max_debounce_ms", function()
    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)
      local proj_dir = vim.fs.joinpath(tmp, "throttle_proj")
      local main_tex = vim.fs.joinpath(proj_dir, "main.tex")
      write_lines(main_tex, {
        "\\documentclass{article}",
        "\\begin{document}",
        "Step 0.",
        "\\end{document}",
      })

      local cfg = nuxifier.setup({
        debounce_ms = 100,
        max_debounce_ms = 180,
        preamble = { enabled = false },
        compiler = {
          cancel_on_edit = false,
          sync_pdf_to_root = false,
        },
        viewer = { name = "none" },
      })

      vim.cmd.edit(vim.fn.fnameescape(main_tex))
      local buf = vim.api.nvim_get_current_buf()
      table.insert(ctx.bufs, buf)
      local proj = lua_assert(root.detect(buf, cfg))
      local ws = lua_assert(shadow.ensure(proj, cfg))
      table.insert(ctx.workspaces, ws)

      -- 1. Continuous typing faster than debounce_ms (every 50 ms < 100 ms) still fires due to max_debounce_ms = 180.
      local t0 = vim.uv.hrtime()
      local started_during_typing = false
      for step = 1, 5 do
        vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "Continuous typing step " .. tostring(step) .. "." })
        vim.bo[buf].modified = true
        compiler.schedule(proj, { mode = "full", trigger = "edit", bufnr = buf })
        vim.wait(50, function()
          local s = compiler.get_state(proj.project_hash)
          if s and (s.has_active_run or s.run_count >= 1) then
            started_during_typing = true
            return true
          end
          return false
        end, 10)
      end
      assert.truthy(started_during_typing, "max_debounce_ms must start a build during continuous rapid typing")

      wait_until(15000, function()
        local s = compiler.get_state(proj.project_hash)
        return s ~= nil and not s.has_active_run and not s.has_timer and s.pending_req == nil
      end, "throttled burst completion")
      local _ = t0

      -- 2. When cancel_on_edit = false, an active draft build finishes (cancelled = false) while a new edit queues cleanly.
      vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "Active uncancelled draft." })
      vim.bo[buf].modified = true
      local first_res = nil
      compiler.run_now(proj, { mode = "full", trigger = "edit", bufnr = buf }, function(r)
        first_res = r
      end)

      wait_until(5000, function()
        local s = compiler.get_state(proj.project_hash)
        return s ~= nil and s.active_pid ~= nil
      end, "first draft pid spawn")

      vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "Queued follow-up draft." })
      vim.bo[buf].modified = true
      local second_res = nil
      compiler.schedule(proj, { mode = "full", trigger = "edit", bufnr = buf }, function(r)
        second_res = r
      end)

      wait_until(15000, function()
        return first_res ~= nil and second_res ~= nil
      end, "both uncancelled first draft and queued follow-up draft should complete")

      assert.eq(first_res.cancelled, false, "active draft must NOT be cancelled when cancel_on_edit = false")
      assert.eq(first_res.ok, true)
      assert.eq(first_res.pdf_updated, true, "first draft must publish intermediate PDF update while typing")
      assert.eq(second_res.ok, true)
      assert.eq(second_res.pdf_updated, true)
    end)
  end)
end)

describe("Phase 3 audit regressions: preamble subfile quarantine and spaced mylatexformat", function()
  it("splits before \\input subfiles loading unsafe packages in auto mode and supports spaced paths in mylatexformat", function()
    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)

      -- 1. Subfile pkg_bundle.tex loads hyperref and biblatex: auto mode must split before \input{pkg_bundle}.
      local proj_dir = vim.fs.joinpath(tmp, "subfile_unsafe")
      local main_tex = vim.fs.joinpath(proj_dir, "main.tex")
      write_lines(vim.fs.joinpath(proj_dir, "safe_macros.tex"), {
        "\\newcommand{\\R}{\\mathbb{R}}",
      })
      write_lines(vim.fs.joinpath(proj_dir, "pkg_bundle.tex"), {
        "\\usepackage{hyperref}",
        "\\usepackage[backend=biber]{biblatex}",
      })
      local main_lines = {
        "\\documentclass{article}", -- 1
        "\\usepackage{amsmath}", -- 2
        "\\input{safe_macros}", -- 3 (safe -> dumped)
        "\\input{pkg_bundle}", -- 4 (loads hyperref & biblatex -> split_line = 4)
        "\\begin{document}", -- 5
        "Hello",
        "\\end{document}",
      }
      write_lines(main_tex, main_lines)

      local cfg = nuxifier.setup({ preamble = { mode = "auto" } })
      local proj = {
        root_dir = proj_dir,
        main_tex = main_tex,
        jobname = "main",
        engine = "pdflatex",
        project_hash = root.hash_project(proj_dir, main_tex),
      }

      local plan = preamble.analyze(proj, main_lines, cfg)
      assert.eq(plan.supported, true)
      assert.eq(plan.split_line, 4, "must split right before \\input{pkg_bundle} on line 4")
      assert.eq(#plan.dumped_lines, 3)

      -- Explicit % !nuxifier-endofdump after \input{pkg_bundle} still overrides auto quarantine.
      local override_lines = vim.deepcopy(main_lines)
      table.insert(override_lines, 5, "% !nuxifier-endofdump")
      local plan_override = preamble.analyze(proj, override_lines, cfg)
      assert.eq(plan_override.supported, true)
      assert.eq(plan_override.split_line, 6)

      -- 2. Spaced project path in mylatexformat mode dumps cleanly without token-splitting failure.
      if vim.fn.executable("pdftex") == 1 and vim.fn.executable("kpsewhich") == 1 then
        local kpse = vim.system({ "kpsewhich", "mylatexformat.ltx" }, { text = true }):wait(3000)
        if kpse.code == 0 and vim.trim(kpse.stdout or "") ~= "" then
          local spaced_dir = vim.fs.joinpath(tmp, "My Spaced Papers 2026")
          local spaced_main = vim.fs.joinpath(spaced_dir, "my draft.tex")
          local spaced_lines = {
            "\\documentclass{article}",
            "\\usepackage{amsmath}",
            "\\begin{document}",
            "Spaced path mylatexformat test.",
            "\\end{document}",
          }
          write_lines(spaced_main, spaced_lines)

          local cfg_mlf = nuxifier.setup({
            preamble = { enabled = true, mode = "mylatexformat" },
          })
          local proj_sp = {
            root_dir = spaced_dir,
            main_tex = spaced_main,
            jobname = "my draft",
            engine = "pdflatex",
            project_hash = root.hash_project(spaced_dir, spaced_main),
          }
          local ws_sp = lua_assert(shadow.ensure(proj_sp, cfg_mlf))
          table.insert(ctx.workspaces, ws_sp)

          local plan_sp = preamble.analyze(proj_sp, spaced_lines, cfg_mlf)
          assert.eq(plan_sp.supported, true)
          local fmt_res = nil
          preamble.ensure_format(proj_sp, ws_sp, plan_sp, cfg_mlf, function(r)
            fmt_res = r
          end)
          wait_until(20000, function()
            return fmt_res ~= nil
          end, "spaced mylatexformat dump completion")
          assert.eq(fmt_res.ok, true, "mylatexformat dump on spaced path failed: " .. tostring(fmt_res.err))
        end
      end
    end)
  end)
end)

describe("Phase 3 audit regressions: parser stack edge cases and multi-file diagnostics", function()
  it("handles unquoted spaced paths, indented hbox dumps, l.<num> unbalanced parens, and 79-col ')' wraps", function()
    with_clean_env(function()
      local root_dir = "/tmp/My Papers 2026"
      local src_dir = "/dev/shm/nuxifier-nvim/hashsp/src"
      ---@type NuxifierWorkspace
      local ws = {
        project_hash = "hashsp",
        root_dir = root_dir,
        base_dir = "/dev/shm/nuxifier-nvim/hashsp",
        src_dir = src_dir,
        build_dir = "/dev/shm/nuxifier-nvim/hashsp/build",
        fmt_dir = "/dev/shm/nuxifier-nvim/hashsp/fmt",
        live_dir = "/dev/shm/nuxifier-nvim/hashsp/live",
        using_shm = true,
        shadowed_files = {},
      }

      -- Construct a 79-column line ending with ')' right before an absolute -file-line-error line.
      local prefix_78 = "(" .. string.rep("a", 73) .. ".sty"
      local line_79_close = prefix_78 .. ")"
      assert.eq(#line_79_close, 79)

      local log_text = table.concat({
        "(" .. root_dir .. "/my draft.tex",
        "(" .. root_dir .. "/sub dir/part one.tex",
        "Overfull \\hbox (8.5pt too wide) in paragraph at lines 4--5",
        "[] \\OT1/cmr/m/n/10 Indented paragraph with unbalanced ( interval",
        root_dir .. "/sub dir/part one.tex:9: Undefined control sequence.",
        "l.9 \\bad($x \\in (0, 1]$",
        "<argument> (unbalanced_arg",
        "LaTeX Warning: Reference `eq:spaced' on page 1 undefined on input line 12.",
        ")",
        line_79_close,
        root_dir .. "/my draft.tex:25: Missing $ inserted.",
        "LaTeX Warning: Label `sec:dup' multiply defined on input line 30.",
        ")",
      }, "\n")

      local items = parser.parse_log_text(log_text, ws, nil, config.get())
      assert.eq(#items, 4, "expected 2 errors + 2 warnings, got: " .. vim.inspect(items))

      -- 1. Error in spaced subfile.
      assert.eq(items[1].file, root_dir .. "/sub dir/part one.tex")
      assert.eq(items[1].lnum, 8)
      assert.eq(items[1].severity, vim.diagnostic.severity.ERROR)

      -- 2. Warning in spaced subfile (unbalanced '(' in hbox/l.9/<argument> did NOT corrupt stack).
      assert.eq(items[2].file, root_dir .. "/sub dir/part one.tex")
      assert.eq(items[2].lnum, 11)
      assert.eq(items[2].severity, vim.diagnostic.severity.WARN)

      -- 3. Error after 79-col ')' line was NOT glued onto '.sty)'.
      assert.eq(items[3].file, root_dir .. "/my draft.tex")
      assert.eq(items[3].lnum, 24)
      assert.eq(items[3].severity, vim.diagnostic.severity.ERROR)

      -- 4. Warning after subfile ')' popped cleanly back to 'my draft.tex'.
      assert.eq(items[4].file, root_dir .. "/my draft.tex")
      assert.eq(items[4].lnum, 29)
      assert.eq(items[4].severity, vim.diagnostic.severity.WARN)
    end)
  end)

  it("clears diagnostics on unloaded and external ../ files and publishes cached diagnostics on BufReadPost", function()
    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)
      local shared_dir = vim.fs.normalize(vim.fs.joinpath(tmp, "shared"))
      local proj_dir = vim.fs.normalize(vim.fs.joinpath(tmp, "proj"))
      local ext_macros = vim.fs.joinpath(shared_dir, "ext_macros.tex")
      local main_tex = vim.fs.joinpath(proj_dir, "main.tex")
      local sub_tex = vim.fs.joinpath(proj_dir, "sections", "unopened.tex")

      write_lines(ext_macros, { "\\badextmacro" })
      write_lines(sub_tex, { "\\section{Sub}", "\\badsubmacro" })
      write_lines(main_tex, {
        "\\documentclass{article}",
        "\\begin{document}",
        "\\input{sections/unopened}",
        "\\end{document}",
      })

      vim.cmd.edit(vim.fn.fnameescape(ext_macros))
      local ext_buf = vim.api.nvim_get_current_buf()
      table.insert(ctx.bufs, ext_buf)

      vim.cmd.edit(vim.fn.fnameescape(main_tex))
      local main_buf = vim.api.nvim_get_current_buf()
      table.insert(ctx.bufs, main_buf)

      local ns = parser.namespace()

      -- 1. Publish an error on external ../shared/ext_macros.tex and on main.tex, then unload main_buf
      --    Wait: test unloading a subfile buffer and clearing external buffer on clean publish!
      vim.cmd.edit(vim.fn.fnameescape(sub_tex))
      local sub_buf = vim.api.nvim_get_current_buf()
      table.insert(ctx.bufs, sub_buf)

      parser.publish_diagnostics({
        { file = ext_macros, lnum = 0, col = 0, severity = vim.diagnostic.severity.ERROR, message = "ext err", source = "nuxifier" },
        { file = sub_tex, lnum = 1, col = 0, severity = vim.diagnostic.severity.ERROR, message = "sub err", source = "nuxifier" },
      }, proj_dir)

      assert.eq(#vim.diagnostic.get(ext_buf, { namespace = ns }), 1, "external buffer should get diagnostic")
      assert.eq(#vim.diagnostic.get(sub_buf, { namespace = ns }), 1, "subfile buffer should get diagnostic")

      -- Unload sub_buf (keeps bufnr valid, marks is_loaded = false), then publish clean build.
      vim.api.nvim_set_current_buf(main_buf)
      vim.cmd("bunload " .. tostring(sub_buf))
      assert.eq(vim.api.nvim_buf_is_loaded(sub_buf), false)
      assert.eq(vim.api.nvim_buf_is_valid(sub_buf), true)

      parser.publish_diagnostics({}, proj_dir)
      assert.eq(#vim.diagnostic.get(ext_buf, { namespace = ns }), 0, "external ../ buffer diagnostic must clear")
      assert.eq(#vim.diagnostic.get(sub_buf, { namespace = ns }), 0, "unloaded buffer diagnostic must clear")

      -- 2. Wipe sub_buf so sections/unopened.tex is NOT open during a failing real build, then open it via :edit.
      vim.api.nvim_buf_delete(sub_buf, { force = true })
      nuxifier.setup({ preamble = { enabled = false }, viewer = { name = "none" } })
      local proj = lua_assert(root.detect(main_buf, config.get()))
      local ws = lua_assert(shadow.ensure(proj, config.get()))
      table.insert(ctx.workspaces, ws)

      local build_res = nil
      nuxifier.full_build(main_buf, function(r)
        build_res = r
      end)
      wait_until(15000, function()
        return build_res ~= nil
      end, "failing build with unopened subfile")
      assert.eq(build_res.ok, false)

      -- Opening sections/unopened.tex now should attach cached diagnostics via BufReadPost.
      vim.cmd.edit(vim.fn.fnameescape(sub_tex))
      local reopened_buf = vim.api.nvim_get_current_buf()
      table.insert(ctx.bufs, reopened_buf)
      local reopened_diags = vim.diagnostic.get(reopened_buf, { namespace = ns })
      assert.truthy(#reopened_diags >= 1, "newly opened subfile should receive cached build diagnostics on BufReadPost")
      assert.eq(reopened_diags[1].lnum, 1)
    end)
  end)
end)

describe("Phase 3 audit regressions: viewer race, shortcuts, inverse search, VimLeavePre, and live RPC", function()
  it("prevents duplicate or post-stop Zathura launches when adapter.is_running races with stop() and restart", function()
    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)
      local proj_dir = vim.fs.joinpath(tmp, "viewer_race")
      copy_tree(FIXTURE_DIR, proj_dir)
      local main_tex = vim.fs.joinpath(proj_dir, "main.tex")

      local pending_is_running = {}
      local open_calls = 0

      viewer.register("zathura", {
        name = "zathura",
        is_available = function()
          return true
        end,
        open = function()
          open_calls = open_calls + 1
          return true
        end,
        is_running = function(_, cb)
          table.insert(pending_is_running, cb)
        end,
        reload = function()
          return true
        end,
        forward_sync = function()
          return true
        end,
        close = function()
          return true
        end,
      })

      nuxifier.setup({
        preamble = { enabled = false },
        compiler = { bib_tool = "none", sync_pdf_to_root = false },
        viewer = { name = "zathura", auto_open = true },
      })

      vim.cmd.edit(vim.fn.fnameescape(main_tex))
      local buf = vim.api.nvim_get_current_buf()
      table.insert(ctx.bufs, buf)
      local proj = lua_assert(root.detect(buf, config.get()))
      local ws = lua_assert(shadow.ensure(proj, config.get()))
      table.insert(ctx.workspaces, ws)

      -- Build 1 completes and starts async is_running #1 (held pending).
      nuxifier.start(buf)
      local r1 = nil
      nuxifier.full_build(buf, function(r)
        r1 = r
      end)
      wait_until(15000, function()
        return r1 ~= nil
      end, "build 1 completion")
      assert.eq(#pending_is_running, 1)
      assert.eq(open_calls, 0)

      -- Stop live mode BEFORE is_running #1 resolves, then restart and run Build 2 (queuing is_running #2).
      nuxifier.stop(buf)
      nuxifier.start(buf)
      local r2 = nil
      nuxifier.full_build(buf, function(r)
        r2 = r
      end)
      wait_until(15000, function()
        return r2 ~= nil
      end, "build 2 completion")
      assert.eq(#pending_is_running, 2)

      -- Resolve stale is_running #1 first: must be ignored (0 opens).
      pending_is_running[1](false)
      assert.eq(open_calls, 0, "stale is_running callback from before stop() must not open viewer")

      -- Resolve current is_running #2: opens viewer exactly once.
      pending_is_running[2](false)
      assert.eq(open_calls, 1, "current session is_running callback must open viewer exactly once")
      nuxifier.stop(buf)
    end)
  end)

  it("preserves user overrides on shortcut re-attach, detaches on BufUnload after stop, and guards scratch auto_start", function()
    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)
      local proj_dir = vim.fs.joinpath(tmp, "shortcuts_audit")
      copy_tree(FIXTURE_DIR, proj_dir)
      local main_tex = vim.fs.joinpath(proj_dir, "main.tex")

      -- 1. auto_start = true must NOT error or start on unnamed or nofile preview buffers.
      local err_notifs = {}
      local orig_notify = vim.notify
      vim.notify = function(msg, level)
        if level == vim.log.levels.ERROR then
          table.insert(err_notifs, msg)
        end
      end

      local ok_scratch, scratch_err = pcall(function()
        nuxifier.setup({
          auto_start = true,
          shortcuts = { enabled = true, insert_math = true },
          viewer = { name = "none" },
        })

        local unnamed = vim.api.nvim_create_buf(true, false)
        table.insert(ctx.bufs, unnamed)
        vim.bo[unnamed].filetype = "tex"
        assert.eq(nuxifier.status(unnamed).active, false, "unnamed buffer must not auto_start")

        local preview = vim.api.nvim_create_buf(false, true)
        table.insert(ctx.bufs, preview)
        vim.api.nvim_buf_set_name(preview, vim.fs.joinpath(proj_dir, "preview.tex"))
        vim.bo[preview].buftype = "nofile"
        vim.bo[preview].filetype = "tex"
        assert.eq(nuxifier.status(preview).active, false, "nofile preview buffer must not auto_start")
        assert.eq(#shortcuts.get_attached(preview), 0, "nofile preview buffer must not attach shortcuts")
      end)
      vim.notify = orig_notify
      if not ok_scratch then
        error(scratch_err, 0)
      end
      assert.eq(#err_notifs, 0, "scratch/preview tex buffers must emit zero ERROR notifications")

      -- 2. Shortcuts survive stop(), preserve manual user overrides on re-attach, prune removed keys, and detach on BufUnload.
      nuxifier.setup({
        auto_start = false,
        shortcuts = { enabled = true, insert_math = true },
        coexistence = { respect_vimtex = true, override_vimtex_keymaps = false },
        viewer = { name = "none" },
      })

      vim.cmd.edit(vim.fn.fnameescape(main_tex))
      local buf = vim.api.nvim_get_current_buf()
      table.insert(ctx.bufs, buf)

      nuxifier.start(buf)
      assert.truthy(#shortcuts.get_attached(buf) > 0)

      -- User manually rebinds <localleader>no after initial attach.
      vim.keymap.set("n", "<localleader>no", ":echo 'manual-override'<CR>", {
        buffer = buf,
        desc = "Manual user outline",
      })

      -- Reconfigure insert_math = false: <M-f> must be detached while user's <localleader>no is preserved!
      local updated_cfg = nuxifier.setup({
        auto_start = false,
        shortcuts = { enabled = true, insert_math = false },
        coexistence = { respect_vimtex = true, override_vimtex_keymaps = false },
        viewer = { name = "none" },
      })
      shortcuts.attach(buf, updated_cfg)

      local no_map = vim.api.nvim_buf_call(buf, function()
        return vim.fn.maparg("<localleader>no", "n", false, true)
      end)
      assert.eq(no_map.desc, "Manual user outline", "re-attach must not clobber user's manual mapping override")

      local mf_map = vim.api.nvim_buf_call(buf, function()
        return vim.fn.maparg("<M-f>", "i", false, true)
      end)
      assert.eq(mf_map.lhs or "", "", "disabling insert_math must remove previously attached <M-f>")

      -- Stop live mode: <localleader>nt remains attached until BufUnload.
      nuxifier.stop(buf)
      assert.truthy(#shortcuts.get_attached(buf) > 0, "shortcuts remain attached across stop() when enabled")

      local alt = vim.api.nvim_create_buf(true, true)
      table.insert(ctx.bufs, alt)
      vim.api.nvim_set_current_buf(alt)
      vim.cmd("bunload " .. tostring(buf))
      assert.eq(#shortcuts.get_attached(buf), 0, "BufUnload after stop() must detach shortcuts without leaking")
    end)
  end)

  it("avoids special windows in inverse_search, resolves symlinked PDFs in zathura, and cleans up on VimLeavePre", function()
    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)

      -- 1. inverse_search must not clobber quickfix window when opening a non-visible subfile.
      local proj_dir = vim.fs.normalize(vim.fs.joinpath(tmp, "inv_proj"))
      local main_tex = vim.fs.joinpath(proj_dir, "main.tex")
      local sub_tex = vim.fs.joinpath(proj_dir, "sub.tex")
      write_lines(main_tex, { "\\documentclass{article}", "\\begin{document}", "\\input{sub}", "\\end{document}" })
      write_lines(sub_tex, { "Line 1", "Line 2 target", "Line 3" })

      vim.cmd.edit(vim.fn.fnameescape(main_tex))
      local main_buf = vim.api.nvim_get_current_buf()
      local edit_win = vim.api.nvim_get_current_win()
      table.insert(ctx.bufs, main_buf)

      vim.fn.setqflist({ { filename = main_tex, lnum = 1, text = "qf item" } }, "r")
      vim.cmd("copen")
      local qf_win = vim.api.nvim_get_current_win()
      assert.eq(vim.bo[vim.api.nvim_win_get_buf(qf_win)].buftype, "quickfix")

      local ok_inv, inv_err = synctex.inverse_search(sub_tex, 2, 1)
      assert.eq(ok_inv, true, tostring(inv_err))
      assert.eq(vim.api.nvim_get_current_win(), edit_win, "inverse_search must jump in normal editor window, not quickfix")
      assert.eq(vim.bo[vim.api.nvim_win_get_buf(qf_win)].buftype, "quickfix", "quickfix window must stay intact")
      assert.eq(vim.api.nvim_win_get_cursor(edit_win)[1], 2)
      table.insert(ctx.bufs, vim.api.nvim_get_current_buf())
      pcall(vim.cmd, "cclose")

      -- 2. zathura.is_running matches symlinked PDF paths via fs_realpath.
      local real_pdf_dir = vim.fs.joinpath(tmp, "real_live")
      local link_pdf_dir = vim.fs.joinpath(tmp, "link_live")
      local real_pdf = vim.fs.joinpath(real_pdf_dir, "main.pdf")
      write_bytes(real_pdf, "%PDF-1.4\n%%EOF\n")
      lua_assert(vim.uv.fs_symlink(real_pdf_dir, link_pdf_dir))
      local link_pdf = vim.fs.joinpath(link_pdf_dir, "main.pdf")

      local orig_sys = vim.system
      local orig_dbus = vim.env.DBUS_SESSION_BUS_ADDRESS
      vim.env.DBUS_SESSION_BUS_ADDRESS = "unix:path=/tmp/fake-dbus"
      vim.system = function(cmd, _, on_exit)
        local out = ""
        if cmd[1] == "gdbus" and cmd[9] == "org.freedesktop.DBus.ListNames" then
          out = "(['org.pwmt.zathura.PID-3131'],)\n"
        elseif cmd[1] == "gdbus" and cmd[11] == "filename" then
          out = "(<'" .. vim.fs.normalize(real_pdf) .. "'>,)\n"
        end
        if on_exit then
          on_exit({ code = 0, stdout = out, stderr = "" })
        end
        return { pid = 3131, wait = function() return { code = 0, stdout = out, stderr = "" } end }
      end
      local matched_symlink = nil
      local ok_z, z_err = pcall(function()
        zathura.is_running(link_pdf, function(r)
          matched_symlink = r
        end)
        wait_until(2000, function()
          return matched_symlink ~= nil
        end, "symlinked zathura is_running check")
      end)
      vim.system = orig_sys
      vim.env.DBUS_SESSION_BUS_ADDRESS = orig_dbus
      if not ok_z then
        error(z_err, 0)
      end
      assert.eq(matched_symlink, true, "zathura.is_running must match symlinked PDF path to realpath")

      -- 3. VimLeavePre kills stubborn SIGTERM-trapping process groups and deletes shadow dir even after stop().
      local fake_bin = vim.fs.joinpath(tmp, "fake_bin")
      local fake_pdflatex = vim.fs.joinpath(fake_bin, "pdflatex")
      write_bytes(
        fake_pdflatex,
        "#!/usr/bin/env sh\ntrap '' TERM\nsleep 30 &\nwait\n"
      )
      lua_assert(vim.uv.fs_chmod(fake_pdflatex, 493))

      local orig_path = vim.env.PATH
      vim.env.PATH = fake_bin .. ":" .. (orig_path or "")
      local ok_exit, exit_err = pcall(function()
        local fallback_shadow = vim.fs.joinpath(tmp, "exit_shadow")
        nuxifier.setup({
          preamble = { enabled = false },
          compiler = { cancel_grace_ms = 50, sync_pdf_to_root = false },
          shadow = { prefer_shm = false, fallback_dir = fallback_shadow, cleanup_on_exit = true },
          viewer = { name = "none" },
        })

        -- Project A: started then stopped before VimLeavePre -> must STILL be cleaned up on VimLeavePre!
        local proj_a_dir = vim.fs.joinpath(tmp, "proj_stopped")
        local proj_a_tex = vim.fs.joinpath(proj_a_dir, "a.tex")
        write_lines(proj_a_tex, { "\\documentclass{article}", "\\begin{document}", "A", "\\end{document}" })
        vim.cmd.edit(vim.fn.fnameescape(proj_a_tex))
        local buf_a = vim.api.nvim_get_current_buf()
        table.insert(ctx.bufs, buf_a)
        nuxifier.start(buf_a)
        local proj_a = lua_assert(root.detect(buf_a, config.get()))
        local ws_a = lua_assert(shadow.ensure(proj_a, config.get()))
        write_lines(vim.fs.joinpath(ws_a.fmt_dir, "cached.fmt"), { "fmt" })
        nuxifier.stop(buf_a)
        assert.truthy(vim.uv.fs_stat(ws_a.base_dir) ~= nil)

        -- Project B: active stubborn build running during VimLeavePre -> must SIGKILL pgid and delete ws_b.base_dir!
        local proj_b_dir = vim.fs.joinpath(tmp, "proj_active")
        local proj_b_tex = vim.fs.joinpath(proj_b_dir, "b.tex")
        write_lines(proj_b_tex, { "\\documentclass{article}", "\\begin{document}", "B", "\\end{document}" })
        vim.cmd.edit(vim.fn.fnameescape(proj_b_tex))
        local buf_b = vim.api.nvim_get_current_buf()
        table.insert(ctx.bufs, buf_b)
        local proj_b = lua_assert(root.detect(buf_b, config.get()))
        nuxifier.full_build(buf_b)

        local pgid = nil
        wait_until(5000, function()
          local s = compiler.get_state(proj_b.project_hash)
          if s and s.active_pid then
            pgid = s.active_pid
            return true
          end
          return false
        end, "stubborn process spawn before VimLeavePre")
        vim.wait(30, function() return false end, 10)

        local ws_b_base = vim.fs.joinpath(fallback_shadow, proj_b.project_hash)
        assert.truthy(vim.uv.fs_stat(ws_b_base) ~= nil)

        vim.api.nvim_exec_autocmds("VimLeavePre", {})

        local ps = vim.system({ "ps", "-o", "pid=", "-g", tostring(pgid) }, { text = true }):wait(3000)
        assert.eq(vim.trim(ps.stdout or ""), "", "VimLeavePre must leave zero orphaned child processes")
        assert.eq(vim.uv.fs_stat(ws_a.base_dir), nil, "VimLeavePre must clean up stopped project shadow dir")
        assert.eq(vim.uv.fs_stat(ws_b_base), nil, "VimLeavePre must completely delete active project shadow dir")
      end)
      vim.env.PATH = orig_path
      if not ok_exit then
        error(exit_err, 0)
      end
    end)
  end)

  it("fires TextChanged and TextChangedI naturally from real keystrokes over an RPC Neovim session", function()
    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)
      local sock = vim.fs.joinpath(tmp, "nvim.sock")
      local proj_dir = vim.fs.joinpath(tmp, "rpc_proj")
      local main_tex = vim.fs.joinpath(proj_dir, "main.tex")
      local shadow_dir = vim.fs.joinpath(tmp, "rpc_shadow")
      write_lines(main_tex, {
        "\\documentclass{article}",
        "\\begin{document}",
        "Initial line.",
        "\\end{document}",
      })

      local repo_root = vim.fn.getcwd()
      local srv = vim.system({ vim.v.progpath, "--headless", "--listen", sock, "-u", "NONE", "-n" })
      local ch = nil

      local ok, err = pcall(function()
        wait_until(3000, function()
          return vim.uv.fs_stat(sock) ~= nil
        end, "child Neovim RPC socket creation")

        ch = vim.fn.sockconnect("pipe", sock, { rpc = true })
        vim.rpcrequest(ch, "nvim_exec_lua", [[
          local rtp_root, tex_path, fb_dir = ...
          vim.opt.rtp:prepend(rtp_root)
          vim.cmd.runtime({ "plugin/nuxifier.lua", bang = true })
          require("nuxifier").setup({
            compile_in_insert = true,
            debounce_ms = 2000,
            preamble = { enabled = false },
            shadow = { prefer_shm = false, fallback_dir = fb_dir, cleanup_on_exit = true },
            viewer = { name = "none" },
          })
          vim.cmd.edit(vim.fn.fnameescape(tex_path))
          require("nuxifier").start()
        ]], { repo_root, main_tex, shadow_dir })

        -- Type in Insert mode via nvim_input -> triggers TextChangedI -> state becomes 'debouncing'.
        vim.rpcrequest(ch, "nvim_input", "GoTyped in insert mode.")
        wait_until(2000, function()
          return vim.rpcrequest(ch, "nvim_exec_lua", "return require('nuxifier').status().state == 'debouncing'", {})
        end, "real insert keystrokes should arm debounce timer via TextChangedI")

        -- Cancel timer via stop, restart with compile_in_insert = false, and verify normal-mode edit fires TextChanged.
        vim.rpcrequest(ch, "nvim_input", "<Esc>")
        vim.rpcrequest(ch, "nvim_exec_lua", [[
          require("nuxifier").stop()
          require("nuxifier").setup({
            compile_in_insert = false,
            debounce_ms = 2000,
            preamble = { enabled = false },
            shadow = { prefer_shm = false, fallback_dir = ..., cleanup_on_exit = true },
            viewer = { name = "none" },
          })
          require("nuxifier").start()
        ]], { shadow_dir })

        vim.rpcrequest(ch, "nvim_input", "dd")
        wait_until(2000, function()
          return vim.rpcrequest(ch, "nvim_exec_lua", "return require('nuxifier').status().state == 'debouncing'", {})
        end, "real normal-mode 'dd' keystrokes should arm debounce timer via TextChanged")
      end)

      if ch then
        pcall(vim.rpcnotify, ch, "nvim_command", "qa!")
        pcall(vim.fn.chanclose, ch)
      end
      pcall(function()
        srv:wait(2000)
      end)

      if not ok then
        error(err, 0)
      end
    end)
  end)

  it("skips renaming live_pdf on byte-identical rebuilds while still updating synctex.gz", function()
    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)
      local proj_dir = vim.fs.normalize(vim.fs.joinpath(tmp, "noop_swap"))
      local main_tex = vim.fs.joinpath(proj_dir, "main.tex")
      write_lines(main_tex, {
        "\\documentclass{article}",
        "\\begin{document}",
        "Deterministic body paragraph. Date: \\today.",
        "\\end{document}",
      })

      nuxifier.setup({
        preamble = { enabled = false },
        compiler = { bib_tool = "none", sync_pdf_to_root = false },
        warm_worker = { enabled = false },
        viewer = { name = "none" },
      })

      vim.cmd.edit(vim.fn.fnameescape(main_tex))
      local buf = vim.api.nvim_get_current_buf()
      table.insert(ctx.bufs, buf)

      local proj = lua_assert(root.detect(buf, config.get()))
      local ws = lua_assert(shadow.ensure(proj, config.get()))
      table.insert(ctx.workspaces, ws)

      -- First build creates live/main.pdf and stabilizes build/main.aux.
      local r1 = nil
      compiler.run_now(proj, { mode = "full", trigger = "edit", bufnr = buf }, function(res)
        r1 = res
      end)
      wait_until(15000, function()
        return r1 ~= nil
      end, "initial deterministic build")
      assert.eq(r1.ok, true)

      -- Second build after .aux exists ensures baseline PDF is stabilized.
      local r2 = nil
      compiler.run_now(proj, { mode = "full", trigger = "edit", bufnr = buf }, function(res)
        r2 = res
      end)
      wait_until(15000, function()
        return r2 ~= nil
      end, "second deterministic build")
      assert.eq(r2.ok, true)

      local pdf_before = lua_assert(vim.uv.fs_stat(r2.live_pdf))
      local sync_before = lua_assert(vim.uv.fs_stat(r2.live_synctex))

      -- Add pure TeX comments above the body paragraph so line numbers shift while PDF bytes stay identical.
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
        "\\documentclass{article}",
        "\\begin{document}",
        "% pure comment line 1",
        "% pure comment line 2",
        "Deterministic body paragraph. Date: \\today.",
        "\\end{document}",
      })

      local r3 = nil
      compiler.run_now(proj, { mode = "full", trigger = "edit", bufnr = buf }, function(res)
        r3 = res
      end)
      wait_until(15000, function()
        return r3 ~= nil
      end, "comment-only deterministic rebuild")
      assert.eq(r3.ok, true)
      assert.eq(r3.pdf_updated, true)

      -- Verify FORCE_SOURCE_DATE is not forced by shadow.build_env and \today renders the real year, not 1970.
      local env = shadow.build_env(ws)
      if not vim.env.FORCE_SOURCE_DATE or vim.env.FORCE_SOURCE_DATE == "" then
        assert.eq(env.FORCE_SOURCE_DATE, nil, "shadow.build_env must not force FORCE_SOURCE_DATE=1")
      end
      if vim.fn.executable("pdftotext") == 1 then
        local txt = vim.system({ "pdftotext", r3.live_pdf, "-" }, { text = true }):wait(5000)
        assert.eq(txt.code, 0)
        local cur_year = os.date("%Y")
        assert.truthy(
          (txt.stdout or ""):find(cur_year, 1, true) ~= nil,
          "\\today in live PDF must render current year (" .. cur_year .. "), got: " .. tostring(txt.stdout)
        )
        assert.eq(
          (txt.stdout or ""):find("1970", 1, true),
          nil,
          "\\today in live PDF must not be overwritten with 1970"
        )
      end

      local pdf_after = lua_assert(vim.uv.fs_stat(r3.live_pdf))
      local sync_after = lua_assert(vim.uv.fs_stat(r3.live_synctex))
      assert.eq(pdf_after.ino, pdf_before.ino, "byte-identical PDF must not be replaced via fs_rename")
      assert.truthy(sync_after.ino ~= sync_before.ino, "synctex.gz must still be swapped when source lines shift")
    end)
  end)

  it("populates empty main.tex in an empty folder from template, isolates root scan, and compiles immediately", function()
    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)

      -- Place template in parent_latex/ and open child parent_latex/hw1/main.tex to verify upward root scan isolation.
      local parent_latex = vim.fs.normalize(vim.fs.joinpath(tmp, "parent_latex"))
      local tpl_path = vim.fs.joinpath(parent_latex, "script_template.tex")
      write_lines(tpl_path, {
        "\\documentclass{article}",
        "\\begin{document}",
        "\\begin{center}Title\\end{center}",
        "\\section{Some section}",
        "",
        "\\end{document}",
      })

      local empty_proj = vim.fs.joinpath(parent_latex, "hw1")
      vim.fn.mkdir(empty_proj, "p")
      -- Simulate Neovim's own swapfile for main.tex already sitting in the directory.
      write_bytes(vim.fs.joinpath(empty_proj, ".main.tex.swp"), "swap")

      local main_tex = vim.fs.joinpath(empty_proj, "main.tex")

      nuxifier.setup({
        auto_start = true,
        preamble = { enabled = false },
        compiler = { bib_tool = "none", sync_pdf_to_root = false },
        viewer = { name = "none" },
        template = {
          enabled = true,
          path = tpl_path,
          filename = "main.tex",
          require_empty_dir = true,
        },
      })

      vim.cmd.edit(vim.fn.fnameescape(main_tex))
      local buf = vim.api.nvim_get_current_buf()
      table.insert(ctx.bufs, buf)
      vim.bo[buf].filetype = "tex"

      -- 1. Buffer populated in memory, modified = true, disk still untouched before :w.
      local buf_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      assert.eq(#buf_lines, 6, "empty main.tex should be populated with template lines")
      assert.eq(buf_lines[1], "\\documentclass{article}")
      assert.eq(buf_lines[4], "\\section{Some section}")
      assert.eq(vim.bo[buf].modified, true, "populated template buffer should be marked modified")
      assert.eq(vim.uv.fs_stat(main_tex), nil, "template population must not write main.tex to disk before :w")
      assert.eq(vim.api.nvim_win_get_cursor(0)[1], 5, "cursor should land on body line after \\section")

      -- 2. Project root must be hw1/main.tex, not parent_latex/script_template.tex.
      local proj = lua_assert(root.detect(buf, config.get()))
      assert.eq(proj.main_tex, main_tex)
      assert.eq(proj.root_dir, empty_proj)
      local ws = lua_assert(shadow.ensure(proj, config.get()))
      table.insert(ctx.workspaces, ws)

      -- 3. Initial live build runs immediately without waiting for TextChanged.
      wait_until(15000, function()
        local snap = compiler.get_state(proj.project_hash)
        return snap ~= nil and snap.run_count >= 1 and not snap.has_active_run and not snap.has_timer
      end, "automatic initial build for template-populated main.tex")
      local snap = compiler.get_state(proj.project_hash)
      assert.eq(snap.last_result.ok, true, "initial template build must produce valid PDF")
      assert.truthy(vim.uv.fs_stat(snap.last_result.live_pdf) ~= nil)

      -- 4. Folder containing another file must NOT apply template.
      local non_empty_dir = vim.fs.joinpath(parent_latex, "hw2")
      write_bytes(vim.fs.joinpath(non_empty_dir, "notes.txt"), "sibling")
      local main_with_sibling = vim.fs.joinpath(non_empty_dir, "main.tex")
      vim.cmd.edit(vim.fn.fnameescape(main_with_sibling))
      local buf2 = vim.api.nvim_get_current_buf()
      table.insert(ctx.bufs, buf2)
      vim.bo[buf2].filetype = "tex"
      local buf2_lines = vim.api.nvim_buf_get_lines(buf2, 0, -1, false)
      assert.eq(#buf2_lines, 1)
      assert.eq(buf2_lines[1], "", "template must not apply when folder contains other files")

      -- 5. Non-empty main.tex in an otherwise empty folder must NOT be overwritten.
      local existing_dir = vim.fs.joinpath(parent_latex, "hw3")
      local existing_main = vim.fs.joinpath(existing_dir, "main.tex")
      write_lines(existing_main, { "\\documentclass{report}", "\\begin{document}", "Custom", "\\end{document}" })
      vim.cmd.edit(vim.fn.fnameescape(existing_main))
      local buf3 = vim.api.nvim_get_current_buf()
      table.insert(ctx.bufs, buf3)
      vim.bo[buf3].filetype = "tex"
      assert.eq(vim.api.nvim_buf_get_lines(buf3, 0, 1, false)[1], "\\documentclass{report}")
    end)
  end)
end)
