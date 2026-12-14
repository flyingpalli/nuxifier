local t = _G.nuxifier_test
local describe, it, assert = t.describe, t.it, t.assert

describe("nuxifier Phase 1 smoke tests", function()
  it("loads require('nuxifier').setup({}) cleanly and validates config", function()
    local config = require("nuxifier.config")
    config.reset()

    local nuxifier = require("nuxifier")
    local cfg = nuxifier.setup({})

    assert.eq(type(cfg), "table", "setup() should return config table")
    assert.eq(config.is_configured(), true, "config should be marked configured")
    assert.eq(cfg.compiler.engine, "auto")
    assert.eq(cfg.viewer.name, "zathura")
    assert.eq(cfg.shortcuts.enabled, false, "shortcuts must default to false for VimTeX safety")
    if type(vim.uv.getuid) == "function" then
      assert.eq(
        cfg.shadow.shm_dir,
        "/dev/shm/nuxifier-nvim-" .. tostring(vim.uv.getuid()),
        "default shm_dir should be scoped per UID"
      )
    end
    assert.truthy(cfg.shadow.fallback_dir and cfg.shadow.fallback_dir ~= "", "fallback_dir should resolve")

    -- Verify custom overrides merge and validate.
    local custom = nuxifier.setup({
      debounce_ms = 200,
      partial = { enabled = true, granularity = "frame" },
    })
    assert.eq(custom.debounce_ms, 200)
    assert.eq(custom.partial.enabled, true)
    assert.eq(custom.partial.granularity, "frame")

    -- Verify invalid config options are rejected.
    assert.errors(function()
      nuxifier.setup({ compiler = { engine = "invalid_engine" } })
    end, "compiler%.engine")

    assert.errors(function()
      nuxifier.setup({ debounce_ms = -10 })
    end, "debounce_ms")

    -- Restore default setup for subsequent tests.
    nuxifier.setup({})
  end)

  it("exposes status() and registers all public :Nuxifier* commands", function()
    local nuxifier = require("nuxifier")
    local st = nuxifier.status()

    assert.eq(st.state, "idle")
    assert.eq(st.active, false)
    assert.eq(st.errors, 0)
    assert.eq(st.warnings, 0)

    local expected_cmds = {
      "NuxifierStart",
      "NuxifierStop",
      "NuxifierToggle",
      "NuxifierFullBuild",
      "NuxifierRebuildPreamble",
      "NuxifierTogglePartial",
      "NuxifierForwardSync",
      "NuxifierOutline",
      "NuxifierLog",
      "NuxifierDraftPreviewToggle",
    }
    local cmds = vim.api.nvim_get_commands({})
    for _, name in ipairs(expected_cmds) do
      assert.truthy(cmds[name] ~= nil, "missing user command :" .. name)
    end
  end)

  it("loads every scaffold module via require() without errors", function()
    local modules = {
      "nuxifier",
      "nuxifier.config",
      "nuxifier.root",
      "nuxifier.preamble",
      "nuxifier.shadow",
      "nuxifier.compiler",
      "nuxifier.warm_worker",
      "nuxifier.draft_ipc",
      "nuxifier.partial",
      "nuxifier.synctex",
      "nuxifier.parser",
      "nuxifier.viewer",
      "nuxifier.viewer.zathura",
      "nuxifier.viewer.sioyek",
      "nuxifier.shortcuts",
      "nuxifier.health",
    }
    for _, mod_name in ipairs(modules) do
      local mod = require(mod_name)
      assert.eq(type(mod), "table", "module " .. mod_name .. " must return a table")
    end
  end)

  it("runs :checkhealth nuxifier without errors", function()
    -- Intercept vim.health callbacks to assert zero errors during health.check().
    local health = require("nuxifier.health")
    local recorded = { start = {}, ok = {}, warn = {}, error = {}, info = {} }
    local orig = {
      start = vim.health.start,
      ok = vim.health.ok,
      warn = vim.health.warn,
      error = vim.health.error,
      info = vim.health.info,
    }

    vim.health.start = function(msg)
      table.insert(recorded.start, msg)
    end
    vim.health.ok = function(msg)
      table.insert(recorded.ok, msg)
    end
    vim.health.warn = function(msg)
      table.insert(recorded.warn, msg)
    end
    vim.health.error = function(msg)
      table.insert(recorded.error, msg)
    end
    vim.health.info = function(msg)
      table.insert(recorded.info, msg)
    end

    local ok, err = pcall(health.check)

    vim.health.start = orig.start
    vim.health.ok = orig.ok
    vim.health.warn = orig.warn
    vim.health.error = orig.error
    vim.health.info = orig.info

    assert.truthy(ok, "health.check() threw an error: " .. tostring(err))
    assert.truthy(#recorded.start >= 4, "health.check() should emit section headers")
    assert.truthy(#recorded.ok >= 5, "health.check() should record passing checks")
    assert.eq(#recorded.error, 0, "health.check() reported errors: " .. vim.inspect(recorded.error))

    -- Also invoke the Neovim :checkhealth command directly to verify discovery wiring.
    local cmd_ok, cmd_err = pcall(vim.cmd, "silent checkhealth nuxifier")
    assert.truthy(cmd_ok, ":checkhealth nuxifier failed: " .. tostring(cmd_err))
  end)

  it("compiles tests/fixtures/sample_project cleanly with local pdflatex", function()
    assert.eq(vim.fn.executable("pdflatex"), 1, "pdflatex must be available in PATH")

    local fixture_dir = vim.fs.joinpath(vim.fn.getcwd(), "tests", "fixtures", "sample_project")
    local main_tex = vim.fs.joinpath(fixture_dir, "main.tex")
    assert.truthy(vim.uv.fs_stat(main_tex) ~= nil, "fixture main.tex must exist")

    local out_dir = vim.fn.tempname()
    vim.fn.mkdir(out_dir, "p")

    local ok_test, test_err = pcall(function()
      local t0 = vim.uv.hrtime()
      local res = vim
        .system({
          "pdflatex",
          "-synctex=1",
          "-interaction=nonstopmode",
          "-file-line-error",
          "-halt-on-error",
          "-output-directory=" .. out_dir,
          "main.tex",
        }, {
          cwd = fixture_dir,
          text = true,
        })
        :wait(30000)
      local elapsed_ms = (vim.uv.hrtime() - t0) / 1e6

      assert.eq(
        res.code,
        0,
        "pdflatex exited with code " .. tostring(res.code) .. "\n" .. (res.stdout or "") .. (res.stderr or "")
      )

      local pdf_path = vim.fs.joinpath(out_dir, "main.pdf")
      local synctex_path = vim.fs.joinpath(out_dir, "main.synctex.gz")

      local pdf_stat = vim.uv.fs_stat(pdf_path)
      assert.truthy(pdf_stat ~= nil and pdf_stat.size > 1024, "generated main.pdf must exist and be non-empty")
      assert.truthy(vim.uv.fs_stat(synctex_path) ~= nil, "generated main.synctex.gz must exist")

      local fd, open_err = io.open(pdf_path, "rb")
      assert.truthy(fd ~= nil, "failed to open generated PDF: " .. tostring(open_err))
      local data = fd:read("*a")
      fd:close()

      assert.match(data:sub(1, 5), "^%%PDF%-", "PDF should start with %PDF- header")
      assert.match(data:sub(-32), "%%%%EOF", "PDF should end with %%EOF trailer")

      io.stdout:write(
        string.format("    [INFO] baseline single-pass pdflatex: %.1f ms (%d bytes)\n", elapsed_ms, pdf_stat.size)
      )
      io.stdout:flush()
    end)

    vim.fn.delete(out_dir, "rf")
    if not ok_test then
      error(test_err, 0)
    end
  end)
end)
