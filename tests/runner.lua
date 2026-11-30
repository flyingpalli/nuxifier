---Minimal zero-dependency headless Neovim test runner for nuxifier.nvim.

local root = vim.fn.getcwd()
vim.opt.rtp:prepend(root)
vim.cmd.runtime({ "plugin/nuxifier.lua", bang = true })

local M = {}

local suites = {}
local current_suite = nil

---@param name string
---@param fn fun()
function M.describe(name, fn)
  local suite = { name = name, cases = {} }
  table.insert(suites, suite)
  local prev = current_suite
  current_suite = suite
  fn()
  current_suite = prev
end

---@param name string
---@param fn fun()
function M.it(name, fn)
  if not current_suite then
    error("it() must be called inside describe()")
  end
  table.insert(current_suite.cases, { name = name, fn = fn })
end

M.assert = {}

---@param actual any
---@param expected any
---@param msg string | nil
function M.assert.eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    error(
      string.format(
        "%s\n  expected: %s\n  actual:   %s",
        msg or "assert.eq failed",
        vim.inspect(expected),
        vim.inspect(actual)
      ),
      2
    )
  end
end

---@param value any
---@param msg string | nil
function M.assert.truthy(value, msg)
  if not value then
    error(string.format("%s (got %s)", msg or "assert.truthy failed", vim.inspect(value)), 2)
  end
end

---@param value any
---@param msg string | nil
function M.assert.falsy(value, msg)
  if value then
    error(string.format("%s (got %s)", msg or "assert.falsy failed", vim.inspect(value)), 2)
  end
end

---@param str string
---@param pattern string
---@param msg string | nil
function M.assert.match(str, pattern, msg)
  if type(str) ~= "string" or not str:match(pattern) then
    error(
      string.format("%s\n  pattern: %q\n  actual:  %s", msg or "assert.match failed", pattern, vim.inspect(str)),
      2
    )
  end
end

---@param fn fun()
---@param pattern string | nil
---@param msg string | nil
function M.assert.errors(fn, pattern, msg)
  local ok, err = pcall(fn)
  if ok then
    error(msg or "expected function to throw an error, but it succeeded", 2)
  end
  if pattern and not tostring(err):match(pattern) then
    error(
      string.format(
        "%s\n  expected error matching: %q\n  actual error:            %s",
        msg or "unexpected error message",
        pattern,
        tostring(err)
      ),
      2
    )
  end
end

-- Expose runner globally so spec files stay concise.
_G.nuxifier_test = M

local function write_out(line)
  io.stdout:write(line .. "\n")
  io.stdout:flush()
end

local function discover_specs()
  local filter = vim.env.NUXIFIER_TEST_FILTER
  local files = vim.fn.globpath(vim.fs.joinpath(root, "tests"), "**/*_spec.lua", false, true)
  table.sort(files)
  if not filter or filter == "" then
    return files
  end
  local matched = {}
  for _, f in ipairs(files) do
    if f:find(filter, 1, true) then
      table.insert(matched, f)
    end
  end
  return matched
end

local function run_all()
  local spec_files = discover_specs()
  if #spec_files == 0 then
    write_out("ERROR: no test spec files matched")
    vim.cmd("cq!")
    return
  end

  for _, file in ipairs(spec_files) do
    dofile(file)
  end

  local passed = 0
  local failed = 0
  local failures = {}
  local t0_all = vim.uv.hrtime()

  for _, suite in ipairs(suites) do
    write_out("SUITE: " .. suite.name)
    for _, case in ipairs(suite.cases) do
      local t0 = vim.uv.hrtime()
      local ok, err = pcall(case.fn)
      local elapsed_ms = (vim.uv.hrtime() - t0) / 1e6
      if ok then
        passed = passed + 1
        write_out(string.format("  [PASS] %s (%.1f ms)", case.name, elapsed_ms))
      else
        failed = failed + 1
        write_out(string.format("  [FAIL] %s (%.1f ms)", case.name, elapsed_ms))
        table.insert(failures, {
          suite = suite.name,
          case = case.name,
          err = tostring(err),
        })
      end
    end
  end

  local total_ms = (vim.uv.hrtime() - t0_all) / 1e6
  write_out("")
  if failed > 0 then
    write_out("FAILURES:")
    for _, item in ipairs(failures) do
      write_out(string.format("- %s :: %s\n  %s", item.suite, item.case, item.err:gsub("\n", "\n  ")))
    end
    write_out("")
  end

  write_out(string.format("SUMMARY: %d passed, %d failed (%.1f ms)", passed, failed, total_ms))

  if failed > 0 then
    vim.cmd("cq!")
  else
    vim.cmd("qa!")
  end
end

run_all()
