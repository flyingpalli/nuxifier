local lua_assert = assert
local t = _G.nuxifier_test
local describe, it, assert = t.describe, t.it, t.assert

local nuxifier = require("nuxifier")
local compiler = require("nuxifier.compiler")
local config = require("nuxifier.config")
local parser = require("nuxifier.parser")
local preamble = require("nuxifier.preamble")
local shadow = require("nuxifier.shadow")
local synctex = require("nuxifier.synctex")
local viewer = require("nuxifier.viewer")
local zathura = require("nuxifier.viewer.zathura")

local FIXTURE_DIR = vim.fs.normalize(vim.fs.joinpath(vim.fn.getcwd(), "tests", "fixtures", "sample_project"))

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
---@return string[]
local function read_lines(path)
  local fd = lua_assert(io.open(path, "rb"))
  local data = fd:read("*a")
  fd:close()
  if data == "" then
    return {}
  end
  local lines = vim.split(data:gsub("\n$", ""), "\n", { plain = true })
  for i, line in ipairs(lines) do
    if line:sub(-1) == "\r" then
      lines[i] = line:sub(1, -2)
    end
  end
  return lines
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

---@param opts { env?: table<string, string | false>, executable?: table<string, integer>, system?: fun(cmd: string[], sopts?: table, on_exit?: fun(res: table)): table }
---@param fn fun()
local function with_mocks(opts, fn)
  local orig_env = {}
  if opts.env then
    for k, v in pairs(opts.env) do
      orig_env[k] = vim.env[k]
      if v == false then
        vim.env[k] = nil
      else
        vim.env[k] = v
      end
    end
  end

  local orig_executable = vim.fn.executable
  if opts.executable then
    vim.fn.executable = function(bin)
      if opts.executable[bin] ~= nil then
        return opts.executable[bin]
      end
      return orig_executable(bin)
    end
  end

  local orig_system = vim.system
  if opts.system then
    vim.system = opts.system
  end

  local ok, err = pcall(fn)

  vim.system = orig_system
  vim.fn.executable = orig_executable
  if opts.env then
    for k, v in pairs(orig_env) do
      vim.env[k] = v
    end
  end

  if not ok then
    error(err, 0)
  end
end

describe("Slice 6: SyncTeX translation and viewer adapter", function()
  it("round-trips full shadowed, full unshadowed, and partial locations including negative offsets and bounds checks", function()
    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)
      local root_dir = vim.fs.normalize(vim.fs.joinpath(tmp, "proj"))
      local base_dir = vim.fs.normalize(vim.fs.joinpath(tmp, "shadow", "abcd1234"))
      local src_dir = vim.fs.joinpath(base_dir, "src")
      local live_dir = vim.fs.joinpath(base_dir, "live")

      local real_main = vim.fs.joinpath(root_dir, "main.tex")
      local real_sub = vim.fs.joinpath(root_dir, "sections", "analysis.tex")
      local shadow_sub = vim.fs.joinpath(src_dir, "sections", "analysis.tex")
      local synth_file = vim.fs.joinpath(src_dir, "partial_main.tex")
      local live_pdf = vim.fs.joinpath(live_dir, "main.pdf")

      ---@type NuxifierWorkspace
      local ws = {
        project_hash = "abcd1234",
        root_dir = root_dir,
        base_dir = base_dir,
        src_dir = src_dir,
        build_dir = vim.fs.joinpath(base_dir, "build"),
        fmt_dir = vim.fs.joinpath(base_dir, "fmt"),
        live_dir = live_dir,
        using_shm = false,
        shadowed_files = {
          [real_sub] = shadow_sub,
        },
      }

      ---@type NuxifierSyncMeta
      local full_meta = {
        mode = "full",
        live_pdf = live_pdf,
        line_offset = 0,
        source_override = nil,
        synthetic_file = nil,
      }

      -- 1. Full shadowed file round-trip.
      local real_loc = { file = real_sub, line = 18, col = 5 }
      local shadow_loc, err1 = synctex.to_shadow_location(ws, real_loc, full_meta)
      assert.eq(err1, nil)
      assert.eq(shadow_loc, { file = shadow_sub, line = 18, col = 5 })

      local back_loc = synctex.to_real_location(ws, shadow_loc, full_meta)
      assert.eq(back_loc, real_loc)

      -- Handle SyncTeX /./ segments in shadow path as well.
      local dot_shadow = { file = src_dir .. "/./sections/analysis.tex", line = 18, col = 5 }
      assert.eq(synctex.to_real_location(ws, dot_shadow, full_meta), real_loc)

      -- 2. Full unshadowed file round-trip.
      local unshadowed_loc = { file = real_main, line = 42, col = 3 }
      local mapped_unshadowed, err2 = synctex.to_shadow_location(ws, unshadowed_loc, full_meta)
      assert.eq(err2, nil)
      assert.eq(mapped_unshadowed, unshadowed_loc)
      assert.eq(synctex.to_real_location(ws, mapped_unshadowed, full_meta), unshadowed_loc)

      -- 3. Partial build with positive line_offset.
      ---@type NuxifierSyncMeta
      local partial_pos = {
        mode = "partial",
        live_pdf = live_pdf,
        line_offset = 20,
        source_override = real_sub,
        synthetic_file = synth_file,
      }
      local p_real = { file = real_sub, line = 7, col = 9 }
      local p_shadow, err3 = synctex.to_shadow_location(ws, p_real, partial_pos)
      assert.eq(err3, nil)
      assert.eq(p_shadow, { file = synth_file, line = 27, col = 9 })
      assert.eq(synctex.to_real_location(ws, p_shadow, partial_pos), p_real)

      -- Inverse search clamps to line 1 when partial line < line_offset.
      local clamped = synctex.to_real_location(ws, { file = synth_file, line = 5, col = 2 }, partial_pos)
      assert.eq(clamped, { file = real_sub, line = 1, col = 2 })

      -- 4. Partial build with negative line_offset (e.g. deep section in a large file).
      ---@type NuxifierSyncMeta
      local partial_neg = {
        mode = "partial",
        live_pdf = live_pdf,
        line_offset = -60,
        source_override = real_sub,
        synthetic_file = synth_file,
      }
      local deep_real = { file = real_sub, line = 85, col = 4 }
      local deep_shadow, err4 = synctex.to_shadow_location(ws, deep_real, partial_neg)
      assert.eq(err4, nil)
      assert.eq(deep_shadow, { file = synth_file, line = 25, col = 4 })
      assert.eq(synctex.to_real_location(ws, deep_shadow, partial_neg), deep_real)

      -- Out-of-scope partial forward search with negative offset (maps to <= 0).
      local oob_neg, err_oob_neg = synctex.to_shadow_location(ws, { file = real_sub, line = 60, col = 1 }, partial_neg)
      assert.eq(oob_neg, nil, "mapped line 0 must be rejected as out of scope")
      assert.match(err_oob_neg, "outside partial build scope")

      local oob_neg2, err_oob_neg2 = synctex.to_shadow_location(ws, { file = real_sub, line = 12, col = 1 }, partial_neg)
      assert.eq(oob_neg2, nil, "negative mapped line must be rejected as out of scope")
      assert.match(err_oob_neg2, "outside partial build scope")

      -- 5. On-disk partial_main.tex body bounds check.
      write_lines(synth_file, {
        "\\documentclass{article}", -- line 1
        "\\nofiles", -- line 2
        "\\begin{document}", -- line 3 (doc_start)
        "\\section{Demo}", -- line 4 (real line 104 with offset -100)
        "Body text.", -- line 5 (real line 105)
        "\\end{document}", -- line 6 (doc_end)
      })
      ---@type NuxifierSyncMeta
      local partial_disk = {
        mode = "partial",
        live_pdf = live_pdf,
        line_offset = -100,
        source_override = real_sub,
        synthetic_file = synth_file,
      }

      local ok_in_body, err_in = synctex.to_shadow_location(ws, { file = real_sub, line = 104, col = 2 }, partial_disk)
      assert.eq(err_in, nil)
      assert.eq(ok_in_body, { file = synth_file, line = 4, col = 2 })
      assert.eq(synctex.to_real_location(ws, ok_in_body, partial_disk), { file = real_sub, line = 104, col = 2 })

      -- Line mapping into preamble of partial_main.tex (line 2 <= doc_start 3) is out of scope.
      local before_body, err_before = synctex.to_shadow_location(ws, { file = real_sub, line = 102, col = 1 }, partial_disk)
      assert.eq(before_body, nil)
      assert.match(err_before, "outside partial build slice body")

      -- Line mapping past \end{document} (line 6 >= doc_end 6) is out of scope.
      local after_body, err_after = synctex.to_shadow_location(ws, { file = real_sub, line = 106, col = 1 }, partial_disk)
      assert.eq(after_body, nil)
      assert.match(err_after, "outside partial build slice body")

      -- Line exceeding synthetic file total line count is out of scope.
      local past_eof, err_eof = synctex.to_shadow_location(ws, { file = real_sub, line = 150, col = 1 }, partial_disk)
      assert.eq(past_eof, nil)
      assert.match(err_eof, "exceeds")
    end)
  end)

  it("generates shell-safe editor_command with spaces and quotes, and returns nil without servername", function()
    -- Empty servername returns nil cleanly.
    assert.eq(synctex.editor_command(""), nil, "empty explicit servername should return nil")

    -- In headless test runs vim.v.servername is usually empty; verify default behavior matches v:servername.
    local default_cmd = synctex.editor_command()
    if vim.v.servername == "" then
      assert.eq(default_cmd, nil, "missing v:servername should return nil")
    else
      assert.truthy(type(default_cmd) == "string" and default_cmd ~= "")
    end

    -- Servername containing spaces.
    local spaced = "/tmp/my nvim dir/socket file.sock"
    local cmd = synctex.editor_command(spaced)
    assert.truthy(type(cmd) == "string", "editor_command should return a command string")
    assert.match(cmd, "^nvim %-%-server ")
    assert.match(cmd, "%-%-remote%-lua ")
    assert.match(cmd, "require%('nuxifier%.synctex'%)%.inverse_search")
    assert.match(cmd, "%%{input}")
    assert.match(cmd, "%%{line}")
    assert.match(cmd, "%%{column}")

    -- Verify POSIX shell parses the quoted servername as a single intact token.
    local substituted = cmd
      :gsub("%%{input}", "/tmp/my tex dir/main.tex")
      :gsub("%%{line}", "42")
      :gsub("%%{column}", "7")
    local parsed = vim
      .system({ "sh", "-c", 'set -- ' .. substituted .. '; printf "%s\\n" "$#"; printf "%s\\n" "$1" "$2" "$3" "$4" "$5"' }, {
        text = true,
      })
      :wait(5000)
    assert.eq(parsed.code, 0, "sh tokenization failed: " .. tostring(parsed.stderr))
    local tokens = vim.split(parsed.stdout:gsub("\n$", ""), "\n", { plain = true })
    assert.eq(tokens[1], "5", "command must split into exactly 5 argv tokens")
    assert.eq(tokens[2], "nvim")
    assert.eq(tokens[3], "--server")
    assert.eq(tokens[4], spaced, "spaced servername must survive shell quoting intact")
    assert.eq(tokens[5], "--remote-lua")
    assert.eq(tokens[6], "require('nuxifier.synctex').inverse_search([====[/tmp/my tex dir/main.tex]====], 42, 7)")

    -- Verify paths containing `]]` remain valid Lua expressions after placeholder substitution.
    local bracket_lua = tokens[6]:gsub("/tmp/my tex dir/main.tex", "/tmp/notes[[v1]]/main.tex", 1)
    local loaded_fn, load_err = load(bracket_lua)
    assert.truthy(loaded_fn ~= nil, "substituted inverse_search Lua chunk must parse cleanly: " .. tostring(load_err))

    -- Servername containing a single quote.
    local quoted_srv = "/tmp/user's nvim/nvim.sock"
    local cmd_q = synctex.editor_command(quoted_srv)
    assert.truthy(type(cmd_q) == "string")
    local parsed_q = vim
      .system({ "sh", "-c", 'set -- ' .. cmd_q .. '; printf "%s" "$3"' }, { text = true })
      :wait(5000)
    assert.eq(parsed_q.code, 0)
    assert.eq(parsed_q.stdout, quoted_srv, "single quote in servername must survive shell quoting intact")
  end)

  it("navigates to the translated real file, window, and cursor position on inverse_search", function()
    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)
      local root_dir = vim.fs.normalize(vim.fs.joinpath(tmp, "proj"))
      local base_dir = vim.fs.normalize(vim.fs.joinpath(tmp, "shadow", "hash99"))
      local src_dir = vim.fs.joinpath(base_dir, "src")

      local real_main = vim.fs.joinpath(root_dir, "main.tex")
      local real_sub = vim.fs.joinpath(root_dir, "sections", "analysis.tex")
      local shadow_sub = vim.fs.joinpath(src_dir, "sections", "analysis.tex")
      local synth_file = vim.fs.joinpath(src_dir, "partial_main.tex")

      write_lines(real_main, {
        "\\documentclass{article}",
        "\\begin{document}",
        "Main line three.",
        "\\input{sections/analysis}",
        "\\end{document}",
      })
      write_lines(real_sub, {
        "\\section{Analysis}",
        "Line two of analysis.",
        "Line three has some text here.",
        "Line four target content.",
        "Line five ending.",
      })

      ---@type NuxifierWorkspace
      local ws = {
        project_hash = "hash99",
        root_dir = root_dir,
        base_dir = base_dir,
        src_dir = src_dir,
        build_dir = vim.fs.joinpath(base_dir, "build"),
        fmt_dir = vim.fs.joinpath(base_dir, "fmt"),
        live_dir = vim.fs.joinpath(base_dir, "live"),
        using_shm = false,
        shadowed_files = {
          [real_sub] = shadow_sub,
        },
      }

      -- Open two split windows: main.tex in window 2 (active) and analysis.tex in window 1.
      vim.cmd.edit(vim.fn.fnameescape(real_sub))
      local sub_buf = vim.api.nvim_get_current_buf()
      local sub_win = vim.api.nvim_get_current_win()
      table.insert(ctx.bufs, sub_buf)
      vim.api.nvim_win_set_cursor(sub_win, { 1, 0 })

      vim.cmd("vsplit " .. vim.fn.fnameescape(real_main))
      local main_buf = vim.api.nvim_get_current_buf()
      local main_win = vim.api.nvim_get_current_win()
      table.insert(ctx.bufs, main_buf)
      assert.truthy(main_win ~= sub_win)

      -- 1. Full shadowed inverse search focuses the open window for analysis.tex and jumps cursor.
      synctex.register_context(ws, {
        mode = "full",
        live_pdf = vim.fs.joinpath(ws.live_dir, "main.pdf"),
        line_offset = 0,
        source_override = nil,
        synthetic_file = nil,
      })

      local ok1, err1 = synctex.inverse_search(shadow_sub, 3, 6)
      assert.eq(ok1, true, "inverse_search failed: " .. tostring(err1))
      assert.eq(vim.api.nvim_get_current_win(), sub_win, "should focus existing window showing real file")
      assert.eq(vim.fs.normalize(vim.api.nvim_buf_get_name(0)), real_sub)
      assert.eq(vim.api.nvim_win_get_cursor(0), { 3, 5 }, "cursor should move to line 3, 0-indexed col 5")

      -- 2. Partial synthetic file inverse search with positive line_offset.
      vim.api.nvim_set_current_win(main_win)
      synctex.register_context(ws, {
        mode = "partial",
        live_pdf = vim.fs.joinpath(ws.live_dir, "main.pdf"),
        line_offset = 10,
        source_override = real_sub,
        synthetic_file = synth_file,
      })

      local ok2, err2 = synctex.inverse_search(synth_file, 14, 1)
      assert.eq(ok2, true, "partial inverse_search failed: " .. tostring(err2))
      assert.eq(vim.api.nvim_get_current_win(), sub_win)
      assert.eq(vim.api.nvim_win_get_cursor(0), { 4, 0 }, "line 14 - offset 10 must jump to real line 4")

      -- 3. Partial synthetic file inverse search with negative line_offset and negative SyncTeX column (-1).
      synctex.register_context(ws, {
        mode = "partial",
        live_pdf = vim.fs.joinpath(ws.live_dir, "main.pdf"),
        line_offset = -2,
        source_override = real_sub,
        synthetic_file = synth_file,
      })
      local ok3, err3 = synctex.inverse_search(synth_file, 3, -1)
      assert.eq(ok3, true, "negative-offset inverse_search failed: " .. tostring(err3))
      assert.eq(vim.api.nvim_win_get_cursor(0), { 5, 0 }, "line 3 - (-2) must jump to real line 5, col 0")

      -- 4. Missing target file returns false cleanly without throwing.
      local ok4, err4 = synctex.inverse_search(vim.fs.joinpath(root_dir, "does_not_exist.tex"), 1, 1)
      assert.eq(ok4, false)
      assert.match(err4, "file not found")
    end)
  end)

  it("supports viewer registry defaults, none mode, and custom adapter registration", function()
    with_clean_env(function()
      -- Built-in zathura adapter.
      local z, z_err = viewer.get("zathura")
      assert.eq(z_err, nil)
      assert.truthy(z ~= nil and z.name == "zathura")

      -- Built-in none no-op adapter.
      local none_adapter, n_err = viewer.get("none")
      assert.eq(n_err, nil)
      assert.truthy(none_adapter ~= nil and none_adapter.name == "none")
      assert.eq((none_adapter.is_available()), true)
      assert.eq((none_adapter.open("/tmp/test.pdf", {})), true)
      assert.eq((none_adapter.reload("/tmp/test.pdf")), true)
      assert.eq((none_adapter.forward_sync("/tmp/test.pdf", "/tmp/a.tex", 1, 1)), true)
      assert.eq((none_adapter.close("/tmp/test.pdf")), true)
      local running_res = nil
      none_adapter.is_running("/tmp/test.pdf", function(running)
        running_res = running
      end)
      assert.eq(running_res, false)

      -- Respects config.viewer.name when name is omitted.
      nuxifier.setup({ viewer = { name = "none" } })
      local from_cfg = viewer.get()
      assert.truthy(from_cfg ~= nil and from_cfg.name == "none")

      -- Unknown adapter returns nil + error.
      local missing, m_err = viewer.get("unknown_pdf_viewer")
      assert.eq(missing, nil)
      assert.match(m_err, "unknown PDF viewer adapter")

      -- Custom backend registration.
      local calls = {}
      ---@type NuxifierViewerAdapter
      local custom = {
        name = "sioyek",
        is_available = function()
          return true, nil
        end,
        open = function(pdf, opts)
          table.insert(calls, { fn = "open", pdf = pdf, opts = opts })
          return true, nil
        end,
        is_running = function(_pdf, on_result)
          on_result(false)
        end,
        reload = function(pdf)
          table.insert(calls, { fn = "reload", pdf = pdf })
          return true, nil
        end,
        forward_sync = function(pdf, tex, line, col)
          table.insert(calls, { fn = "forward_sync", pdf = pdf, tex = tex, line = line, col = col })
          return true, nil
        end,
        close = function(pdf)
          table.insert(calls, { fn = "close", pdf = pdf })
          return true, nil
        end,
      }

      viewer.register("sioyek", custom)
      assert.eq(viewer.is_registered("sioyek"), true)
      local got, g_err = viewer.get("sioyek")
      assert.eq(g_err, nil)
      assert.eq(got, custom)
      assert.truthy(vim.tbl_contains(viewer.list(), "sioyek"))

      -- config.setup() must accept a registered custom viewer name and reject unknown ones.
      local custom_cfg = config.setup({ viewer = { name = "sioyek" } })
      assert.eq(custom_cfg.viewer.name, "sioyek")
      assert.errors(function()
        config.setup({ viewer = { name = "unregistered_viewer" } })
      end, "viewer%.name")
      config.setup({})

      got.open("/tmp/doc.pdf", { focus = false })
      assert.eq(#calls, 1)
      assert.eq(calls[1].fn, "open")

      -- Rejects incomplete custom adapters.
      assert.errors(function()
        ---@diagnostic disable-next-line: assign-type-mismatch
        viewer.register("broken", { name = "broken" })
      end, "missing method")

      viewer.unregister("sioyek")
      assert.eq(viewer.is_registered("sioyek"), false)
    end)
  end)

  it("constructs exact Zathura launch, D-Bus, and forward-sync commands and degrades cleanly without display/D-Bus", function()
    with_clean_env(function()
      -- 1. D-Bus tool detection with mocked executable checks.
      with_mocks({ executable = { gdbus = 1, ["dbus-send"] = 1 } }, function()
        assert.eq(zathura.detect_dbus_tool("auto"), "gdbus")
        assert.eq(zathura.detect_dbus_tool("gdbus"), "gdbus")
        assert.eq(zathura.detect_dbus_tool("dbus-send"), "dbus-send")
      end)
      with_mocks({ executable = { gdbus = 0, ["dbus-send"] = 1 } }, function()
        assert.eq(zathura.detect_dbus_tool("auto"), "dbus-send")
        assert.eq(zathura.detect_dbus_tool("gdbus"), nil)
        assert.eq(zathura.detect_dbus_tool("dbus-send"), "dbus-send")
      end)
      with_mocks({ executable = { gdbus = 0, ["dbus-send"] = 0 } }, function()
        assert.eq(zathura.detect_dbus_tool("auto"), nil)
      end)

      -- 2. Command construction via mocked vim.system (with fake DISPLAY and DBUS_SESSION_BUS_ADDRESS).
      local recorded = {}
      local function make_mock_system(handler)
        return function(cmd, sopts, on_exit)
          table.insert(recorded, { cmd = vim.deepcopy(cmd), opts = sopts })
          local res = handler(cmd) or { code = 0, stdout = "", stderr = "" }
          if type(on_exit) == "function" then
            on_exit(res)
          end
          return {
            pid = 99999,
            wait = function()
              return res
            end,
            kill = function() end,
          }
        end
      end

      nuxifier.setup({
        viewer = {
          name = "zathura",
          zathura = {
            extra_args = { "--mode", "normal" },
            dbus_tool = "gdbus",
          },
        },
      })

      local pdf_path = "/dev/shm/nuxifier-nvim/hash1/live/main.pdf"
      local tex_path = "/dev/shm/nuxifier-nvim/hash1/src/sections/analysis.tex"
      local editor_cmd = synctex.editor_command("/tmp/nvim test/sock")

      with_mocks({
        env = {
          DISPLAY = ":0",
          WAYLAND_DISPLAY = false,
          DBUS_SESSION_BUS_ADDRESS = "unix:path=/tmp/fake-dbus",
        },
        executable = { zathura = 1, gdbus = 1, ["dbus-send"] = 1 },
        system = make_mock_system(function(cmd)
          if cmd[1] == "gdbus" and cmd[9] == "org.freedesktop.DBus.ListNames" then
            return {
              code = 0,
              stdout = "(['org.freedesktop.DBus', 'org.pwmt.zathura.PID-4242', 'org.pwmt.zathura.PID-5151'],)\n",
              stderr = "",
            }
          end
          if cmd[1] == "gdbus" and cmd[5] == "org.pwmt.zathura.PID-4242" and cmd[11] == "filename" then
            return { code = 0, stdout = "(<'/tmp/other.pdf'>,)\n", stderr = "" }
          end
          if cmd[1] == "gdbus" and cmd[5] == "org.pwmt.zathura.PID-5151" and cmd[11] == "filename" then
            return { code = 0, stdout = "(<'" .. pdf_path .. "'>,)\n", stderr = "" }
          end
          return { code = 0, stdout = "", stderr = "" }
        end),
      }, function()
        -- open() command vector.
        local ok_open, err_open = zathura.open(pdf_path, {
          editor_cmd = editor_cmd,
          extra_args = { "--page=2" },
        })
        assert.eq(ok_open, true, tostring(err_open))
        assert.eq(recorded[1].cmd, {
          "zathura",
          "--fork",
          "--mode",
          "normal",
          "--page=2",
          "-x",
          editor_cmd,
          pdf_path,
        })
        assert.eq(recorded[1].opts.detach, true)

        -- forward_sync() command vector.
        recorded = {}
        local ok_fwd, err_fwd = zathura.forward_sync(pdf_path, tex_path, 42, 7)
        assert.eq(ok_fwd, true, tostring(err_fwd))
        assert.eq(recorded[1].cmd, {
          "zathura",
          "--synctex-forward",
          "42:7:" .. tex_path,
          pdf_path,
        })

        -- is_running() via gdbus.
        recorded = {}
        local running = nil
        zathura.is_running(pdf_path, function(res)
          running = res
        end)
        wait_until(2000, function()
          return running ~= nil
        end, "gdbus is_running callback")
        assert.eq(running, true, "should match org.pwmt.zathura.PID-5151")
        assert.eq(recorded[1].cmd, {
          "gdbus",
          "call",
          "--session",
          "--dest",
          "org.freedesktop.DBus",
          "--object-path",
          "/org/freedesktop/DBus",
          "--method",
          "org.freedesktop.DBus.ListNames",
        })

        -- close() via gdbus invokes CloseDocument on matching service.
        recorded = {}
        local ok_close, err_close = zathura.close(pdf_path)
        assert.eq(ok_close, true, tostring(err_close))
        wait_until(2000, function()
          for _, item in ipairs(recorded) do
            if item.cmd[9] == "org.pwmt.zathura.CloseDocument" then
              return true
            end
          end
          return false
        end, "gdbus CloseDocument invocation")
        local close_call = recorded[#recorded].cmd
        assert.eq(close_call, {
          "gdbus",
          "call",
          "--session",
          "--dest",
          "org.pwmt.zathura.PID-5151",
          "--object-path",
          "/org/pwmt/zathura",
          "--method",
          "org.pwmt.zathura.CloseDocument",
        })

        -- reload() via gdbus invokes OpenDocument on matching service.
        recorded = {}
        local ok_reload, err_reload = zathura.reload(pdf_path)
        assert.eq(ok_reload, true, tostring(err_reload))
        wait_until(2000, function()
          for _, item in ipairs(recorded) do
            if item.cmd[9] == "org.pwmt.zathura.OpenDocument" then
              return true
            end
          end
          return false
        end, "gdbus OpenDocument invocation")
        assert.eq(recorded[#recorded].cmd, {
          "gdbus",
          "call",
          "--session",
          "--dest",
          "org.pwmt.zathura.PID-5151",
          "--object-path",
          "/org/pwmt/zathura",
          "--method",
          "org.pwmt.zathura.OpenDocument",
          "--",
          pdf_path,
          "",
          "-1",
        })
      end)

      -- 3. dbus-send fallback command vectors and output parsing.
      nuxifier.setup({
        viewer = {
          name = "zathura",
          zathura = {
            dbus_tool = "dbus-send",
          },
        },
      })
      recorded = {}
      with_mocks({
        env = {
          DISPLAY = ":0",
          WAYLAND_DISPLAY = false,
          DBUS_SESSION_BUS_ADDRESS = "unix:path=/tmp/fake-dbus",
        },
        executable = { zathura = 1, gdbus = 0, ["dbus-send"] = 1 },
        system = make_mock_system(function(cmd)
          if cmd[1] == "dbus-send" and cmd[7] == "org.freedesktop.DBus.ListNames" then
            return {
              code = 0,
              stdout = 'method return\n   array [\n      string "org.pwmt.zathura.PID-7777"\n   ]\n',
              stderr = "",
            }
          end
          if cmd[1] == "dbus-send" and cmd[3] == "--dest=org.pwmt.zathura.PID-7777" then
            return {
              code = 0,
              stdout = 'method return\n   variant       string "' .. pdf_path .. '"\n',
              stderr = "",
            }
          end
          return { code = 0, stdout = "", stderr = "" }
        end),
      }, function()
        local running = nil
        zathura.is_running(pdf_path, function(res)
          running = res
        end)
        wait_until(2000, function()
          return running ~= nil
        end, "dbus-send is_running callback")
        assert.eq(running, true)
        assert.eq(recorded[1].cmd, {
          "dbus-send",
          "--session",
          "--dest=org.freedesktop.DBus",
          "--type=method_call",
          "--print-reply",
          "/org/freedesktop/DBus",
          "org.freedesktop.DBus.ListNames",
        })
        assert.eq(recorded[2].cmd, {
          "dbus-send",
          "--session",
          "--dest=org.pwmt.zathura.PID-7777",
          "--type=method_call",
          "--print-reply",
          "/org/pwmt/zathura",
          "org.freedesktop.DBus.Properties.Get",
          "string:org.pwmt.zathura",
          "string:filename",
        })
      end)

      -- 4. Headless CI degradation when DISPLAY/WAYLAND_DISPLAY and DBUS_SESSION_BUS_ADDRESS are unset.
      recorded = {}
      with_mocks({
        env = {
          DISPLAY = false,
          WAYLAND_DISPLAY = false,
          DBUS_SESSION_BUS_ADDRESS = false,
        },
        executable = { zathura = 1, gdbus = 1, ["dbus-send"] = 1 },
        system = make_mock_system(function()
          return { code = 0, stdout = "", stderr = "" }
        end),
      }, function()
        local ok_open, err_open = zathura.open(pdf_path, {})
        assert.eq(ok_open, false)
        assert.match(err_open, "no active graphical display")

        local ok_fwd, err_fwd = zathura.forward_sync(pdf_path, tex_path, 10, 1)
        assert.eq(ok_fwd, false)
        assert.match(err_fwd, "no active graphical display")

        local ok_reload, err_reload = zathura.reload(pdf_path)
        assert.eq(ok_reload, false)
        assert.match(err_reload, "no active D%-Bus session")

        local ok_close, err_close = zathura.close(pdf_path)
        assert.eq(ok_close, false)
        assert.match(err_close, "no active D%-Bus session")

        local running = nil
        zathura.is_running(pdf_path, function(res)
          running = res
        end)
        assert.eq(running, false, "is_running must degrade cleanly to false without D-Bus")
        assert.eq(#recorded, 0, "no subprocesses should be spawned when display and D-Bus are absent")
      end)

      -- 5. D-Bus filename parser edge cases and SynctexView command builders.
      assert.eq(
        zathura.parse_dbus_filename('(<"/tmp/o\'brien/my docs/main.pdf">,)'),
        "/tmp/o'brien/my docs/main.pdf"
      )
      assert.eq(
        zathura.parse_dbus_filename('method return\n   variant       string "/tmp/my docs/main.pdf"\n'),
        "/tmp/my docs/main.pdf"
      )
      assert.eq(
        zathura.build_dbus_synctex_cmd("gdbus", "org.pwmt.zathura.PID-123", tex_path, 15, 4),
        {
          "gdbus",
          "call",
          "--session",
          "--dest",
          "org.pwmt.zathura.PID-123",
          "--object-path",
          "/org/pwmt/zathura",
          "--method",
          "org.pwmt.zathura.SynctexView",
          tex_path,
          "15",
          "4",
        }
      )
      assert.eq(
        zathura.build_dbus_synctex_cmd("dbus-send", "org.pwmt.zathura.PID-123", tex_path, 15, 4),
        {
          "dbus-send",
          "--session",
          "--dest=org.pwmt.zathura.PID-123",
          "--type=method_call",
          "/org/pwmt/zathura",
          "org.pwmt.zathura.SynctexView",
          "string:" .. tex_path,
          "uint32:15",
          "uint32:4",
        }
      )
    end)
  end)

  it("wires viewer auto-open on first successful build and forward_sync in init.lua", function()
    with_clean_env(function(ctx)
      local tmp = vim.fn.tempname()
      table.insert(ctx.tmp_dirs, tmp)
      local proj_dir = vim.fs.normalize(vim.fs.joinpath(tmp, "sample_copy"))
      copy_tree(FIXTURE_DIR, proj_dir)

      local sub_path = vim.fs.joinpath(proj_dir, "sections", "analysis.tex")
      vim.cmd.edit(vim.fn.fnameescape(sub_path))
      local sub_buf = vim.api.nvim_get_current_buf()
      table.insert(ctx.bufs, sub_buf)

      local open_calls = {}
      local sync_calls = {}
      local is_running_calls = 0

      ---@type NuxifierViewerAdapter
      local mock_viewer = {
        name = "zathura",
        is_available = function()
          return true, nil
        end,
        open = function(pdf, opts)
          table.insert(open_calls, { pdf = pdf, opts = opts })
          return true, nil
        end,
        is_running = function(_pdf, on_result)
          is_running_calls = is_running_calls + 1
          on_result(#open_calls > 0)
        end,
        reload = function()
          return true, nil
        end,
        forward_sync = function(pdf, tex_file, line, col)
          table.insert(sync_calls, { pdf = pdf, tex_file = tex_file, line = line, col = col })
          return true, nil
        end,
        close = function()
          return true, nil
        end,
      }

      viewer.register("zathura", mock_viewer)
      nuxifier.setup({
        viewer = { name = "zathura", auto_open = true },
        preamble = { enabled = false },
      })

      -- 1. First full build triggers viewer auto-open once.
      local res1 = nil
      local started1 = nuxifier.full_build(sub_buf, function(r)
        res1 = r
      end)
      assert.eq(started1, true)
      wait_until(20000, function()
        return res1 ~= nil
      end, "first full_build completion")
      assert.eq(res1.ok, true)
      assert.eq(res1.pdf_updated, true)
      assert.eq(#open_calls, 1, "viewer should auto-open on first successful build")
      assert.eq(open_calls[1].pdf, res1.live_pdf)
      assert.eq(is_running_calls, 1)

      -- 2. Second full build must NOT re-open viewer.
      local res2 = nil
      local started2 = nuxifier.full_build(sub_buf, function(r)
        res2 = r
      end)
      assert.eq(started2, true)
      wait_until(20000, function()
        return res2 ~= nil
      end, "second full_build completion")
      assert.eq(res2.ok, true)
      assert.eq(#open_calls, 1, "viewer must not auto-open again on subsequent builds")

      -- 3. Forward sync on unshadowed analysis.tex after full build.
      vim.api.nvim_win_set_cursor(0, { 4, 2 })
      local ok_fs1, err_fs1 = nuxifier.forward_sync(sub_buf)
      assert.eq(ok_fs1, true, "forward_sync failed: " .. tostring(err_fs1))
      assert.eq(#sync_calls, 1)
      assert.eq(sync_calls[1].pdf, res2.live_pdf)
      assert.eq(sync_calls[1].tex_file, sub_path)
      assert.eq(sync_calls[1].line, 4)
      assert.eq(sync_calls[1].col, 3)

      -- 4. Partial build + forward_sync + inverse_search using live last_sync_meta.
      local root_mod = require("nuxifier.root")
      local project = lua_assert(root_mod.detect(sub_buf, config.get()))
      local ws = lua_assert(shadow.ensure(project, config.get()))
      table.insert(ctx.workspaces, ws)

      local lines = read_lines(sub_path)
      local body_line = 3
      for idx, l in ipairs(lines) do
        if l:find("\\subsection", 1, true) then
          body_line = math.min(idx + 1, #lines)
          break
        end
      end

      local partial_res = nil
      compiler.run_now(project, {
        mode = "partial",
        bufnr = sub_buf,
        cursor_line = body_line,
        trigger = "manual",
      }, function(r)
        partial_res = r
      end)
      wait_until(20000, function()
        return partial_res ~= nil
      end, "partial build completion")
      assert.eq(partial_res.ok, true)
      assert.eq(partial_res.mode, "partial")

      local st = compiler.get_state(project.project_hash)
      assert.truthy(st and st.last_sync_meta and st.last_sync_meta.mode == "partial")
      local meta = st.last_sync_meta

      vim.api.nvim_win_set_cursor(0, { body_line, 0 })
      local ok_fs2, err_fs2 = nuxifier.forward_sync(sub_buf)
      assert.eq(ok_fs2, true, "partial forward_sync failed: " .. tostring(err_fs2))
      assert.eq(#sync_calls, 2)
      assert.eq(sync_calls[2].tex_file, meta.synthetic_file)
      assert.eq(sync_calls[2].line, body_line + meta.line_offset)

      -- Move cursor away, then verify inverse_search from partial_main.tex jumps right back.
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      local ok_inv, err_inv = synctex.inverse_search(meta.synthetic_file, body_line + meta.line_offset, 1)
      assert.eq(ok_inv, true, "inverse_search after partial build failed: " .. tostring(err_inv))
      assert.eq(vim.api.nvim_win_get_cursor(0)[1], body_line)

      -- 5. Dirty-buffer full build maps forward_sync to shadow src_dir file.
      vim.api.nvim_buf_set_lines(sub_buf, 3, 4, false, { "Modified dirty buffer line." })
      assert.eq(vim.bo[sub_buf].modified, true)
      local res_dirty = nil
      nuxifier.full_build(sub_buf, function(r)
        res_dirty = r
      end)
      wait_until(20000, function()
        return res_dirty ~= nil
      end, "dirty full_build completion")
      assert.eq(res_dirty.ok, true)

      vim.api.nvim_win_set_cursor(0, { 4, 1 })
      local ok_fs3, err_fs3 = nuxifier.forward_sync(sub_buf)
      assert.eq(ok_fs3, true, "dirty forward_sync failed: " .. tostring(err_fs3))
      assert.eq(#sync_calls, 3)
      assert.eq(sync_calls[3].tex_file, vim.fs.joinpath(ws.src_dir, "sections", "analysis.tex"))
      assert.eq(sync_calls[3].line, 4)
      assert.eq(sync_calls[3].col, 2)

      -- 6. auto_open = false suppresses viewer launch after reset.
      compiler.reset()
      open_calls = {}
      is_running_calls = 0
      nuxifier.setup({
        viewer = { name = "zathura", auto_open = false },
        preamble = { enabled = false },
      })
      vim.bo[sub_buf].modified = false
      local res_no_open = nil
      nuxifier.full_build(sub_buf, function(r)
        res_no_open = r
      end)
      wait_until(20000, function()
        return res_no_open ~= nil
      end, "auto_open=false full_build completion")
      assert.eq(res_no_open.ok, true)
      assert.eq(#open_calls, 0, "viewer must not auto-open when viewer.auto_open is false")
    end)
  end)

  it("provides built-in Sioyek viewer adapter with SyncTeX forward/inverse search and graceful degradation", function()
    with_clean_env(function()
      local sioyek, s_err = viewer.get("sioyek")
      assert.eq(s_err, nil)
      assert.truthy(sioyek ~= nil and sioyek.name == "sioyek")
      assert.truthy(vim.tbl_contains(viewer.list(), "sioyek"))

      local cfg = config.setup({
        viewer = {
          name = "sioyek",
          sioyek = { extra_args = { "--shared-database-path", "/tmp/sioyek.db" } },
        },
      })
      assert.eq(cfg.viewer.name, "sioyek")

      -- Placeholder translation for Sioyek --inverse-search (%1 file, %2 line).
      local z_cmd = synctex.editor_command("/tmp/nvim_sioyek.sock")
      local adapted = sioyek.adapt_editor_command(z_cmd)
      assert.truthy(adapted ~= nil)
      assert.truthy(adapted:find("%1", 1, true) ~= nil, "Sioyek inverse-search must use %1 for file path")
      assert.truthy(adapted:find("%2", 1, true) ~= nil, "Sioyek inverse-search must use %2 for line number")
      assert.eq(adapted:find("%{input}", 1, true), nil)

      -- Open, reload, and forward_sync command construction via mocked vim.system.
      local spawned = {}
      with_mocks({
        executable = { sioyek = 1 },
        env = { DISPLAY = ":0" },
        system = function(cmd, _opts)
          table.insert(spawned, cmd)
          return {
            wait = function()
              return { code = 0, stdout = "", stderr = "" }
            end,
          }
        end,
      }, function()
        local ok_avail, avail_err = sioyek.is_available()
        assert.eq(ok_avail, true)
        assert.eq(avail_err, nil)

        local ok_open, open_err = sioyek.open("/tmp/live/main.pdf", {
          focus = false,
          editor_cmd = z_cmd,
        })
        assert.eq(ok_open, true, tostring(open_err))
        assert.eq(spawned[1][1], "sioyek")
        assert.eq(spawned[1][2], "--reuse-window")
        assert.eq(spawned[1][3], "--nofocus")
        assert.truthy(vim.tbl_contains(spawned[1], "--shared-database-path"))
        assert.truthy(vim.tbl_contains(spawned[1], "--inverse-search"))
        assert.eq(spawned[1][#spawned[1]], "/tmp/live/main.pdf")

        local ok_rel = sioyek.reload("/tmp/live/main.pdf")
        assert.eq(ok_rel, true)
        assert.eq(spawned[2][1], "sioyek")
        assert.truthy(vim.tbl_contains(spawned[2], "reload"))

        local ok_fwd = sioyek.forward_sync("/tmp/live/main.pdf", "/tmp/src/main.tex", 42, 3)
        assert.eq(ok_fwd, true)
        assert.eq(spawned[3][1], "sioyek")
        assert.truthy(vim.tbl_contains(spawned[3], "--forward-search-file"))
        assert.truthy(vim.tbl_contains(spawned[3], "/tmp/src/main.tex"))
        assert.truthy(vim.tbl_contains(spawned[3], "--forward-search-line"))
        assert.truthy(vim.tbl_contains(spawned[3], "42"))
      end)

      -- Graceful degradation when sioyek binary or display is missing.
      with_mocks({ executable = { sioyek = 0 }, env = { DISPLAY = ":0" } }, function()
        local ok_a, err_a = sioyek.is_available()
        assert.eq(ok_a, false)
        assert.match(err_a, "sioyek")
      end)
      with_mocks({ executable = { sioyek = 1 }, env = { DISPLAY = "", WAYLAND_DISPLAY = "" } }, function()
        local ok_d, err_d = sioyek.is_available()
        assert.eq(ok_d, false)
        assert.match(err_d, "display")
      end)
    end)
  end)
end)
