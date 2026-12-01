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

local FIXTURE_DIR = vim.fs.normalize(vim.fs.joinpath(vim.fn.getcwd(), "tests", "fixtures", "sample_project"))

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
---@return string
local function read_bytes(path)
  local fd = lua_assert(io.open(path, "rb"))
  local data = fd:read("*a")
  fd:close()
  return data
end

---@param timeout_ms integer
---@param pred fun(): boolean
---@param msg string
local function wait_until(timeout_ms, pred, msg)
  local ok = vim.wait(timeout_ms, pred, 15)
  assert.truthy(ok, "timed out after " .. tostring(timeout_ms) .. " ms: " .. msg)
end

---@param bufnr integer
---@param mode string
---@param lhs string
---@return table | nil
local function get_buf_map(bufnr, mode, lhs)
  local info = vim.api.nvim_buf_call(bufnr, function()
    return vim.fn.maparg(lhs, mode, false, true)
  end)
  if type(info) ~= "table" or not info.lhs or info.lhs == "" then
    return nil
  end
  return info
end

---@param group_name string
---@return boolean exists
---@return table[] autocmds
local function inspect_augroup(group_name)
  local ok, list = pcall(vim.api.nvim_get_autocmds, { group = group_name })
  if not ok then
    return false, {}
  end
  return true, list
end

---@param fn fun(ctx: { bufs: integer[], tmp_dirs: string[], workspaces: NuxifierWorkspace[] })
local function with_clean_env(fn)
  local orig_vimtex = vim.g.loaded_vimtex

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

  vim.g.loaded_vimtex = orig_vimtex

  compiler.reset()
  preamble.reset()
  parser.clear_diagnostics()
  shortcuts.reset()
  synctex.reset()
  viewer.reset()
  config.reset()
  nuxifier.setup({})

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

---@param ctx { bufs: integer[], tmp_dirs: string[], workspaces: NuxifierWorkspace[] }
---@return string project_dir
---@return string main_tex
local function make_temp_project(ctx)
  local dir = vim.fn.tempname()
  copy_tree(FIXTURE_DIR, dir)
  table.insert(ctx.tmp_dirs, dir)
  return dir, vim.fs.joinpath(dir, "main.tex")
end

---@param ctx { bufs: integer[], tmp_dirs: string[], workspaces: NuxifierWorkspace[] }
---@param path string
---@return integer bufnr
local function open_file_buf(ctx, path)
  vim.cmd.edit(vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  table.insert(ctx.bufs, buf)
  return buf
end

describe("nuxifier Slice 7 lifecycle and autocmds", function()
  it("runs end-to-end start -> edit -> debounced pdflatex build -> stop cleanly", function()
    with_clean_env(function(ctx)
      local _, main_tex = make_temp_project(ctx)

      local open_calls = {}
      local is_running_calls = 0
      viewer.register("zathura", {
        is_available = function()
          return true
        end,
        open = function(pdf_path, opts)
          table.insert(open_calls, { pdf = pdf_path, opts = opts })
          return true
        end,
        is_running = function(_, cb)
          is_running_calls = is_running_calls + 1
          cb(false)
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
        compile_in_insert = false,
        debounce_ms = 60,
        preamble = { enabled = false },
        compiler = { bib_tool = "none", sync_pdf_to_root = false },
        viewer = { name = "zathura", auto_open = true },
        diagnostics = { update_in_insert = false },
      })

      local buf = open_file_buf(ctx, main_tex)
      local proj = lua_assert(root.detect(buf, config.get()))
      local ws = lua_assert(shadow.ensure(proj, config.get()))
      table.insert(ctx.workspaces, ws)

      vim.cmd("NuxifierStart")

      local st_start = nuxifier.status(buf)
      assert.eq(st_start.active, true, "status().active must be true after :NuxifierStart")
      assert.eq(st_start.state, "idle", "status().state should be idle immediately after start")

      local group_name = "nuxifier_live_" .. proj.project_hash
      local exists, acs = inspect_augroup(group_name)
      assert.truthy(exists, "project augroup should exist after :NuxifierStart")
      local events = {}
      for _, ac in ipairs(acs) do
        events[ac.event] = true
      end
      assert.truthy(events.TextChanged, "TextChanged autocmd must be attached")
      assert.falsy(events.TextChangedI, "TextChangedI must not attach when compile_in_insert = false")
      assert.truthy(events.BufWritePost, "BufWritePost autocmd must be attached")
      assert.truthy(events.BufUnload, "BufUnload autocmd must be attached")
      assert.truthy(events.VimLeavePre, "VimLeavePre autocmd must be attached")

      -- Edit buffer and trigger TextChanged to schedule debounced build.
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      local insert_idx = #lines
      for i, line in ipairs(lines) do
        if line:find("\\end{document}", 1, true) then
          insert_idx = i - 1
          break
        end
      end
      table.insert(lines, insert_idx + 1, "Lifecycle edit marker one.")
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })

      local st_debouncing = nuxifier.status(buf)
      assert.eq(st_debouncing.state, "debouncing", "editing live buffer should enter debouncing state")

      wait_until(20000, function()
        local snap = compiler.get_state(proj.project_hash)
        return snap ~= nil and snap.run_count >= 1 and not snap.has_active_run and not snap.has_timer
      end, "debounced pdflatex build to finish")

      local st_done = nuxifier.status(buf)
      assert.eq(st_done.state, "idle", "status().state must return to idle after successful build")
      assert.eq(st_done.active, true, "live session must remain active after build")

      local live_pdf = vim.fs.joinpath(ws.live_dir, "main.pdf")
      local pdf_stat = vim.uv.fs_stat(live_pdf)
      assert.truthy(pdf_stat ~= nil and pdf_stat.size > 1024, "live/main.pdf should be created and non-empty")
      local pdf_bytes = read_bytes(live_pdf)
      assert.match(pdf_bytes:sub(1, 5), "^%%PDF%-", "live/main.pdf must start with %PDF-")
      assert.match(pdf_bytes:sub(-64), "%%%%EOF", "live/main.pdf must end with %%EOF")

      -- Viewer auto-open should have fired exactly once on the first successful build.
      assert.eq(#open_calls, 1, "viewer auto-open should trigger once on first build")
      assert.eq(open_calls[1].pdf, live_pdf)

      -- Stop live mode and verify all autocmds and timers are removed.
      vim.cmd("NuxifierStop")

      local st_stopped = nuxifier.status(buf)
      assert.eq(st_stopped.active, false, "status().active must be false after :NuxifierStop")
      local exists_after, _ = inspect_augroup(group_name)
      assert.falsy(exists_after, "project augroup must be deleted after :NuxifierStop")

      local buf_acs = vim.api.nvim_get_autocmds({ buffer = buf })
      local nux_buf_acs = {}
      for _, ac in ipairs(buf_acs) do
        if type(ac.group_name) == "string" and vim.startswith(ac.group_name, "nuxifier") then
          table.insert(nux_buf_acs, ac)
        end
      end
      assert.eq(#nux_buf_acs, 0, "all buffer-local nuxifier autocmds must be removed on stop")
      assert.eq(
        #vim.api.nvim_get_autocmds({
          buffer = buf,
          event = { "TextChanged", "TextChangedI", "BufWritePost", "BufUnload" },
        }),
        0,
        "no lifecycle edit/save/unload autocmds may remain on buffer after stop"
      )

      local snap_after_stop = compiler.get_state(proj.project_hash)
      assert.truthy(snap_after_stop ~= nil)
      assert.eq(snap_after_stop.has_timer, false, "no debounce timer should remain after stop")
      assert.eq(snap_after_stop.has_active_run, false, "no active run should remain after stop")

      -- Subsequent edits must not trigger any build once stopped.
      local run_count_before = snap_after_stop.run_count
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      vim.wait(120, function()
        return false
      end, 20)
      local snap_final = compiler.get_state(proj.project_hash)
      assert.eq(snap_final.run_count, run_count_before, "edits after stop must not schedule builds")
      assert.eq(snap_final.has_timer, false)

      -- Restarting after stop should allow viewer auto-open check again (documented stop choice).
      assert.eq(is_running_calls, 1)
    end)
  end)

  it("triggers a full build on save when partial.full_build_on_save = true and leaks zero autocmds across toggles", function()
    with_clean_env(function(ctx)
      local proj_dir, main_tex = make_temp_project(ctx)

      nuxifier.setup({
        debounce_ms = 50,
        preamble = { enabled = false },
        partial = { enabled = true, full_build_on_save = true, granularity = "section" },
        compiler = { bib_tool = "none", sync_pdf_to_root = true },
        viewer = { name = "none" },
      })

      local buf = open_file_buf(ctx, main_tex)
      local proj = lua_assert(root.detect(buf, config.get()))
      local ws = lua_assert(shadow.ensure(proj, config.get()))
      table.insert(ctx.workspaces, ws)

      -- Baseline autocmd count before toggling.
      local baseline_autocmds = #vim.api.nvim_get_autocmds({})
      local group_name = "nuxifier_live_" .. proj.project_hash

      -- Repeated start/stop toggle leak check (5 full cycles = 10 toggles).
      for cycle = 1, 5 do
        vim.cmd("NuxifierToggle")
        assert.eq(nuxifier.status(buf).active, true, "cycle " .. cycle .. " should activate live mode")
        local exists_on, acs_on = inspect_augroup(group_name)
        assert.truthy(exists_on and #acs_on > 0, "project augroup should exist when active")

        vim.cmd("NuxifierToggle")
        assert.eq(nuxifier.status(buf).active, false, "cycle " .. cycle .. " should deactivate live mode")
        local exists_off, _ = inspect_augroup(group_name)
        assert.falsy(exists_off, "project augroup must be deleted after toggle off")
        assert.eq(#vim.api.nvim_get_autocmds({ buffer = buf }), 0, "no buffer autocmds may leak")
      end

      assert.eq(
        #vim.api.nvim_get_autocmds({}),
        baseline_autocmds,
        "global autocmd count must match baseline after repeated toggles"
      )

      -- Start live mode with cursor inside a \section so edit uses partial mode.
      vim.cmd("NuxifierStart")
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      local sec_line = nil
      for i, line in ipairs(lines) do
        if line:find("\\section{", 1, true) then
          sec_line = i
          break
        end
      end
      assert.truthy(sec_line ~= nil, "fixture main.tex should contain a \\section")
      vim.api.nvim_win_set_cursor(0, { sec_line + 1, 0 })

      lines[sec_line + 1] = (lines[sec_line + 1] or "") .. " % partial edit"
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })

      wait_until(20000, function()
        local snap = compiler.get_state(proj.project_hash)
        return snap ~= nil and snap.run_count >= 1 and not snap.has_active_run and not snap.has_timer
      end, "partial edit build to complete")

      local snap_partial = compiler.get_state(proj.project_hash)
      assert.eq(snap_partial.last_result.ok, true, "partial build should succeed")
      assert.eq(snap_partial.last_result.mode, "partial", "edit trigger should use partial mode")

      -- Save the buffer: BufWritePost must trigger a full build and sync main.pdf to root.
      local count_before_save = snap_partial.run_count
      vim.cmd("silent write")

      wait_until(20000, function()
        local snap = compiler.get_state(proj.project_hash)
        return snap ~= nil and snap.run_count > count_before_save and not snap.has_active_run and not snap.has_timer
      end, "save-triggered full build to complete")

      local snap_full = compiler.get_state(proj.project_hash)
      assert.eq(snap_full.last_result.ok, true, "save full build should succeed")
      assert.eq(snap_full.last_result.mode, "full", "BufWritePost must trigger a full build")

      local root_pdf = vim.fs.joinpath(proj_dir, "main.pdf")
      local root_stat = vim.uv.fs_stat(root_pdf)
      assert.truthy(root_stat ~= nil and root_stat.size > 1024, "full build on save should sync PDF to project root")

      vim.cmd("NuxifierStop")
      assert.eq(nuxifier.status(buf).active, false)
    end)
  end)

  it("supports TextChangedI when configured, cancels timers on stop/VimLeavePre, cleans up on BufUnload, and auto-starts on FileType", function()
    with_clean_env(function(ctx)
      local _, main_tex = make_temp_project(ctx)

      -- 1. TextChangedI attached when compile_in_insert = true (decoupled from diagnostics.update_in_insert); stop cancels pending timer.
      nuxifier.setup({
        compile_in_insert = true,
        debounce_ms = 5000,
        diagnostics = { update_in_insert = false },
        viewer = { name = "none" },
      })

      local buf = open_file_buf(ctx, main_tex)
      local proj = lua_assert(root.detect(buf, config.get()))
      local group_name = "nuxifier_live_" .. proj.project_hash

      nuxifier.start(buf)
      local exists, acs = inspect_augroup(group_name)
      assert.truthy(exists)
      local has_tci = false
      for _, ac in ipairs(acs) do
        if ac.event == "TextChangedI" then
          has_tci = true
          break
        end
      end
      assert.truthy(has_tci, "TextChangedI must attach when compile_in_insert = true")

      vim.api.nvim_exec_autocmds("TextChangedI", { buffer = buf })
      local snap_pending = compiler.get_state(proj.project_hash)
      assert.truthy(snap_pending ~= nil and snap_pending.has_timer == true, "TextChangedI should arm debounce timer")
      assert.eq(nuxifier.status(buf).state, "debouncing")

      nuxifier.stop(buf)
      local snap_cancelled = compiler.get_state(proj.project_hash)
      assert.eq(snap_cancelled.has_timer, false, "stop() must clear pending debounce timer")
      assert.eq(snap_cancelled.pending_req, nil, "stop() must clear pending request")
      assert.eq(nuxifier.status(buf).state, "idle")
      assert.eq(nuxifier.status(buf).active, false)

      -- 2. VimLeavePre cancels timers and tears down project augroup.
      nuxifier.start(buf)
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      assert.eq(compiler.get_state(proj.project_hash).has_timer, true)

      vim.api.nvim_exec_autocmds("VimLeavePre", {})
      assert.eq(compiler.get_state(proj.project_hash).has_timer, false, "VimLeavePre must clear timers")
      assert.eq(nuxifier.status(buf).active, false, "VimLeavePre must stop live session")
      local exists_after_leave, _ = inspect_augroup(group_name)
      assert.falsy(exists_after_leave, "VimLeavePre must remove project augroup")

      -- 3. BufUnload stops project automatically when last buffer closes.
      nuxifier.start(buf)
      assert.eq(nuxifier.status(buf).active, true)
      vim.api.nvim_buf_delete(buf, { force = true })
      local exists_after_unload, _ = inspect_augroup(group_name)
      assert.falsy(exists_after_unload, "BufUnload on last buffer must clean up project augroup")

      -- 4. Lazy FileType bootstrap starts live mode when auto_start = true.
      nuxifier.setup({
        auto_start = true,
        debounce_ms = 5000,
        viewer = { name = "none" },
      })
      local buf2 = open_file_buf(ctx, main_tex)
      vim.bo[buf2].filetype = "tex"

      assert.eq(nuxifier.status(buf2).active, true, "auto_start = true should start live mode on FileType tex")
      nuxifier.stop(buf2)
      assert.eq(nuxifier.status(buf2).active, false)
    end)
  end)
end)

describe("nuxifier Slice 7 Texifier shortcuts and VimTeX coexistence", function()
  it("binds nothing when shortcuts.enabled = false and attaches/detaches cleanly when enabled", function()
    with_clean_env(function(ctx)
      local _, main_tex = make_temp_project(ctx)
      local buf = open_file_buf(ctx, main_tex)

      local disabled_cfg = nuxifier.setup({ shortcuts = { enabled = false } })
      local attached_disabled = shortcuts.attach(buf, disabled_cfg)
      assert.eq(attached_disabled, false, "attach must return false when shortcuts.enabled = false")
      assert.eq(#vim.api.nvim_buf_get_keymap(buf, "n"), 0, "no normal mappings when disabled")
      assert.eq(#vim.api.nvim_buf_get_keymap(buf, "x"), 0, "no visual mappings when disabled")
      assert.eq(#vim.api.nvim_buf_get_keymap(buf, "i"), 0, "no insert mappings when disabled")

      -- Enable shortcuts without insert_math first.
      local enabled_cfg = nuxifier.setup({
        shortcuts = { enabled = true, insert_math = false },
      })
      local attached_enabled = shortcuts.attach(buf, enabled_cfg)
      assert.eq(attached_enabled, true, "attach must return true when shortcuts.enabled = true")

      assert.truthy(get_buf_map(buf, "n", "<localleader>nt") ~= nil, "toggle shortcut should attach")
      assert.truthy(get_buf_map(buf, "n", "<localleader>nb") ~= nil, "full_build shortcut should attach")
      assert.truthy(get_buf_map(buf, "n", "<localleader>np") ~= nil, "rebuild_preamble shortcut should attach")
      assert.truthy(get_buf_map(buf, "n", "<localleader>ns") ~= nil, "toggle_partial shortcut should attach")
      assert.truthy(get_buf_map(buf, "n", "<localleader>nv") ~= nil, "forward_sync shortcut should attach")
      assert.truthy(get_buf_map(buf, "n", "<localleader>no") ~= nil, "outline shortcut should attach")
      assert.truthy(get_buf_map(buf, "n", "<localleader>nl") ~= nil, "log shortcut should attach")
      assert.truthy(get_buf_map(buf, "n", "<localleader>ne") ~= nil, "close_env shortcut should attach")
      assert.truthy(get_buf_map(buf, "x", "<localleader>nfb") ~= nil, "wrap_bold shortcut should attach")
      assert.truthy(get_buf_map(buf, "x", "<localleader>nfi") ~= nil, "wrap_italic shortcut should attach")
      assert.truthy(get_buf_map(buf, "x", "<localleader>nfm") ~= nil, "wrap_math shortcut should attach")
      assert.eq(get_buf_map(buf, "i", "<M-f>"), nil, "insert_math mappings must stay off when insert_math = false")

      -- Enable insert_math and verify Texifier insert math helpers attach.
      local math_cfg = nuxifier.setup({
        shortcuts = { enabled = true, insert_math = true },
      })
      shortcuts.attach(buf, math_cfg)
      local frac_map = get_buf_map(buf, "i", "<M-f>")
      assert.truthy(frac_map ~= nil, "<M-f> insert_frac should attach when insert_math = true")
      assert.eq(frac_map.rhs, "\\frac{}{}<Left><Left><Left>")
      assert.truthy(get_buf_map(buf, "i", "<M-b>") ~= nil, "<M-b> insert_bold should attach")
      assert.truthy(get_buf_map(buf, "i", "<M-i>") ~= nil, "<M-i> insert_italic should attach")
      assert.truthy(get_buf_map(buf, "i", "<M-m>") ~= nil, "<M-m> insert_inline_math should attach")
      assert.truthy(get_buf_map(buf, "i", "<M-]>") ~= nil, "<M-]> insert_close_env should attach")

      local defs = shortcuts.default_mappings()
      assert.eq(type(defs), "table")
      assert.truthy(defs.toggle ~= nil and defs.insert_frac ~= nil and defs.close_env ~= nil)

      -- Detach must remove all nuxifier mappings cleanly.
      shortcuts.detach(buf)
      assert.eq(#shortcuts.get_attached(buf), 0)
      assert.eq(get_buf_map(buf, "n", "<localleader>nt"), nil)
      assert.eq(get_buf_map(buf, "x", "<localleader>nfb"), nil)
      assert.eq(get_buf_map(buf, "i", "<M-f>"), nil)
    end)
  end)

  it("respects VimTeX and user mappings by default, permits override when configured, and detaches only nuxifier mappings", function()
    with_clean_env(function(ctx)
      local _, main_tex = make_temp_project(ctx)
      local buf = open_file_buf(ctx, main_tex)

      vim.g.loaded_vimtex = 1
      assert.eq(shortcuts.is_vimtex_loaded(), true, "is_vimtex_loaded must reflect vim.g.loaded_vimtex")

      -- Define a mock VimTeX mapping on <localleader>nt and a custom user mapping on <localleader>nb.
      vim.keymap.set("n", "<localleader>nt", "<Plug>(vimtex-mock-toggle)", {
        buffer = buf,
        desc = "Mock VimTeX toggle",
      })
      vim.keymap.set("n", "<localleader>nb", ":echo 'user-build'<CR>", {
        buffer = buf,
        desc = "User custom build",
      })

      -- 1. Attach with respect_vimtex = true, override_vimtex_keymaps = false.
      local safe_cfg = nuxifier.setup({
        shortcuts = { enabled = true, insert_math = false },
        coexistence = { respect_vimtex = true, override_vimtex_keymaps = false },
      })
      local attached = shortcuts.attach(buf, safe_cfg)
      assert.eq(attached, true, "non-colliding shortcuts should still attach")

      local nt_preserved = get_buf_map(buf, "n", "<localleader>nt")
      assert.truthy(nt_preserved ~= nil)
      assert.eq(nt_preserved.rhs, "<Plug>(vimtex-mock-toggle)", "existing VimTeX mapping must stay intact")
      assert.eq(nt_preserved.desc, "Mock VimTeX toggle")

      local nb_preserved = get_buf_map(buf, "n", "<localleader>nb")
      assert.truthy(nb_preserved ~= nil)
      assert.eq(nb_preserved.rhs, ":echo 'user-build'<CR>", "existing user mapping must stay intact")

      local no_nux = get_buf_map(buf, "n", "<localleader>no")
      assert.truthy(no_nux ~= nil and no_nux.desc == "Nuxifier: Document outline", "non-colliding outline should attach")

      -- Detach must remove ONLY nuxifier mappings, leaving VimTeX and user mappings untouched.
      shortcuts.detach(buf)
      assert.eq(get_buf_map(buf, "n", "<localleader>no"), nil, "nuxifier outline mapping must be detached")
      assert.eq(get_buf_map(buf, "n", "<localleader>nl"), nil, "nuxifier log mapping must be detached")

      local nt_after_detach = get_buf_map(buf, "n", "<localleader>nt")
      assert.truthy(nt_after_detach ~= nil, "VimTeX mapping must survive shortcuts.detach()")
      assert.eq(nt_after_detach.rhs, "<Plug>(vimtex-mock-toggle)")

      local nb_after_detach = get_buf_map(buf, "n", "<localleader>nb")
      assert.truthy(nb_after_detach ~= nil, "user mapping must survive shortcuts.detach()")
      assert.eq(nb_after_detach.rhs, ":echo 'user-build'<CR>")

      -- 2. Re-test with override_vimtex_keymaps = true: colliding mapping must be replaced.
      local override_cfg = nuxifier.setup({
        shortcuts = { enabled = true, insert_math = false },
        coexistence = { respect_vimtex = true, override_vimtex_keymaps = true },
      })
      shortcuts.attach(buf, override_cfg)

      local nt_overridden = get_buf_map(buf, "n", "<localleader>nt")
      assert.truthy(nt_overridden ~= nil)
      assert.eq(nt_overridden.desc, "Nuxifier: Toggle live compilation", "override_vimtex_keymaps = true must replace colliding mapping")
      assert.eq(type(nt_overridden.callback), "function")

      -- If a user manually overwrites one of nuxifier's mappings later, detach must leave it intact.
      vim.keymap.set("n", "<localleader>no", ":echo 'user-outline'<CR>", {
        buffer = buf,
        desc = "User outline override",
      })

      shortcuts.detach(buf)
      assert.eq(get_buf_map(buf, "n", "<localleader>nt"), nil, "overridden nuxifier mapping should be detached")
      local user_outline = get_buf_map(buf, "n", "<localleader>no")
      assert.truthy(user_outline ~= nil and user_outline.desc == "User outline override", "later user override must not be deleted by detach")
    end)
  end)

  it("provides working Texifier environment-closing and range-wrapping helpers", function()
    with_clean_env(function(ctx)
      local buf = vim.api.nvim_create_buf(false, true)
      table.insert(ctx.bufs, buf)
      vim.api.nvim_set_current_buf(buf)

      vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
        "\\begin{document}",
        "  % \\begin{commented}",
        "  \\begin{align}",
        "    a = b \\begin{matrix} 1 \\end{matrix}",
        "    c = d",
      })
      vim.api.nvim_win_set_cursor(0, { 5, 0 })

      local env = shortcuts.find_unclosed_env(vim.api.nvim_buf_get_lines(buf, 0, -1, false), 5)
      assert.eq(env, "align", "find_unclosed_env should ignore comments and closed inner envs")

      local closed = shortcuts.close_environment(buf)
      assert.eq(closed, "align")
      local after_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      assert.eq(after_lines[6], "  \\end{align}", "close_environment should match opening indentation")

      -- Wrap a substring in \textbf{...} and inline math $...$.
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "hello world x+1" })
      assert.eq(shortcuts.wrap_range(buf, 0, 6, 0, 11, "\\textbf{", "}"), true)
      assert.eq(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1], "hello \\textbf{world} x+1")

      assert.eq(shortcuts.wrap_range(buf, 0, 21, 0, 24, "$", "$"), true)
      assert.eq(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1], "hello \\textbf{world} $x+1$")
    end)
  end)
end)
