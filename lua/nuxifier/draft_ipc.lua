---Persistent `latex -ipc` + `dvipng --follow` terminal draft preview for < 15 ms paragraph updates.

local config = require("nuxifier.config")
local math_renderer = require("nuxifier.math.renderer")
local math_terminal = require("nuxifier.math.terminal")
local math_ui = require("nuxifier.math.ui")
local partial = require("nuxifier.partial")
local shadow = require("nuxifier.shadow")

---@class NuxifierDraftRenderOpts
---@field dpi integer | nil
---@field fg_hex string | nil
---@field bg_hex string | nil
---@field max_pages integer | nil

---@class NuxifierDraftRenderResult
---@field ok boolean
---@field png_bytes string | nil
---@field width_px integer | nil
---@field height_px integer | nil
---@field duration_ms number
---@field page_num integer | nil
---@field dvi_incompatible boolean | nil
---@field err string | nil

local M = {}

local DIR_MODE = 448 -- 0700
local FILE_MODE = 420 -- 0644
local BOOT_TIMEOUT_MS = 15000
local STEP_TIMEOUT_MS = 5000
local IMAGE_ID_BASE = 2901
local IMAGE_ID_SPAN = 900

local ui_ns = vim.api.nvim_create_namespace("nuxifier_draft_ipc_ui")

---@type boolean | nil
local runtime_override = nil

---@type table<string, { daemon: table | nil, busy: boolean, pending: table | nil }>
local workers = {}

local debounce_timer = nil
local req_seq = 0

local ui_state = {
  visible = false,
  buf = nil,
  win = nil,
  parent_win = nil,
  project_hash = nil,
  protocol = nil,
  image_id = IMAGE_ID_BASE,
  content_hash = nil,
  editor_row0 = nil,
  editor_col0 = nil,
  interior_row1 = nil,
  interior_col1 = nil,
  cols = nil,
  rows = nil,
  border = nil,
  position = nil,
  bg_hex = nil,
}

---Safely stop and close a libuv handle.
---@param handle any
local function close_handle(handle)
  if not handle then
    return
  end
  local ok, closing = pcall(function()
    return handle:is_closing()
  end)
  if ok and not closing then
    if handle.stop then
      pcall(handle.stop, handle)
    end
    pcall(handle.close, handle)
  end
end

---Normalize an absolute path.
---@param path string
---@return string
local function normalize_abs(path)
  local abs = path
  if not vim.startswith(abs, "/") then
    abs = vim.fn.fnamemodify(abs, ":p")
  end
  return vim.fs.normalize(abs)
end

---Create a directory and missing ancestors.
---@param dir string
---@return boolean
local function mkdir_p(dir)
  local norm = normalize_abs(dir)
  local st = vim.uv.fs_stat(norm)
  if st then
    return st.type == "directory"
  end
  local missing = {}
  local cur = norm
  while cur and cur ~= "" do
    local s = vim.uv.fs_stat(cur)
    if s then
      if s.type ~= "directory" then
        return false
      end
      break
    end
    table.insert(missing, cur)
    local parent = vim.fs.dirname(cur)
    if not parent or parent == cur then
      break
    end
    cur = parent
  end
  for i = #missing, 1, -1 do
    local ok, _, err_name = vim.uv.fs_mkdir(missing[i], DIR_MODE)
    if not ok and err_name ~= "EEXIST" then
      return false
    end
  end
  return true
end

---Write a file synchronously (fast on /dev/shm).
---@param path string
---@param content string
---@return boolean
local function write_file_sync(path, content)
  if not mkdir_p(vim.fs.dirname(path)) then
    return false
  end
  local fd = vim.uv.fs_open(path, "w", FILE_MODE)
  if not fd then
    return false
  end
  local total = #content
  local offset = 0
  while offset < total do
    local slice = (offset == 0) and content or content:sub(offset + 1)
    local written = vim.uv.fs_write(fd, slice, offset)
    if not written or written <= 0 then
      vim.uv.fs_close(fd)
      return false
    end
    offset = offset + written
  end
  vim.uv.fs_close(fd)
  return true
end

---Read raw bytes synchronously from disk.
---@param path string
---@return string | nil
local function read_file_sync(path)
  local fd = vim.uv.fs_open(path, "r", FILE_MODE)
  if not fd then
    return nil
  end
  local st = vim.uv.fs_fstat(fd)
  if not st or st.type ~= "file" or st.size <= 0 then
    vim.uv.fs_close(fd)
    return nil
  end
  local data = vim.uv.fs_read(fd, st.size, 0)
  vim.uv.fs_close(fd)
  return data
end

---Compute a file stat signature for invalidation checks.
---@param path string | nil
---@return string
local function stat_sig(path)
  if type(path) ~= "string" or path == "" then
    return "none"
  end
  local st = vim.uv.fs_stat(path)
  if not st or st.type ~= "file" then
    return "missing"
  end
  local sec = st.mtime and st.mtime.sec or 0
  local nsec = st.mtime and st.mtime.nsec or 0
  return string.format("%d:%d:%d:%d", st.size or 0, sec, nsec, st.ino or 0)
end

---Convert a 6-digit hex color string into dvipng `rgb r g b` format.
---@param hex string
---@return string
local function hex_to_dvipng_rgb(hex)
  local cleaned = tostring(hex or "cdd6f4"):gsub("^#", "")
  if #cleaned ~= 6 or not cleaned:match("^[0-9a-fA-F]+$") then
    cleaned = "cdd6f4"
  end
  local r = tonumber(cleaned:sub(1, 2), 16) / 255
  local g = tonumber(cleaned:sub(3, 4), 16) / 255
  local b = tonumber(cleaned:sub(5, 6), 16) / 255
  return string.format("rgb %.4f %.4f %.4f", r, g, b)
end

---Build a merged `KEY=VAL` array for `vim.uv.spawn` preserving the inherited environment.
---@param extra_env table<string, string> | nil
---@return string[]
local function build_uv_spawn_env(extra_env)
  local merged = vim.fn.environ()
  for k, v in pairs(extra_env or {}) do
    if type(k) == "string" and type(v) == "string" then
      merged[k] = v
    end
  end
  local list = {}
  for k, v in pairs(merged) do
    table.insert(list, tostring(k) .. "=" .. tostring(v))
  end
  return list
end

---Strip unescaped TeX comments from a single line.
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

---Kill a detached process group safely.
---@param pid integer | nil
---@param proc any
local function kill_process_group(pid, proc)
  if type(pid) == "number" and pid > 1 then
    local ok_t, _, terr = vim.uv.kill(-pid, "sigterm")
    if not ok_t and terr == "ESRCH" then
      pcall(vim.uv.kill, pid, "sigterm")
    end
    local ok_k, _, kerr = vim.uv.kill(-pid, "sigkill")
    if not ok_k and kerr == "ESRCH" then
      pcall(vim.uv.kill, pid, "sigkill")
    end
  end
  close_handle(proc)
end

---Stop and clean up a worker's active `latex -ipc` + `dvipng --follow` daemon pair.
---@param worker table
local function stop_daemon(worker)
  local d = worker and worker.daemon
  if not d then
    return
  end
  worker.daemon = nil
  d.dead = true
  close_handle(d.boot_timer)
  d.boot_timer = nil
  close_handle(d.step_timer)
  d.step_timer = nil
  close_handle(d.poll_timer)
  d.poll_timer = nil
  close_handle(d.fs_event)
  d.fs_event = nil

  if d.tex_stdin and not d.tex_stdin:is_closing() then
    pcall(function()
      d.tex_stdin:write("QUIT\n")
    end)
  end
  close_handle(d.tex_stdin)
  close_handle(d.tex_stdout)
  close_handle(d.tex_stderr)
  close_handle(d.png_stdout)
  close_handle(d.png_stderr)
  kill_process_group(d.tex_pid, d.tex_proc)
  kill_process_group(d.png_pid, d.png_proc)
end

---Return whether draft IPC terminal preview is enabled (runtime override or config).
---@param cfg NuxifierConfig | nil
---@return boolean
function M.is_enabled(cfg)
  if runtime_override ~= nil then
    return runtime_override
  end
  local resolved_cfg = cfg or config.get()
  return resolved_cfg.draft_ipc ~= nil and resolved_cfg.draft_ipc.enabled == true
end

---Check whether the current session and host tools support displaying terminal draft previews.
---@param cfg NuxifierConfig | nil
---@return boolean
function M.can_display(cfg)
  local resolved_cfg = cfg or config.get()
  if vim.fn.executable("latex") ~= 1 or vim.fn.executable("dvipng") ~= 1 then
    return false
  end
  if #vim.api.nvim_list_uis() == 0 and not math_terminal.has_test_sink() then
    return false
  end
  local dcfg = resolved_cfg.draft_ipc or {}
  local proto = math_terminal.detect_protocol(dcfg.protocol or "auto")
  return proto ~= "none"
end

---Check whether a slice is compatible with `latex -ipc` + `dvipng` (no TikZ/PGF/PDF graphics/Beamer).
---@param project NuxifierProject
---@param slice_lines string[]
---@return boolean compatible
---@return string | nil reason
function M.is_slice_dvi_compatible(project, slice_lines)
  if type(project) ~= "table" or project.engine ~= "pdflatex" then
    return false, "draft_ipc requires pdflatex engine"
  end
  if vim.fn.executable("latex") ~= 1 or vim.fn.executable("dvipng") ~= 1 then
    return false, "latex or dvipng executable not found"
  end
  if type(slice_lines) ~= "table" or #slice_lines == 0 then
    return false, "empty slice"
  end

  local dvi_unsafe_envs = {
    tikzpicture = true,
    pgfpicture = true,
    axis = true,
    forest = true,
    minted = true,
    tcolorbox = true,
    frame = true,
  }

  for _, raw in ipairs(slice_lines) do
    local code = strip_tex_comment((type(raw) == "string" and raw:gsub("\r$", "")) or "")
    if code:find("\\", 1, true) then
      for env in code:gmatch("\\begin%s*{%s*([^}%s]+)%s*}") do
        if dvi_unsafe_envs[env] then
          return false, "DVI-incompatible environment: " .. env
        end
      end
      if code:find("\\includegraphics", 1, true) then
        local target = code:match("\\includegraphics%s*%b[]%s*{([^}]+)}")
          or code:match("\\includegraphics%s*{([^}]+)}")
          or ""
        local lower = vim.trim(target):lower()
        if
          lower == ""
          or vim.endswith(lower, ".pdf")
          or vim.endswith(lower, ".png")
          or vim.endswith(lower, ".jpg")
          or vim.endswith(lower, ".jpeg")
          or not lower:match("%.[%a]+$")
        then
          return false, "DVI-incompatible \\includegraphics target"
        end
      end
    end
  end

  return true, nil
end

---Boot a persistent `latex -ipc` + `dvipng --follow` daemon pair for vertical-mode paragraph/slice rendering.
---@param worker table
---@param ws NuxifierWorkspace
---@param draft_dir string
---@param pre { lines: string[], hash: string }
---@param main_aux_path string | nil
---@param aux_sig string
---@param dpi integer
---@param fg_hex string
---@param bg_hex string | nil
---@param on_ready fun(ok: boolean, err: string | nil)
local function start_daemon(worker, ws, draft_dir, pre, main_aux_path, aux_sig, dpi, fg_hex, bg_hex, on_ready)
  stop_daemon(worker)

  if not mkdir_p(draft_dir) then
    vim.schedule(function()
      on_ready(false, "failed to create draft_ipc directory")
    end)
    return
  end

  -- Clean stale page PNGs and old driver files.
  local scan = vim.uv.fs_scandir(draft_dir)
  if scan then
    while true do
      local name = vim.uv.fs_scandir_next(scan)
      if not name then
        break
      end
      if name:match("^p%d+%.png$") or name:match("^draft_driver%.") then
        pcall(vim.uv.fs_unlink, vim.fs.joinpath(draft_dir, name))
      end
    end
  end

  local slice_path = vim.fs.joinpath(draft_dir, "draft_slice.tex")
  if not write_file_sync(slice_path, "\\phantom{x}\n") then
    vim.schedule(function()
      on_ready(false, "failed to write warmup draft_slice.tex")
    end)
    return
  end

  local driver_lines = vim.deepcopy(pre.lines)
  table.insert(driver_lines, "\\nofiles")
  table.insert(driver_lines, "\\pagestyle{empty}")
  if type(main_aux_path) == "string" and main_aux_path ~= "" then
    table.insert(
      driver_lines,
      string.format(
        '\\AtBeginDocument{\\makeatletter\\InputIfFileExists{"\\detokenize{%s}"}{}{}\\makeatother}',
        normalize_abs(main_aux_path)
      )
    )
  end

  vim.list_extend(driver_lines, {
    "\\begin{document}",
    "\\makeatletter",
    "\\def\\nuxquit{QUIT }",
    "\\immediate\\write16{NUXIFIER_DRAFT_READY}",
    "\\loop",
    "  \\errorstopmode",
    "  \\read-1 to \\nuxtrig",
    "  \\ifx\\nuxtrig\\nuxquit\\else",
    "    \\nonstopmode",
    "    \\begingroup",
    "      \\setbox0=\\vbox{\\hsize=13cm \\linewidth=\\hsize \\columnwidth=\\hsize \\textwidth=\\hsize \\noindent\\ignorespaces\\input{draft_slice.tex}\\par}",
    "      \\dimen0=\\ht0 \\advance\\dimen0 by \\dp0",
    "      \\ifdim\\dimen0>0pt",
    "        \\ifdim\\wd0>0pt",
    "          \\shipout\\vbox{\\kern4pt\\hbox{\\kern4pt\\box0\\kern4pt}\\kern4pt}",
    "          \\immediate\\write16{NUXIFIER_DRAFT_SHIPPED:\\the\\c@page}",
    "          \\global\\advance\\c@page by 1\\relax",
    "        \\else",
    "          \\immediate\\write16{NUXIFIER_DRAFT_EMPTY}",
    "        \\fi",
    "      \\else",
    "        \\immediate\\write16{NUXIFIER_DRAFT_EMPTY}",
    "      \\fi",
    "    \\endgroup",
    "\\repeat",
    "\\makeatother",
    "\\end{document}",
  })

  local driver_path = vim.fs.joinpath(draft_dir, "draft_driver.tex")
  if not write_file_sync(driver_path, table.concat(driver_lines, "\n") .. "\n") then
    vim.schedule(function()
      on_ready(false, "failed to write draft_driver.tex")
    end)
    return
  end

  local tex_stdin = vim.uv.new_pipe(false)
  local tex_stdout = vim.uv.new_pipe(false)
  local tex_stderr = vim.uv.new_pipe(false)
  local env_list = build_uv_spawn_env(shadow.build_env(ws))

  local d = {
    hash = pre.hash,
    aux_sig = aux_sig,
    dpi = dpi,
    fg_hex = fg_hex,
    bg_hex = bg_hex or "",
    draft_dir = draft_dir,
    slice_path = slice_path,
    tex_stdin = tex_stdin,
    tex_stdout = tex_stdout,
    tex_stderr = tex_stderr,
    tex_proc = nil,
    tex_pid = nil,
    png_stdout = nil,
    png_stderr = nil,
    png_proc = nil,
    png_pid = nil,
    fs_event = nil,
    boot_timer = vim.uv.new_timer(),
    step_timer = nil,
    poll_timer = nil,
    out_buf = "",
    phase = "boot_ready",
    page_count = 0,
    on_step = nil,
    dead = false,
  }
  worker.daemon = d

  local boot_settled = false
  local function settle_boot(ok, err)
    if boot_settled then
      return
    end
    boot_settled = true
    close_handle(d.boot_timer)
    d.boot_timer = nil
    if not ok then
      stop_daemon(worker)
    end
    vim.schedule(function()
      on_ready(ok, err)
    end)
  end

  if d.boot_timer then
    d.boot_timer:start(BOOT_TIMEOUT_MS, 0, function()
      settle_boot(false, "draft_ipc boot timed out")
    end)
  end

  local function spawn_dvipng()
    local fg_rgb = hex_to_dvipng_rgb(fg_hex)
    local bg_arg = (type(bg_hex) == "string" and bg_hex ~= "") and hex_to_dvipng_rgb(bg_hex) or "Transparent"

    local png_stdout = vim.uv.new_pipe(false)
    local png_stderr = vim.uv.new_pipe(false)
    d.png_stdout = png_stdout
    d.png_stderr = png_stderr

    local png_handle, png_pid = vim.uv.spawn("dvipng", {
      args = {
        "--follow",
        "-q",
        "-T",
        "tight",
        "-D",
        tostring(dpi),
        "-bg",
        bg_arg,
        "-fg",
        fg_rgb,
        "-o",
        "p%d.png",
        "draft_driver.dvi",
      },
      cwd = draft_dir,
      env = env_list,
      detached = true,
      stdio = { nil, png_stdout, png_stderr },
    }, function()
      d.dead = true
    end)

    if not png_handle then
      settle_boot(false, "failed to spawn dvipng --follow")
      return
    end
    d.png_proc = png_handle
    d.png_pid = png_pid
    png_stdout:read_start(function() end)
    png_stderr:read_start(function() end)

    local p1_path = vim.fs.joinpath(draft_dir, "p1.png")
    local wait_timer = vim.uv.new_timer()
    d.poll_timer = wait_timer
    local ticks = 0
    wait_timer:start(4, 4, function()
      if d.dead then
        close_handle(wait_timer)
        d.poll_timer = nil
        settle_boot(false, "dvipng exited during draft warmup")
        return
      end
      ticks = ticks + 1
      local bytes = read_file_sync(p1_path)
      local w = math_renderer.parse_png_dimensions(bytes)
      if w then
        close_handle(wait_timer)
        d.poll_timer = nil
        pcall(vim.uv.fs_unlink, p1_path)
        d.phase = "idle"
        d.page_count = 1
        settle_boot(true, nil)
      elseif ticks > 500 then
        close_handle(wait_timer)
        d.poll_timer = nil
        settle_boot(false, "dvipng p1.png warmup timed out")
      end
    end)
  end

  local tex_handle, tex_pid = vim.uv.spawn("latex", {
    args = { "-ipc", "draft_driver.tex" },
    cwd = draft_dir,
    env = env_list,
    detached = true,
    stdio = { tex_stdin, tex_stdout, tex_stderr },
  }, function()
    d.dead = true
    if d.phase == "boot_ready" or d.phase == "boot_p1" then
      settle_boot(false, "latex -ipc exited during boot")
    elseif d.on_step then
      local cb = d.on_step
      d.on_step = nil
      vim.schedule(function()
        cb(false, nil, "latex -ipc exited unexpectedly")
      end)
    end
  end)

  if not tex_handle then
    settle_boot(false, "failed to spawn latex -ipc")
    return
  end

  d.tex_proc = tex_handle
  d.tex_pid = tex_pid
  tex_stderr:read_start(function() end)

  tex_stdout:read_start(function(read_err, chunk)
    if read_err or not chunk or d.dead then
      return
    end
    d.out_buf = d.out_buf .. chunk

    if d.phase == "boot_ready" then
      if d.out_buf:find("NUXIFIER_DRAFT_READY", 1, true) then
        d.out_buf = ""
        d.phase = "boot_p1"
        tex_stdin:write("GO\n")
      end
    elseif d.phase == "boot_p1" then
      if d.out_buf:find("NUXIFIER_DRAFT_SHIPPED:1", 1, true) then
        d.out_buf = ""
        d.phase = "boot_dvipng"
        spawn_dvipng()
      elseif d.out_buf:find("NUXIFIER_DRAFT_EMPTY", 1, true) then
        settle_boot(false, "draft warmup produced empty box")
      end
    elseif d.phase == "running" and d.on_step then
      local shipped_page = d.out_buf:match("NUXIFIER_DRAFT_SHIPPED:(%d+)")
      local is_empty = d.out_buf:find("NUXIFIER_DRAFT_EMPTY", 1, true) ~= nil
      if shipped_page or is_empty then
        d.out_buf = ""
        local cb = d.on_step
        d.on_step = nil
        d.phase = "idle"
        local pnum = shipped_page and tonumber(shipped_page) or nil
        if pnum then
          d.page_count = pnum
        end
        cb(true, pnum, nil)
      end
    end
  end)
end

---Execute a single slice render step on an idle daemon.
---@param worker table
---@param slice_tex string
---@param cb fun(ok: boolean, png_bytes: string | nil, w: integer | nil, h: integer | nil, pnum: integer | nil, err: string | nil)
local function run_step(worker, slice_tex, cb)
  local d = worker.daemon
  if not d or d.dead or d.phase ~= "idle" then
    vim.schedule(function()
      cb(false, nil, nil, nil, nil, "draft daemon not idle")
    end)
    return
  end

  if not write_file_sync(d.slice_path, slice_tex .. "\n") then
    vim.schedule(function()
      cb(false, nil, nil, nil, nil, "failed to write draft_slice.tex")
    end)
    return
  end

  local settled = false
  local function finish(ok, bytes, w, h, pnum, err_msg)
    if settled then
      return
    end
    settled = true
    close_handle(d.step_timer)
    d.step_timer = nil
    close_handle(d.poll_timer)
    d.poll_timer = nil
    close_handle(d.fs_event)
    d.fs_event = nil
    vim.schedule(function()
      cb(ok, bytes, w, h, pnum, err_msg)
    end)
  end

  d.step_timer = vim.uv.new_timer()
  if d.step_timer then
    d.step_timer:start(STEP_TIMEOUT_MS, 0, function()
      stop_daemon(worker)
      finish(false, nil, nil, nil, nil, "draft_ipc step timed out")
    end)
  end

  d.out_buf = ""
  d.phase = "running"
  d.on_step = function(step_ok, page_num, step_err)
    if not step_ok or not page_num then
      finish(false, nil, nil, nil, nil, step_err or "empty draft slice")
      return
    end

    local png_path = vim.fs.joinpath(d.draft_dir, string.format("p%d.png", page_num))

    local function try_read_png()
      if settled then
        return true
      end
      local bytes = read_file_sync(png_path)
      local w, h = math_renderer.parse_png_dimensions(bytes)
      if w and h and bytes then
        pcall(vim.uv.fs_unlink, png_path)
        finish(true, bytes, w, h, page_num, nil)
        return true
      end
      return false
    end

    if try_read_png() then
      return
    end

    local fse = vim.uv.new_fs_event()
    d.fs_event = fse
    if fse then
      pcall(function()
        fse:start(d.draft_dir, {}, function(_, fname)
          if not fname or fname == string.format("p%d.png", page_num) then
            try_read_png()
          end
        end)
      end)
    end

    local poll = vim.uv.new_timer()
    d.poll_timer = poll
    if poll then
      poll:start(2, 2, function()
        if d.dead then
          finish(false, nil, nil, nil, nil, "dvipng exited")
          return
        end
        try_read_png()
      end)
    end
  end

  d.tex_stdin:write("GO\n")
end

---Render a partial slice via persistent `latex -ipc` + `dvipng --follow`.
---@param project NuxifierProject
---@param ws NuxifierWorkspace
---@param slice NuxifierPartialSlice
---@param opts NuxifierDraftRenderOpts | nil
---@param on_done fun(result: NuxifierDraftRenderResult)
function M.render_slice(project, ws, slice, opts, on_done)
  local t0 = vim.uv.hrtime()
  local resolved_cfg = config.get()
  local dcfg = resolved_cfg.draft_ipc or {}
  local ropts = opts or {}

  local compat, reason = M.is_slice_dvi_compatible(project, slice and slice.lines or {})
  if not compat then
    vim.schedule(function()
      on_done({
        ok = false,
        png_bytes = nil,
        width_px = nil,
        height_px = nil,
        duration_ms = (vim.uv.hrtime() - t0) / 1e6,
        page_num = nil,
        dvi_incompatible = true,
        err = reason,
      })
    end)
    return
  end

  local dpi = ropts.dpi or dcfg.dpi or 160
  local max_pages = ropts.max_pages or dcfg.max_pages or 450
  local fg_hex, bg_hex_default = math_ui.resolve_colors()
  local use_fg = ropts.fg_hex or fg_hex
  local use_bg = ropts.bg_hex ~= nil and ropts.bg_hex or bg_hex_default

  local hash = project.project_hash
  local worker = workers[hash]
  if not worker then
    worker = { daemon = nil, busy = false, pending = nil }
    workers[hash] = worker
  end

  local slice_parts = {}
  if type(slice.counter_setup_line) == "string" and slice.counter_setup_line ~= "" then
    table.insert(slice_parts, slice.counter_setup_line)
  end
  for _, l in ipairs(slice.lines or {}) do
    table.insert(slice_parts, l)
  end
  local slice_tex = table.concat(slice_parts, "\n")

  local job = {
    project = project,
    ws = ws,
    slice_tex = slice_tex,
    dpi = dpi,
    max_pages = max_pages,
    fg_hex = use_fg,
    bg_hex = use_bg,
    t0 = t0,
    on_done = on_done,
  }

  local function execute(cur_job)
    worker.busy = true
    local pre = math_renderer.extract_math_preamble(cur_job.project, "dvi_ipc")
    local aux_candidate = vim.fs.joinpath(cur_job.ws.build_dir, cur_job.project.jobname .. ".aux")
    local aux_st = vim.uv.fs_stat(aux_candidate)
    local main_aux = (aux_st and aux_st.type == "file" and aux_st.size > 0) and aux_candidate or nil
    local aux_sig = stat_sig(aux_candidate)
    local draft_dir = normalize_abs(vim.fs.joinpath(cur_job.ws.base_dir, "draft_ipc"))

    local function complete_job(res)
      worker.busy = false
      local next_job = worker.pending
      worker.pending = nil
      pcall(cur_job.on_done, res)
      if next_job then
        execute(next_job)
      end
    end

    local function dispatch_on_daemon()
      run_step(worker, cur_job.slice_tex, function(ok, bytes, w, h, pnum, err_msg)
        if not ok then
          stop_daemon(worker)
        end
        complete_job({
          ok = ok == true,
          png_bytes = bytes,
          width_px = w,
          height_px = h,
          duration_ms = (vim.uv.hrtime() - cur_job.t0) / 1e6,
          page_num = pnum,
          dvi_incompatible = false,
          err = err_msg,
        })
      end)
    end

    local d = worker.daemon
    local need_boot = (d == nil)
      or d.dead
      or d.phase ~= "idle"
      or d.hash ~= pre.hash
      or d.aux_sig ~= aux_sig
      or d.dpi ~= cur_job.dpi
      or d.fg_hex ~= cur_job.fg_hex
      or d.bg_hex ~= (cur_job.bg_hex or "")
      or (d.page_count or 0) >= cur_job.max_pages

    if not need_boot then
      dispatch_on_daemon()
      return
    end

    start_daemon(
      worker,
      cur_job.ws,
      draft_dir,
      pre,
      main_aux,
      aux_sig,
      cur_job.dpi,
      cur_job.fg_hex,
      cur_job.bg_hex,
      function(ok_boot, boot_err)
        if not ok_boot then
          complete_job({
            ok = false,
            png_bytes = nil,
            width_px = nil,
            height_px = nil,
            duration_ms = (vim.uv.hrtime() - cur_job.t0) / 1e6,
            page_num = nil,
            dvi_incompatible = false,
            err = boot_err,
          })
          return
        end
        dispatch_on_daemon()
      end
    )
  end

  if worker.busy then
    local superseded = worker.pending
    worker.pending = job
    if superseded and type(superseded.on_done) == "function" then
      vim.schedule(function()
        superseded.on_done({
          ok = false,
          png_bytes = nil,
          width_px = nil,
          height_px = nil,
          duration_ms = 0,
          page_num = nil,
          err = "superseded",
        })
      end)
    end
    return
  end

  execute(job)
end

---Ensure the reusable scratch buffer for the terminal draft preview float exists.
---@return integer
local function ensure_float_buf()
  if ui_state.buf and vim.api.nvim_buf_is_valid(ui_state.buf) then
    return ui_state.buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = "nuxifierdraft"
  ui_state.buf = buf
  return buf
end

---Compute 0-indexed `(editor_row0, editor_col0)` for the draft preview float around `cursor_row`.
---@param parent_win integer
---@param cursor_row integer
---@param cols integer
---@param rows integer
---@param border string
---@param position "above" | "below"
---@return integer | nil row0
---@return integer | nil col0
---@return integer b_pad
local function compute_float_position(parent_win, cursor_row, cols, rows, border, position)
  if not vim.api.nvim_win_is_valid(parent_win) then
    return nil, nil, 0
  end
  local b_pad = (border ~= "none" and border ~= "") and 1 or 0
  local total_w = cols + 2 * b_pad
  local total_h = rows + 2 * b_pad

  local sp = vim.fn.screenpos(parent_win, cursor_row, 1)
  if not sp or sp.row <= 0 then
    return nil, nil, b_pad
  end

  local above_row0 = (sp.row - 1) - total_h
  local below_row0 = sp.row
  local max_row0 = math.max(0, (tonumber(vim.o.lines) or 24) - total_h - 1)
  local pum_open = vim.fn.pumvisible() == 1

  local chosen_row0
  if position == "below" and not pum_open then
    if below_row0 <= max_row0 then
      chosen_row0 = below_row0
    elseif above_row0 >= 0 then
      chosen_row0 = above_row0
    else
      chosen_row0 = math.max(0, max_row0)
    end
  else
    if above_row0 >= 0 then
      chosen_row0 = above_row0
    elseif not pum_open and below_row0 <= max_row0 then
      chosen_row0 = below_row0
    else
      chosen_row0 = 0
    end
  end

  local max_col0 = math.max(0, (tonumber(vim.o.columns) or 80) - total_w)
  local chosen_col0 = math.max(0, math.min((sp.col or 1) - 1, max_col0))
  return chosen_row0, chosen_col0, b_pad
end

---Populate float buffer cells for Kitty Unicode placeholders or blank padding.
---@param buf integer
---@param proto string
---@param image_id integer
---@param cols integer
---@param rows integer
local function populate_float_buffer(buf, proto, image_id, cols, rows)
  local lines
  if proto == "kitty_unicode" then
    lines = math_terminal.build_unicode_placeholder_lines(cols, rows)
    vim.api.nvim_set_hl(0, "NuxifierDraftUnicodeId", { fg = string.format("#%06x", image_id % 0x1000000) })
  else
    local blank = string.rep(" ", cols)
    lines = {}
    for r = 1, rows do
      lines[r] = blank
    end
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(buf, ui_ns, 0, -1)
  if proto == "kitty_unicode" then
    for r = 0, #lines - 1 do
      vim.api.nvim_buf_set_extmark(buf, ui_ns, r, 0, {
        end_col = #lines[r + 1],
        hl_group = "NuxifierDraftUnicodeId",
      })
    end
  end
end

---Show or update the floating terminal draft preview window with rendered PNG bytes.
---@param opts { parent_win: integer, cursor_row: integer, project_hash: string, png_bytes: string, width_px: integer, height_px: integer, content_hash: string, protocol: NuxifierGraphicsProtocol, max_width_cols: integer, max_height_rows: integer, position: "above" | "below", border: string, scratch_dir: string | nil, x11_padding: any }
---@return boolean shown
function M.show_png(opts)
  if not opts or not vim.api.nvim_win_is_valid(opts.parent_win) then
    return false
  end
  -- Never overlap or fight with inline math preview on X11 or terminal cells.
  if math_ui.get_state().visible then
    M.hide()
    return false
  end

  local proto = math_terminal.detect_protocol(opts.protocol)
  if proto == "none" then
    return false
  end

  local metrics = math_terminal.get_tty_metrics(false)
  local cols, rows = math_terminal.compute_box_cells(
    opts.width_px,
    opts.height_px,
    opts.max_width_cols,
    opts.max_height_rows,
    metrics
  )
  local border = opts.border or "rounded"
  local position = opts.position or "below"
  local r0, c0, b_pad = compute_float_position(opts.parent_win, opts.cursor_row, cols, rows, border, position)
  if not r0 or not c0 then
    M.hide()
    return false
  end

  local interior_r1 = r0 + 1 + b_pad
  local interior_c1 = c0 + 1 + b_pad
  local _, bg_hex = math_ui.resolve_colors()

  local same_image = ui_state.visible
    and ui_state.content_hash == opts.content_hash
    and ui_state.protocol == proto
    and ui_state.cols == cols
    and ui_state.rows == rows
    and ui_state.bg_hex == bg_hex

  local same_pos = same_image
    and ui_state.editor_row0 == r0
    and ui_state.editor_col0 == c0
    and ui_state.win
    and vim.api.nvim_win_is_valid(ui_state.win)

  ui_state.parent_win = opts.parent_win
  ui_state.project_hash = opts.project_hash

  if same_pos then
    return true
  end

  local prev_id = ui_state.image_id
  local next_id = same_image and prev_id or (IMAGE_ID_BASE + ((prev_id - IMAGE_ID_BASE + 1) % IMAGE_ID_SPAN))

  local buf = ensure_float_buf()
  populate_float_buffer(buf, proto, next_id, cols, rows)

  local update_cfg = {
    relative = "editor",
    row = r0,
    col = c0,
    width = cols,
    height = rows,
    border = border,
    focusable = false,
    zindex = 44,
  }

  local function open_fresh()
    local open_cfg = vim.tbl_extend("force", update_cfg, {
      style = "minimal",
      noautocmd = true,
    })
    local ok_w, w = pcall(vim.api.nvim_open_win, buf, false, open_cfg)
    if not ok_w or not w then
      return false
    end
    ui_state.win = w
    return true
  end

  if ui_state.win and vim.api.nvim_win_is_valid(ui_state.win) then
    if not pcall(vim.api.nvim_win_set_config, ui_state.win, update_cfg) then
      pcall(vim.api.nvim_win_close, ui_state.win, true)
      ui_state.win = nil
      if not open_fresh() then
        return false
      end
    end
  else
    if not open_fresh() then
      return false
    end
  end

  if #vim.api.nvim_list_uis() > 0 then
    pcall(vim.cmd, "redraw")
  end

  if ui_state.visible and not same_image and (proto == "kitty" or proto == "kitty_unicode") then
    math_terminal.clear(proto, prev_id)
  end

  ui_state.visible = true
  ui_state.protocol = proto
  ui_state.image_id = next_id
  ui_state.content_hash = opts.content_hash
  ui_state.editor_row0 = r0
  ui_state.editor_col0 = c0
  ui_state.interior_row1 = interior_r1
  ui_state.interior_col1 = interior_c1
  ui_state.cols = cols
  ui_state.rows = rows
  ui_state.border = border
  ui_state.position = position
  ui_state.bg_hex = bg_hex

  if same_image and proto == "kitty" then
    math_terminal.reposition_kitty("kitty", next_id, interior_r1, interior_c1, cols, rows)
    return true
  end
  if same_image and proto == "x11" then
    math_terminal.move_x11(interior_r1, interior_c1, cols, rows, opts.x11_padding)
    return true
  end

  math_terminal.display({
    protocol = proto,
    image_id = next_id,
    png_bytes = opts.png_bytes,
    width_px = opts.width_px,
    height_px = opts.height_px,
    screen_row = interior_r1,
    screen_col = interior_c1,
    cols = cols,
    rows = rows,
    bg_hex = bg_hex,
    x11_padding = opts.x11_padding,
    scratch_dir = opts.scratch_dir,
  })
  return true
end

---Hide the terminal draft preview float and clear its image overlay (keeping daemon warm).
function M.hide()
  req_seq = req_seq + 1
  close_handle(debounce_timer)
  debounce_timer = nil

  local had_win = ui_state.win ~= nil and vim.api.nvim_win_is_valid(ui_state.win)
  local had_ui = ui_state.visible or had_win

  if ui_state.visible and ui_state.protocol then
    -- Only clear X11 overlay if math_ui is not currently owning it.
    if ui_state.protocol ~= "x11" or not math_ui.get_state().visible then
      math_terminal.clear(ui_state.protocol, ui_state.image_id)
    end
  end
  ui_state.visible = false
  ui_state.content_hash = nil

  if had_win then
    pcall(vim.api.nvim_win_close, ui_state.win, true)
  end
  ui_state.win = nil

  if had_ui and #vim.api.nvim_list_uis() > 0 then
    pcall(vim.cmd, "redraw")
  end
end

---Schedule a debounced Insert-mode terminal draft preview for the paragraph at the cursor.
---@param project NuxifierProject
---@param bufnr integer
---@param cfg NuxifierConfig | nil
---@param on_done fun(shown: boolean) | nil
function M.schedule_preview(project, bufnr, cfg, on_done)
  local resolved_cfg = cfg or config.get()
  if not M.is_enabled(resolved_cfg) or not M.can_display(resolved_cfg) then
    if on_done then
      vim.schedule(function()
        on_done(false)
      end)
    end
    return
  end

  if not vim.api.nvim_buf_is_valid(bufnr) then
    if on_done then
      vim.schedule(function()
        on_done(false)
      end)
    end
    return
  end

  close_handle(debounce_timer)
  debounce_timer = nil

  local dcfg = resolved_cfg.draft_ipc or {}
  local delay_ms = math.max(0, dcfg.debounce_ms or 25)
  req_seq = req_seq + 1
  local my_seq = req_seq

  local function run_preview()
    if my_seq ~= req_seq then
      if on_done then
        on_done(false)
      end
      return
    end
    if not vim.api.nvim_buf_is_valid(bufnr) then
      M.hide()
      if on_done then
        on_done(false)
      end
      return
    end
    local win = vim.api.nvim_get_current_win()
    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= bufnr then
      M.hide()
      if on_done then
        on_done(false)
      end
      return
    end

    local math_mod = package.loaded["nuxifier.math"]
    if
      math_ui.get_state().visible
      or (type(math_mod) == "table" and type(math_mod.is_cursor_in_math) == "function" and math_mod.is_cursor_in_math(bufnr, "i"))
    then
      M.hide()
      if on_done then
        on_done(false)
      end
      return
    end

    local cursor_row = vim.api.nvim_win_get_cursor(win)[1]
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local buf_name = vim.api.nvim_buf_get_name(bufnr)
    local source_file = (buf_name ~= "") and normalize_abs(buf_name) or project.main_tex
    local slice = partial.find_enclosing_unit(lines, cursor_row, source_file, "paragraph", { bufnr = bufnr })
    if not slice or not M.is_slice_dvi_compatible(project, slice.lines) then
      M.hide()
      if on_done then
        on_done(false)
      end
      return
    end

    local ws = shadow.ensure(project, resolved_cfg)
    if not ws then
      if on_done then
        on_done(false)
      end
      return
    end

    local fg_hex, bg_hex = math_ui.resolve_colors()
    local proto = math_terminal.detect_protocol(dcfg.protocol or "auto")
    local render_bg = (proto == "sixel") and bg_hex or nil
    local dpi = dcfg.dpi or 160

    M.render_slice(project, ws, slice, {
      dpi = dpi,
      fg_hex = fg_hex,
      bg_hex = render_bg,
      max_pages = dcfg.max_pages or 450,
    }, function(res)
      if my_seq ~= req_seq then
        if on_done then
          on_done(false)
        end
        return
      end
      if not res.ok or not res.png_bytes or not res.width_px or not res.height_px then
        if on_done then
          on_done(false)
        end
        return
      end
      if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= bufnr then
        M.hide()
        if on_done then
          on_done(false)
        end
        return
      end

      local content_hash = vim.fn.sha256(
        table.concat({
          fg_hex,
          bg_hex,
          tostring(dpi),
          table.concat(slice.lines, "\n"),
        }, "|")
      )

      local shown = M.show_png({
        parent_win = win,
        cursor_row = cursor_row,
        project_hash = project.project_hash,
        png_bytes = res.png_bytes,
        width_px = res.width_px,
        height_px = res.height_px,
        content_hash = content_hash,
        protocol = dcfg.protocol or "auto",
        max_width_cols = dcfg.max_width_cols or 80,
        max_height_rows = dcfg.max_height_rows or 24,
        position = dcfg.position or "below",
        border = dcfg.border or "rounded",
        scratch_dir = vim.fs.joinpath(ws.base_dir, "draft_ipc"),
        x11_padding = resolved_cfg.math_preview and resolved_cfg.math_preview.x11_padding or "auto",
      })
      if on_done then
        on_done(shown)
      end
    end)
  end

  if delay_ms == 0 then
    run_preview()
    return
  end

  local timer = vim.uv.new_timer()
  debounce_timer = timer
  if timer then
    timer:start(delay_ms, 0, function()
      close_handle(timer)
      vim.schedule(function()
        if debounce_timer == timer then
          debounce_timer = nil
        end
        run_preview()
      end)
    end)
  else
    run_preview()
  end
end

---Toggle terminal draft IPC preview on/off for the current session.
---@return boolean enabled
function M.toggle()
  local next_val = not M.is_enabled()
  runtime_override = next_val
  if not next_val then
    M.hide()
  end
  return next_val
end

---Return a snapshot of the draft preview UI and daemon state (for status and tests).
---@param project_hash string | nil
---@return table
function M.get_state(project_hash)
  local w = project_hash and workers[project_hash] or nil
  local d = w and w.daemon or nil
  return {
    enabled = M.is_enabled(),
    visible = ui_state.visible,
    win = ui_state.win,
    protocol = ui_state.protocol,
    image_id = ui_state.image_id,
    cols = ui_state.cols,
    rows = ui_state.rows,
    daemon_alive = d ~= nil and not d.dead,
    daemon_phase = d and d.phase or nil,
    daemon_pages = d and d.page_count or 0,
  }
end

---Stop the persistent daemon for `project_hash` and hide UI if owned by it.
---@param project_hash string
function M.stop(project_hash)
  local worker = workers[project_hash]
  if worker then
    workers[project_hash] = nil
    worker.pending = nil
    stop_daemon(worker)
  end
  if ui_state.project_hash == project_hash then
    M.hide()
  end
end

---Stop all daemons and clean up UI buffers and timers.
function M.shutdown()
  M.hide()
  for hash, worker in pairs(workers) do
    workers[hash] = nil
    worker.pending = nil
    stop_daemon(worker)
  end
  if ui_state.buf and vim.api.nvim_buf_is_valid(ui_state.buf) then
    pcall(vim.api.nvim_buf_delete, ui_state.buf, { force = true })
  end
  ui_state.buf = nil
end

---Reset all runtime state and daemons (intended for tests).
function M.reset()
  M.shutdown()
  runtime_override = nil
  req_seq = 0
end

return M
