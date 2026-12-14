---Prewarmed standby TeX worker pool paused at `\read-1` for ultra-low-latency draft builds.

local config = require("nuxifier.config")
local preamble = require("nuxifier.preamble")
local shadow = require("nuxifier.shadow")

---@class NuxifierWarmContext
---@field engine NuxifierResolvedEngine
---@field key string Composite invalidation key (engine, fmt, preamble, aux, synctex, flags).
---@field preamble_sig string Hash of preamble lines and local dependencies (for poison tracking).
---@field doc_start integer 1-indexed line of `\begin{document}`.
---@field doc_end integer | nil 1-indexed line of `\end{document}`.
---@field used_fmt boolean
---@field fmt_path string | nil
---@field skip_padding boolean
---@field split_line integer
---@field tail_lines string[]
---@field raw_preamble_lines string[]
---@field main_aux_path string | nil
---@field synctex_flag string | nil
---@field expected_synctex_ext ".synctex" | ".synctex.gz" | nil
---@field skipped_synctex boolean
---@field draft_uncompressed_pdf boolean
---@field shell_escape boolean
---@field preload_fonts boolean
---@field preload_pdfxform boolean
---@field include_targets string[] | nil

local M = {}

local DIR_MODE = 448 -- 0700
local FILE_MODE = 420 -- 0644
local READY_MARKER = "NUXIFIER_WARM_READY"

---@type table<string, { project_hash: string, slots: table<integer, table | nil>, next_slot: integer }>
local pools = {}

---@type table<string, table<string, string>>
local poisoned = {}

---@type table<string, table<string, boolean>>
local verified = {}

---@type (fun(project_hash: string, ready: boolean)) | nil
local state_listener = nil

---Safely stop and close a libuv handle.
---@param handle uv.uv_handle_t | nil
local function close_handle(handle)
  if not handle then
    return
  end
  if not handle:is_closing() then
    if handle.stop then
      pcall(handle.stop, handle)
    end
    pcall(handle.close, handle)
  end
end

---Normalize a path to a clean absolute path.
---@param path string
---@return string
local function normalize_abs(path)
  local abs = path
  if not vim.startswith(abs, "/") then
    abs = vim.fn.fnamemodify(abs, ":p")
  end
  return vim.fs.normalize(abs)
end

---Create a directory and any missing ancestors via vim.uv.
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

---Synchronously write a small file (used on /dev/shm right before dispatching GO\n).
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

---Hash an array of strings safely via vim.fn.sha256 without NUL-byte errors.
---@param chunks string[]
---@return string
local function sha256_chunks(chunks)
  local encoded = {}
  for _, chunk in ipairs(chunks) do
    local safe = tostring(chunk):gsub("\\", "\\\\"):gsub("%z", "\\x00")
    table.insert(encoded, string.format("%d:%s", #safe, safe))
  end
  return vim.fn.sha256(table.concat(encoded, "|"))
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

---Strip an unescaped TeX comment from a line.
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

---Locate 1-indexed `\begin{document}` and `\end{document}` lines quickly.
---@param lines string[]
---@return integer | nil doc_start
---@return integer | nil doc_end
local function find_doc_bounds(lines)
  local doc_start = nil
  local doc_end = nil
  for i, raw in ipairs(lines or {}) do
    if type(raw) == "string" then
      if not doc_start and raw:find("\\begin", 1, true) then
        local code = strip_tex_comment(raw:gsub("\r$", ""))
        if code:find("\\begin%s*{%s*document%s*}") then
          doc_start = i
        end
      elseif doc_start and raw:find("\\end", 1, true) then
        local code = strip_tex_comment(raw:gsub("\r$", ""))
        if code:find("\\end%s*{%s*document%s*}") then
          doc_end = i
          break
        end
      end
    end
  end
  return doc_start, doc_end
end

---Build the single-line TeX hook importing main.aux (and biblatex companion main.bbl) read-only.
---@param main_aux_path string
---@return string
local function build_aux_import_line(main_aux_path)
  local norm_aux = normalize_abs(main_aux_path)
  local aux_import = string.format(
    '\\AtBeginDocument{\\makeatletter\\InputIfFileExists{"\\detokenize{%s}"}{}{}\\makeatother}',
    norm_aux
  )
  if norm_aux:lower():sub(-4) == ".aux" then
    local base_path = norm_aux:sub(1, -5)
    local bbl_path = base_path .. ".bbl"
    local bbl_hook = string.format(
      '\\@ifundefined{blx@bblfile}{}{\\def\\blx@bblfile{\\blx@secinit\\begingroup\\blx@bblstart\\blx@ifsigned{"\\detokenize{%s}"}{bbl}{\\InputIfFileExists{"\\detokenize{%s}"}{\\global\\toggletrue{blx@bbldone}}{}}{}\\blx@bblend\\endgroup\\csnumgdef{blx@labelnumber@\\the\\c@refsection}{0}}}',
      base_path,
      bbl_path
    )
    return "\\makeatletter" .. aux_import .. bbl_hook .. "\\makeatother"
  end
  return aux_import
end

---Check whether `project_hash` currently has at least one ready slot (optionally matching `key`).
---@param project_hash string
---@param expected_key string | nil
---@return boolean
function M.is_ready(project_hash, expected_key)
  local pool = pools[project_hash]
  if not pool then
    return false
  end
  for i = 1, 2 do
    local slot = pool.slots[i]
    if slot and slot.state == "ready" and not slot.exited then
      if expected_key == nil or slot.key == expected_key then
        return true
      end
    end
  end
  return false
end

---Notify listener about readiness changes for `project_hash`.
---@param project_hash string
local function notify_ready(project_hash)
  if type(state_listener) == "function" then
    pcall(state_listener, project_hash, M.is_ready(project_hash))
  end
end

---Register a listener notified when warm worker readiness changes for a project.
---@param listener (fun(project_hash: string, ready: boolean)) | nil
function M.set_state_listener(listener)
  state_listener = listener
end

---Check whether the warm worker is enabled for `(project, cfg)`.
---@param project NuxifierProject
---@param cfg NuxifierConfig | nil
---@return boolean
function M.is_enabled(project, cfg)
  local resolved_cfg = cfg or config.get()
  local wcfg = resolved_cfg.warm_worker
  if type(wcfg) ~= "table" or wcfg.enabled ~= true then
    return false
  end
  if type(project) ~= "table" or type(project.engine) ~= "string" or project.engine == "" then
    return false
  end
  local allowed = false
  for _, eng in ipairs(wcfg.engines or {}) do
    if eng == project.engine then
      allowed = true
      break
    end
  end
  if not allowed then
    return false
  end
  return vim.fn.executable(project.engine) == 1
end

---Return whether `(project_hash, preamble_sig)` has been poisoned for warm workers.
---@param project_hash string
---@param preamble_sig string
---@return boolean
function M.is_poisoned(project_hash, preamble_sig)
  local p = poisoned[project_hash]
  return p ~= nil and p[preamble_sig] ~= nil
end

---Mark `(project_hash, preamble_sig)` as poisoned so warm workers are skipped for this preamble.
---@param project_hash string
---@param preamble_sig string
---@param reason string | nil
function M.mark_poisoned(project_hash, preamble_sig, reason)
  if type(project_hash) ~= "string" or project_hash == "" or type(preamble_sig) ~= "string" or preamble_sig == "" then
    return
  end
  poisoned[project_hash] = poisoned[project_hash] or {}
  poisoned[project_hash][preamble_sig] = (type(reason) == "string" and reason ~= "") and reason
    or "warm worker failed"
  if verified[project_hash] then
    verified[project_hash][preamble_sig] = nil
  end
end

---Clear poisoned warm worker signatures for `project_hash` (or all if nil).
---@param project_hash string | nil
function M.clear_poison(project_hash)
  if project_hash == nil then
    poisoned = {}
    verified = {}
    return
  end
  poisoned[project_hash] = nil
  verified[project_hash] = nil
end

---Mark `(project_hash, preamble_sig)` as verified after a clean warm compile.
---@param project_hash string
---@param preamble_sig string
function M.mark_verified(project_hash, preamble_sig)
  if type(project_hash) ~= "string" or type(preamble_sig) ~= "string" then
    return
  end
  verified[project_hash] = verified[project_hash] or {}
  verified[project_hash][preamble_sig] = true
end

---Return whether `(project_hash, preamble_sig)` has completed at least one clean warm compile.
---@param project_hash string
---@param preamble_sig string
---@return boolean
function M.is_verified(project_hash, preamble_sig)
  local v = verified[project_hash]
  return v ~= nil and v[preamble_sig] == true
end

---Resolve the effective draft SyncTeX flag matching compiler.lua edit builds.
---@param cfg NuxifierConfig
---@param in_insert boolean
---@return string | nil flag
---@return ".synctex" | ".synctex.gz" | nil ext
---@return boolean skipped
local function resolve_draft_synctex(cfg, in_insert)
  if cfg.synctex and cfg.synctex.enabled == false then
    return nil, nil, false
  end
  local mode = cfg.compiler and cfg.compiler.draft_synctex or "uncompressed"
  if mode == "off" and in_insert then
    return "-synctex=0", nil, true
  elseif mode == "uncompressed" then
    return "-synctex=-1", ".synctex", false
  end
  return "-synctex=1", ".synctex.gz", false
end

---Build a warm-worker context and invalidation key for `(project, ws, main_lines, plan, ...)`.
---@param project NuxifierProject
---@param ws NuxifierWorkspace
---@param main_lines string[]
---@param plan NuxifierPreamblePlan | nil
---@param fmt_path string | nil
---@param skip_padding boolean
---@param cfg NuxifierConfig
---@param opts { in_insert?: boolean, include_targets?: string[] } | nil
---@return NuxifierWarmContext | nil
function M.build_context(project, ws, main_lines, plan, fmt_path, skip_padding, cfg, opts)
  if not M.is_enabled(project, cfg) or type(main_lines) ~= "table" or #main_lines == 0 then
    return nil
  end
  local doc_start, doc_end = find_doc_bounds(main_lines)
  if not doc_start or doc_start <= 1 then
    return nil
  end

  local raw_preamble_lines = {}
  for i = 1, doc_start - 1 do
    raw_preamble_lines[i] = (main_lines[i] or ""):gsub("\r$", "")
  end

  local wcfg = cfg.warm_worker or {}
  local ccfg = cfg.compiler or {}
  local used_fmt = (type(fmt_path) == "string" and fmt_path ~= "" and vim.uv.fs_stat(fmt_path) ~= nil)
  local eff_fmt_path = used_fmt and normalize_abs(fmt_path) or nil
  local eff_skip_padding = used_fmt and (skip_padding == true)
  local split_line = (plan and plan.supported and type(plan.split_line) == "number") and plan.split_line or doc_start
  local tail_lines = (plan and type(plan.tail_lines) == "table") and plan.tail_lines or {}

  -- Build preamble signature covering raw preamble lines and local dependencies (handles dirty buffers & disk).
  local sig_chunks = {
    "nuxifier-warm-v1",
    project.engine,
    (plan and plan.hash) or "",
  }
  for _, l in ipairs(raw_preamble_lines) do
    table.insert(sig_chunks, l)
  end
  local deps = (plan and plan.supported and plan.dependencies)
    or preamble.collect_dependencies(project.root_dir, raw_preamble_lines)
  for _, dep in ipairs(deps or {}) do
    table.insert(sig_chunks, dep)
    local dep_lines, dep_dirty = shadow.get_loaded_buffer_lines(dep)
    if dep_dirty and dep_lines then
      table.insert(sig_chunks, "dirty:" .. table.concat(dep_lines, "\n"))
    else
      table.insert(sig_chunks, "stat:" .. stat_sig(dep))
    end
  end
  local preamble_sig = sha256_chunks(sig_chunks)

  local main_aux_candidate = vim.fs.joinpath(ws.build_dir, project.jobname .. ".aux")
  local main_bbl_candidate = vim.fs.joinpath(ws.build_dir, project.jobname .. ".bbl")
  local aux_st = vim.uv.fs_stat(main_aux_candidate)
  local main_aux_path = (aux_st and aux_st.type == "file" and aux_st.size > 0) and main_aux_candidate or nil
  local aux_sig = stat_sig(main_aux_candidate) .. "|" .. stat_sig(main_bbl_candidate)

  local in_insert = (opts and opts.in_insert == true) or false
  local synctex_flag, expected_ext, skipped_synctex = resolve_draft_synctex(cfg, in_insert)
  local draft_uncompressed = ccfg.draft_uncompressed_pdf == true
  local shell_escape = ccfg.shell_escape == true
  local preload_fonts = wcfg.preload_fonts ~= false
  local preload_pdfxform = wcfg.preload_pdfxform ~= false

  local key = sha256_chunks({
    project.engine,
    eff_fmt_path or "",
    stat_sig(eff_fmt_path),
    tostring(eff_skip_padding),
    tostring(split_line),
    preamble_sig,
    aux_sig,
    synctex_flag or "",
    tostring(draft_uncompressed),
    tostring(shell_escape),
    tostring(preload_fonts),
    tostring(preload_pdfxform),
  })

  ---@type NuxifierWarmContext
  return {
    engine = project.engine,
    key = key,
    preamble_sig = preamble_sig,
    doc_start = doc_start,
    doc_end = doc_end,
    used_fmt = used_fmt,
    fmt_path = eff_fmt_path,
    skip_padding = eff_skip_padding,
    split_line = split_line,
    tail_lines = tail_lines,
    raw_preamble_lines = raw_preamble_lines,
    main_aux_path = main_aux_path,
    synctex_flag = synctex_flag,
    expected_synctex_ext = expected_ext,
    skipped_synctex = skipped_synctex,
    draft_uncompressed_pdf = draft_uncompressed,
    shell_escape = shell_escape,
    preload_fonts = preload_fonts,
    preload_pdfxform = preload_pdfxform,
    include_targets = opts and opts.include_targets or nil,
  }
end

---Extract padded full-document body lines for `warm_body.tex` preserving exact 1-to-1 line numbers (`line_offset = 0`).
---@param main_lines string[]
---@param doc_start integer
---@param doc_end integer | nil
---@return string[] | nil
function M.build_full_body_lines(main_lines, doc_start, doc_end)
  if type(main_lines) ~= "table" or type(doc_start) ~= "number" or doc_start < 1 or not doc_end or doc_end <= doc_start then
    return nil
  end

  -- Guard against non-whitespace code sharing the same line as \begin{document} or \end{document}.
  local start_code = strip_tex_comment((main_lines[doc_start] or ""):gsub("\r$", ""))
  local _, bs_end = start_code:find("\\begin%s*{%s*document%s*}")
  if bs_end and vim.trim(start_code:sub(bs_end + 1)) ~= "" then
    return nil
  end
  local end_code = strip_tex_comment((main_lines[doc_end] or ""):gsub("\r$", ""))
  local be_start = end_code:find("\\end%s*{%s*document%s*}")
  if be_start and vim.trim(end_code:sub(1, be_start - 1)) ~= "" then
    return nil
  end

  local out = {}
  for i = 1, doc_start do
    out[i] = "%"
  end
  for i = doc_start + 1, doc_end - 1 do
    out[i] = (main_lines[i] or ""):gsub("\r$", "")
  end
  return out
end

---Build body lines and signed `line_offset` for a partial slice inside `warm_body.tex`.
---@param slice NuxifierPartialSlice
---@return string[] body_lines
---@return integer line_offset
function M.build_partial_body_lines(slice)
  local out = {}
  if type(slice.counter_setup_line) == "string" and slice.counter_setup_line ~= "" then
    table.insert(out, slice.counter_setup_line)
  end
  local start_idx = #out + 1
  for _, line in ipairs(slice.lines or {}) do
    table.insert(out, (type(line) == "string" and line:gsub("\r$", "")) or "")
  end
  local line_offset = start_idx - slice.start_line
  return out, line_offset
end

---Build the contents of `warm_driver.tex` for `ctx`.
---@param ctx NuxifierWarmContext
---@return string
local function build_driver_source(ctx)
  local out = {}
  if ctx.used_fmt and ctx.skip_padding then
    table.insert(out, "%")
    table.insert(out, "\\endofdump")
    for _, l in ipairs(ctx.tail_lines or {}) do
      table.insert(out, l)
    end
  elseif ctx.used_fmt and not ctx.skip_padding and ctx.split_line > 1 then
    local split = math.min(ctx.split_line, #ctx.raw_preamble_lines + 1)
    for _ = 1, split - 1 do
      table.insert(out, "%")
    end
    for i = split, #ctx.raw_preamble_lines do
      table.insert(out, ctx.raw_preamble_lines[i])
    end
  else
    for _, l in ipairs(ctx.raw_preamble_lines or {}) do
      table.insert(out, l)
    end
  end

  if ctx.draft_uncompressed_pdf then
    if ctx.engine == "pdflatex" then
      table.insert(out, "\\pdfcompresslevel=0\\pdfobjcompresslevel=0")
    elseif ctx.engine == "lualatex" then
      table.insert(out, "\\pdfvariable compresslevel 0\\pdfvariable objcompresslevel 0")
    end
  end

  table.insert(out, "\\nofiles")

  if ctx.main_aux_path then
    table.insert(out, build_aux_import_line(ctx.main_aux_path))
  end

  table.insert(out, "\\begin{document}")

  if ctx.preload_fonts or ctx.preload_pdfxform then
    local xform_cmd = ""
    if ctx.preload_pdfxform then
      if ctx.engine == "pdflatex" then
        xform_cmd = "\\immediate\\pdfxform0"
      elseif ctx.engine == "lualatex" then
        xform_cmd = "\\saveboxresource0"
      end
    end
    local box_body = ctx.preload_fonts
        and "A\\textbf{B}\\textit{C}$x_1^2+\\sum\\int\\alpha\\ifdefined\\mathbb\\mathbb{R}\\fi\\ifdefined\\mathcal\\mathcal{F}\\fi$"
      or "A"
    table.insert(
      out,
      string.format(
        "\\makeatletter\\@ifclassloaded{beamer}{}{\\@ifclassloaded{standalone}{}{\\setbox0=\\hbox{%s}%s}}\\makeatother",
        box_body,
        xform_cmd
      )
    )
  end

  table.insert(out, "\\immediate\\write16{" .. READY_MARKER .. "}")
  table.insert(out, "\\begingroup\\endlinechar=-1\\global\\read-1 to \\nuxgo\\endgroup")
  table.insert(out, "\\def\\nuxquit{QUIT}")
  table.insert(out, "\\ifx\\nuxgo\\nuxquit\\expandafter\\end\\fi")
  table.insert(out, "\\nonstopmode")
  table.insert(out, "\\input{warm_body.tex}")
  table.insert(out, "\\end{document}")

  return table.concat(out, "\n") .. "\n"
end

---Terminate a slot's detached process group safely.
---@param slot table
---@param immediate boolean | nil
---@param grace_ms integer | nil
local function kill_slot(slot, immediate, grace_ms)
  if not slot then
    return
  end
  slot.cancelled = true
  close_handle(slot.boot_timer)
  slot.boot_timer = nil
  close_handle(slot.idle_timer)
  slot.idle_timer = nil
  close_handle(slot.run_timer)
  slot.run_timer = nil

  if slot.exited then
    slot.state = "dead"
    return
  end

  if slot.state == "ready" and slot.proc and not immediate then
    pcall(function()
      slot.proc:write("QUIT\n")
      slot.proc:write(nil)
    end)
  end

  slot.state = "dead"
  local pid = slot.pid
  if type(pid) ~= "number" or pid <= 1 then
    return
  end

  if immediate then
    slot.kill_initiated = true
    close_handle(slot.grace_timer)
    slot.grace_timer = nil
    local ok_k, _, kerr = vim.uv.kill(-pid, "sigkill")
    if not ok_k and kerr == "ESRCH" then
      pcall(vim.uv.kill, pid, "sigkill")
    end
    return
  end

  if slot.kill_initiated then
    return
  end
  slot.kill_initiated = true

  local ok_t, _, terr = vim.uv.kill(-pid, "sigterm")
  if not ok_t and terr == "ESRCH" then
    pcall(vim.uv.kill, pid, "sigterm")
  end

  local g_ms = math.max(0, grace_ms or 100)
  if g_ms == 0 then
    if not slot.exited then
      local ok_k, _, kerr = vim.uv.kill(-pid, "sigkill")
      if not ok_k and kerr == "ESRCH" then
        pcall(vim.uv.kill, pid, "sigkill")
      end
    end
    return
  end

  local gtimer = vim.uv.new_timer()
  if not gtimer then
    return
  end
  slot.grace_timer = gtimer
  gtimer:start(g_ms, 0, function()
    close_handle(gtimer)
    if slot.grace_timer == gtimer then
      slot.grace_timer = nil
    end
    if not slot.exited and type(slot.pid) == "number" and slot.pid > 1 then
      local ok_k, _, kerr = vim.uv.kill(-slot.pid, "sigkill")
      if not ok_k and kerr == "ESRCH" then
        pcall(vim.uv.kill, slot.pid, "sigkill")
      end
    end
  end)
end

---Get or create the pool entry for `project_hash`.
---@param project_hash string
---@return { project_hash: string, slots: table<integer, table | nil>, next_slot: integer }
local function ensure_pool(project_hash)
  local pool = pools[project_hash]
  if not pool then
    pool = {
      project_hash = project_hash,
      slots = { [1] = nil, [2] = nil },
      next_slot = 1,
    }
    pools[project_hash] = pool
  end
  return pool
end

---Reset a slot's idle TTL reaper timer.
---@param pool table
---@param slot_idx integer
---@param slot table
---@param idle_ttl_ms integer
local function arm_idle_timer(pool, slot_idx, slot, idle_ttl_ms)
  close_handle(slot.idle_timer)
  slot.idle_timer = nil
  if type(idle_ttl_ms) ~= "number" or idle_ttl_ms <= 0 then
    return
  end
  local itimer = vim.uv.new_timer()
  if not itimer then
    return
  end
  slot.idle_timer = itimer
  itimer:start(idle_ttl_ms, 0, function()
    close_handle(itimer)
    vim.schedule(function()
      if slot.idle_timer == itimer then
        slot.idle_timer = nil
      end
      if slot.state == "ready" and not slot.exited then
        kill_slot(slot, false, 100)
        if pool.slots[slot_idx] == slot then
          pool.slots[slot_idx] = nil
        end
        notify_ready(pool.project_hash)
      end
    end)
  end)
end

---Spawn a standby TeX worker in a free slot (`warm_a` or `warm_b`) for `ctx`.
---@param project NuxifierProject
---@param ws NuxifierWorkspace
---@param ctx NuxifierWarmContext
---@param cfg NuxifierConfig | nil
---@return boolean started
function M.prewarm(project, ws, ctx, cfg)
  local resolved_cfg = cfg or config.get()
  if not ctx or not M.is_enabled(project, resolved_cfg) then
    return false
  end
  if M.is_poisoned(project.project_hash, ctx.preamble_sig) then
    return false
  end

  local pool = ensure_pool(project.project_hash)
  local wcfg = resolved_cfg.warm_worker or {}
  local boot_timeout_ms = wcfg.boot_timeout_ms or 15000
  local idle_ttl_ms = wcfg.idle_ttl_ms or 300000
  local grace_ms = (resolved_cfg.compiler and resolved_cfg.compiler.cancel_grace_ms) or 150

  -- If a slot is already ready or warming with the exact same key, keep it (and refresh idle TTL).
  for i = 1, 2 do
    local s = pool.slots[i]
    if s and not s.exited and (s.state == "ready" or s.state == "warming") then
      if s.key == ctx.key then
        if s.state == "ready" then
          arm_idle_timer(pool, i, s, idle_ttl_ms)
        end
        return true
      else
        -- Stale standby worker: shut it down cleanly.
        kill_slot(s, false, grace_ms)
        pool.slots[i] = nil
      end
    end
  end

  -- Pick a non-running slot index.
  local chosen_idx = nil
  for offset = 0, 1 do
    local idx = ((pool.next_slot - 1 + offset) % 2) + 1
    local existing = pool.slots[idx]
    if not existing or existing.state ~= "running" then
      chosen_idx = idx
      break
    end
  end
  if not chosen_idx then
    return false
  end
  pool.next_slot = (chosen_idx % 2) + 1

  local existing = pool.slots[chosen_idx]
  if existing and not existing.exited then
    kill_slot(existing, false, grace_ms)
  end

  local slot_name = (chosen_idx == 1) and "warm_a" or "warm_b"
  local slot_dir = normalize_abs(vim.fs.joinpath(ws.base_dir, "warm", slot_name))
  if not mkdir_p(slot_dir) then
    return false
  end

  -- Remove stale outputs from prior runs in this slot so a failure can never reuse old PDFs.
  for _, name in ipairs({ "warm.pdf", "warm.synctex", "warm.synctex.gz", "warm.log", "warm_body.tex" }) do
    pcall(vim.uv.fs_unlink, vim.fs.joinpath(slot_dir, name))
  end

  -- Mirror read-only auxiliary TOC/LOF/LOT files if present so \tableofcontents stays accurate.
  for _, ext in ipairs({ ".toc", ".lof", ".lot" }) do
    local src_aux = vim.fs.joinpath(ws.build_dir, project.jobname .. ext)
    local dst_aux = vim.fs.joinpath(slot_dir, "warm" .. ext)
    local st = vim.uv.fs_stat(src_aux)
    if st and st.type == "file" and st.size > 0 then
      pcall(vim.uv.fs_copyfile, src_aux, dst_aux)
    else
      pcall(vim.uv.fs_unlink, dst_aux)
    end
  end

  if type(ctx.include_targets) == "table" and #ctx.include_targets > 0 then
    shadow.ensure_include_dirs({ build_dir = slot_dir, root_dir = ws.root_dir }, ctx.include_targets)
  end

  local driver_tex = vim.fs.joinpath(slot_dir, "warm_driver.tex")
  local body_tex = vim.fs.joinpath(slot_dir, "warm_body.tex")
  local pdf_path = vim.fs.joinpath(slot_dir, "warm.pdf")
  local log_path = vim.fs.joinpath(slot_dir, "warm.log")

  local driver_source = build_driver_source(ctx)
  if not write_file_sync(driver_tex, driver_source) then
    return false
  end

  local cmd = { ctx.engine }
  if ctx.used_fmt and ctx.fmt_path then
    table.insert(cmd, "-fmt=" .. ctx.fmt_path)
  end
  if ctx.synctex_flag then
    table.insert(cmd, ctx.synctex_flag)
  end
  table.insert(cmd, "-interaction=scrollmode")
  table.insert(cmd, "-file-line-error")
  table.insert(cmd, "-halt-on-error")
  if ctx.shell_escape then
    table.insert(cmd, "-shell-escape")
  end
  table.insert(cmd, "-jobname=warm")
  table.insert(cmd, "-output-directory=" .. slot_dir)
  table.insert(cmd, driver_tex)

  local slot = {
    name = slot_name,
    dir = slot_dir,
    driver_tex = driver_tex,
    body_tex = body_tex,
    pdf_path = pdf_path,
    log_path = log_path,
    state = "warming",
    key = ctx.key,
    preamble_sig = ctx.preamble_sig,
    used_fmt = ctx.used_fmt == true,
    expected_synctex_ext = ctx.expected_synctex_ext,
    skipped_synctex = ctx.skipped_synctex == true,
    proc = nil,
    pid = nil,
    boot_timer = nil,
    idle_timer = nil,
    run_timer = nil,
    grace_timer = nil,
    on_run_done = nil,
    stdout_chunks = {},
    stderr_chunks = {},
    ready_tail = "",
    cancelled = false,
    timed_out = false,
    kill_initiated = false,
    exited = false,
  }
  pool.slots[chosen_idx] = slot

  local env = shadow.build_env(ws)
  local ok_spawn, proc_or_err = pcall(vim.system, cmd, {
    cwd = slot_dir,
    env = env,
    stdin = true,
    detach = true,
    stdout = function(_, data)
      if not data or data == "" then
        return
      end
      table.insert(slot.stdout_chunks, data)
      if slot.state == "warming" then
        local combined = slot.ready_tail .. data
        if combined:find(READY_MARKER, 1, true) then
          slot.ready_tail = ""
          vim.schedule(function()
            if slot.state ~= "warming" or slot.cancelled or slot.exited then
              return
            end
            slot.state = "ready"
            close_handle(slot.boot_timer)
            slot.boot_timer = nil
            arm_idle_timer(pool, chosen_idx, slot, idle_ttl_ms)
            notify_ready(project.project_hash)
          end)
        else
          -- Retain suffix in case READY_MARKER spans two pipe reads.
          slot.ready_tail = combined:sub(-(#READY_MARKER + 4))
        end
      end
    end,
    stderr = function(_, data)
      if data and data ~= "" then
        table.insert(slot.stderr_chunks, data)
      end
    end,
  }, function(res)
    slot.exited = true
    close_handle(slot.boot_timer)
    slot.boot_timer = nil
    close_handle(slot.idle_timer)
    slot.idle_timer = nil
    close_handle(slot.run_timer)
    slot.run_timer = nil
    close_handle(slot.grace_timer)
    slot.grace_timer = nil

    vim.schedule(function()
      local prev_state = slot.state
      slot.state = "dead"
      if pool.slots[chosen_idx] == slot then
        pool.slots[chosen_idx] = nil
      end

      local cb = slot.on_run_done
      slot.on_run_done = nil

      if cb then
        cb({
          code = (res and res.code ~= nil) and res.code or -1,
          signal = (res and res.signal) or 0,
          stdout = table.concat(slot.stdout_chunks),
          stderr = table.concat(slot.stderr_chunks),
          cancelled = slot.cancelled == true,
          timed_out = slot.timed_out == true,
          pdf_path = slot.pdf_path,
          log_path = slot.log_path,
          body_path = slot.body_tex,
          used_fmt = slot.used_fmt == true,
        })
      elseif prev_state == "warming" and not slot.cancelled then
        -- Failed before reaching READY_MARKER: poison this preamble signature to avoid respawn loops.
        M.mark_poisoned(
          project.project_hash,
          slot.preamble_sig,
          slot.timed_out and "warm worker timed out before ready"
            or string.format("warm worker exited during warmup (code %d)", (res and res.code) or -1)
        )
      end

      notify_ready(project.project_hash)
    end)
  end)

  if not ok_spawn then
    slot.exited = true
    slot.state = "dead"
    if pool.slots[chosen_idx] == slot then
      pool.slots[chosen_idx] = nil
    end
    local _ = proc_or_err
    return false
  end

  slot.proc = proc_or_err
  slot.pid = proc_or_err.pid

  if type(boot_timeout_ms) == "number" and boot_timeout_ms > 0 then
    local btimer = vim.uv.new_timer()
    if btimer then
      slot.boot_timer = btimer
      btimer:start(boot_timeout_ms, 0, function()
        close_handle(btimer)
        vim.schedule(function()
          if slot.boot_timer == btimer then
            slot.boot_timer = nil
          end
          if slot.state == "warming" and not slot.exited then
            slot.timed_out = true
            kill_slot(slot, false, grace_ms)
          end
        end)
      end)
    end
  end

  return true
end

---Dispatch a build to an already-ready standby worker matching `ctx.key`, or trigger background warmup and return nil.
---@param project NuxifierProject
---@param ws NuxifierWorkspace
---@param ctx NuxifierWarmContext
---@param body_lines string[]
---@param cfg NuxifierConfig
---@param on_done fun(step_res: table)
---@return { pid: integer | nil, exited: boolean, cancelled: boolean, kill: fun(immediate?: boolean), body_path: string, pdf_path: string, log_path: string, used_fmt: boolean, expected_synctex_ext: string | nil, skipped_synctex: boolean } | nil
function M.dispatch(project, ws, ctx, body_lines, cfg, on_done)
  if not ctx or not M.is_enabled(project, cfg) or M.is_poisoned(project.project_hash, ctx.preamble_sig) then
    return nil
  end

  local pool = pools[project.project_hash]
  local chosen_slot = nil
  if pool then
    for i = 1, 2 do
      local s = pool.slots[i]
      if s and s.state == "ready" and not s.exited and s.key == ctx.key then
        chosen_slot = s
        break
      end
    end
  end

  if not chosen_slot then
    -- No ready matching worker yet: start prewarming in the background and let caller run normal engine pass.
    M.prewarm(project, ws, ctx, cfg)
    return nil
  end

  -- Write warm_body.tex before waking the standby process.
  local body_content = table.concat(body_lines or {}, "\n") .. "\n"
  if not write_file_sync(chosen_slot.body_tex, body_content) then
    return nil
  end

  close_handle(chosen_slot.idle_timer)
  chosen_slot.idle_timer = nil
  chosen_slot.state = "running"

  local grace_ms = (cfg.compiler and cfg.compiler.cancel_grace_ms) or 150
  local timeout_ms = (cfg.compiler and cfg.compiler.timeout_ms) or 30000

  local step = {
    pid = chosen_slot.pid,
    exited = false,
    cancelled = false,
    body_path = chosen_slot.body_tex,
    pdf_path = chosen_slot.pdf_path,
    log_path = chosen_slot.log_path,
    used_fmt = chosen_slot.used_fmt == true,
    expected_synctex_ext = chosen_slot.expected_synctex_ext,
    skipped_synctex = chosen_slot.skipped_synctex == true,
  }

  step.kill = function(immediate)
    step.cancelled = true
    kill_slot(chosen_slot, immediate == true, grace_ms)
  end

  chosen_slot.on_run_done = function(res)
    step.exited = true
    on_done(res)
  end

  if type(timeout_ms) == "number" and timeout_ms > 0 then
    local rtimer = vim.uv.new_timer()
    if rtimer then
      chosen_slot.run_timer = rtimer
      rtimer:start(timeout_ms, 0, function()
        close_handle(rtimer)
        vim.schedule(function()
          if chosen_slot.run_timer == rtimer then
            chosen_slot.run_timer = nil
          end
          if chosen_slot.state == "running" and not chosen_slot.exited then
            chosen_slot.timed_out = true
            kill_slot(chosen_slot, false, grace_ms)
          end
        end)
      end)
    end
  end

  -- Immediately begin warming the alternate slot in parallel while this slot compiles.
  M.prewarm(project, ws, ctx, cfg)
  notify_ready(project.project_hash)

  -- Wake the standby TeX process and close stdin EOF so it never stalls on unexpected prompts.
  local ok_write = pcall(function()
    chosen_slot.proc:write("GO\n")
    chosen_slot.proc:write(nil)
  end)
  if not ok_write then
    chosen_slot.on_run_done = nil
    kill_slot(chosen_slot, true, 0)
    return nil
  end

  return step
end

---Stop and kill all standby/running warm workers for a single project.
---@param project_hash string
function M.stop(project_hash)
  local pool = pools[project_hash]
  if not pool then
    return
  end
  pools[project_hash] = nil
  for i = 1, 2 do
    local s = pool.slots[i]
    if s then
      s.on_run_done = nil
      kill_slot(s, true, 0)
      pool.slots[i] = nil
    end
  end
  notify_ready(project_hash)
end

---Stop and kill all warm workers across all projects synchronously (intended for VimLeavePre).
function M.shutdown()
  local pids = {}
  local all_pools = pools
  pools = {}

  for _, pool in pairs(all_pools) do
    for i = 1, 2 do
      local s = pool.slots[i]
      if s then
        s.on_run_done = nil
        if not s.exited and type(s.pid) == "number" and s.pid > 1 then
          table.insert(pids, s.pid)
        end
        kill_slot(s, false, 0)
        pool.slots[i] = nil
      end
    end
  end

  if #pids == 0 then
    return
  end

  local function any_alive()
    for _, pid in ipairs(pids) do
      local ok = vim.uv.kill(pid, 0)
      if ok then
        return true
      end
    end
    return false
  end

  vim.wait(80, function()
    return not any_alive()
  end, 10)

  if any_alive() then
    for _, pid in ipairs(pids) do
      local ok_k, _, kerr = vim.uv.kill(-pid, "sigkill")
      if not ok_k and kerr == "ESRCH" then
        pcall(vim.uv.kill, pid, "sigkill")
      end
    end
    vim.wait(60, function()
      return not any_alive()
    end, 10)
  end
end

---Reset all pools and poison/verification caches (intended for tests).
function M.reset()
  M.shutdown()
  poisoned = {}
  verified = {}
end

return M
