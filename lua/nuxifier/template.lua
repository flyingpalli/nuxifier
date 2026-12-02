---Empty-project template loader for standalone `main.tex` buffers.

local config = require("nuxifier.config")

local M = {}

local FILE_MODE = 438 -- 0666

---@type table<integer, boolean>
local pending_initial_build = {}

---Normalize a path to a clean absolute path without trailing slash (except "/").
---@param path string
---@return string
local function normalize_abs(path)
  local abs = path
  if not vim.startswith(abs, "/") then
    abs = vim.fn.fnamemodify(abs, ":p")
  end
  return vim.fs.normalize(abs)
end

---Strip an unescaped TeX comment (`%...`) from a single line.
---@param line string
---@return string
local function strip_tex_comment(line)
  local i = 1
  local len = #line
  while i <= len do
    local pct = line:find("%", i, true)
    if not pct then
      return line
    end
    local bs = 0
    local j = pct - 1
    while j >= 1 and line:byte(j) == 92 do
      bs = bs + 1
      j = j - 1
    end
    if bs % 2 == 0 then
      return line:sub(1, pct - 1)
    end
    i = pct + 1
  end
  return line
end

---Check whether `entry_name` is a Vim/Neovim swapfile belonging to `target_filename`.
---@param entry_name string
---@param target_filename string
---@return boolean
local function is_swapfile_for(entry_name, target_filename)
  local pat = "^%." .. vim.pesc(target_filename) .. "%.s[a-z][a-z]$"
  return entry_name:match(pat) ~= nil
end

---Check whether `dir` contains no files or subdirectories other than `target_filename` (and its swapfiles).
---@param dir string
---@param target_filename string
---@param ignore_bufnr integer | nil
---@return boolean
function M.is_eligible_empty_dir(dir, target_filename, ignore_bufnr)
  if type(dir) ~= "string" or dir == "" then
    return false
  end
  local norm_dir = normalize_abs(dir)
  local target_abs = normalize_abs(vim.fs.joinpath(norm_dir, target_filename))

  local st = vim.uv.fs_stat(norm_dir)
  if st ~= nil then
    if st.type ~= "directory" then
      return false
    end
    local handle = vim.uv.fs_scandir(norm_dir)
    if not handle then
      return false
    end
    while true do
      local name = vim.uv.fs_scandir_next(handle)
      if not name then
        break
      end
      if name ~= target_filename and not is_swapfile_for(name, target_filename) then
        return false
      end
    end
  end

  -- Also reject if another loaded normal buffer already targets a sibling file in `norm_dir`.
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if b ~= ignore_bufnr and vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_is_loaded(b) and vim.bo[b].buftype == "" then
      local bname = vim.api.nvim_buf_get_name(b)
      if bname ~= "" then
        local bpath = normalize_abs(bname)
        if bpath ~= target_abs and normalize_abs(vim.fs.dirname(bpath)) == norm_dir then
          return false
        end
      end
    end
  end

  return true
end

---Read template file lines synchronously via `vim.uv`.
---@param tpl_path string
---@return string[] | nil lines
---@return string | nil err
function M.read_template_lines(tpl_path)
  local fd, open_err = vim.uv.fs_open(tpl_path, "r", FILE_MODE)
  if not fd then
    return nil, "failed to open template " .. tpl_path .. ": " .. tostring(open_err)
  end
  local stat, stat_err = vim.uv.fs_fstat(fd)
  if not stat or stat.type ~= "file" then
    pcall(vim.uv.fs_close, fd)
    return nil, "template is not a regular file: " .. tpl_path .. " (" .. tostring(stat_err or "invalid type") .. ")"
  end

  local data = ""
  if stat.size > 0 then
    local chunk, read_err = vim.uv.fs_read(fd, stat.size, 0)
    if chunk == nil then
      pcall(vim.uv.fs_close, fd)
      return nil, "failed to read template " .. tpl_path .. ": " .. tostring(read_err)
    end
    data = chunk
  end
  pcall(vim.uv.fs_close, fd)

  if data == "" then
    return nil, "template file is empty: " .. tpl_path
  end

  data = data:gsub("\r\n", "\n"):gsub("\r", "\n")
  if data:sub(-1) == "\n" then
    data = data:sub(1, -2)
  end

  return vim.split(data, "\n", { plain = true }), nil
end

---Pick a convenient 1-indexed body line for initial editing after populating a template.
---@param lines string[]
---@return integer
function M.find_initial_cursor_line(lines)
  local total = #lines
  if total == 0 then
    return 1
  end

  local doc_begin = nil
  local doc_end = nil
  for i = 1, total do
    local raw = lines[i] or ""
    if raw:find("%%+%s*!nuxifier%-cursor") then
      return i
    end
    local code = strip_tex_comment(raw)
    if not doc_begin and code:find("\\begin%s*{%s*document%s*}") then
      doc_begin = i
    end
    if code:find("\\end%s*{%s*document%s*}") then
      doc_end = i
    end
  end

  local body_start = doc_begin and math.min(total, doc_begin + 1) or 1
  local body_end = doc_end and math.max(1, doc_end - 1) or total

  local last_heading = nil
  for i = body_start, body_end do
    local code = strip_tex_comment(lines[i] or "")
    if
      code:find("\\part%*?%f[%A]")
      or code:find("\\chapter%*?%f[%A]")
      or code:find("\\section%*?%f[%A]")
      or code:find("\\subsection%*?%f[%A]")
      or code:find("\\subsubsection%*?%f[%A]")
    then
      last_heading = i
    end
  end

  if last_heading then
    if doc_end and (last_heading + 1) < doc_end then
      return last_heading + 1
    end
    return math.min(total, last_heading + 1)
  end

  if doc_begin and doc_end and doc_end > doc_begin + 1 then
    return doc_end - 1
  end
  if doc_begin and doc_begin < total then
    return doc_begin + 1
  end
  return 1
end

---Populate `bufnr` in memory from the configured template when it is an empty `main.tex` in an empty directory.
---@param bufnr integer
---@param cfg NuxifierConfig | nil
---@return boolean applied
---@return string | nil err
function M.maybe_apply(bufnr, cfg)
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return false, nil
  end
  if vim.bo[bufnr].buftype ~= "" or not vim.bo[bufnr].modifiable or vim.bo[bufnr].readonly then
    return false, nil
  end

  local resolved_cfg = cfg or config.get()
  local tcfg = resolved_cfg and resolved_cfg.template
  if not tcfg or not tcfg.enabled or type(tcfg.path) ~= "string" then
    return false, nil
  end
  local raw_tpl = vim.trim(tcfg.path)
  if raw_tpl == "" then
    return false, nil
  end

  local raw_name = vim.api.nvim_buf_get_name(bufnr)
  if raw_name == "" then
    return false, nil
  end

  local buf_path = normalize_abs(raw_name)
  local target_filename = tcfg.filename or "main.tex"
  if vim.fs.basename(buf_path) ~= target_filename then
    return false, nil
  end

  local expanded_tpl = vim.fn.expand(raw_tpl)
  if type(expanded_tpl) ~= "string" or expanded_tpl == "" then
    return false, nil
  end
  local tpl_path = normalize_abs(expanded_tpl)
  if buf_path == tpl_path then
    return false, nil
  end

  -- Buffer must currently be completely empty (1 empty line) and empty/non-existent on disk.
  if vim.api.nvim_buf_line_count(bufnr) ~= 1 then
    return false, nil
  end
  local first_line = (vim.api.nvim_buf_get_lines(bufnr, 0, 1, false))[1] or ""
  if first_line ~= "" then
    return false, nil
  end

  local disk_st = vim.uv.fs_stat(buf_path)
  if disk_st ~= nil and (disk_st.type ~= "file" or disk_st.size > 0) then
    return false, nil
  end

  if tcfg.require_empty_dir then
    local parent_dir = vim.fs.dirname(buf_path)
    if not M.is_eligible_empty_dir(parent_dir, target_filename, bufnr) then
      return false, nil
    end
  end

  local tpl_lines, read_err = M.read_template_lines(tpl_path)
  if not tpl_lines then
    return false, read_err
  end

  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, tpl_lines)
  vim.bo[bufnr].modified = true
  pending_initial_build[bufnr] = true

  local cursor_line = M.find_initial_cursor_line(tpl_lines)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == bufnr then
      pcall(vim.api.nvim_win_set_cursor, win, { cursor_line, 0 })
    end
  end

  return true, nil
end

---Consume the one-shot initial-build flag for `bufnr` if a template was just applied.
---@param bufnr integer
---@return boolean
function M.consume_initial_build(bufnr)
  if pending_initial_build[bufnr] then
    pending_initial_build[bufnr] = nil
    return true
  end
  return false
end

---Reset internal state (intended for tests).
function M.reset()
  pending_initial_build = {}
end

return M
