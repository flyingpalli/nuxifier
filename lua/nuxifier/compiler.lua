---Single-flight async LaTeX compiler queue, process-group cleanup, and atomic PDF staging.

local config = require("nuxifier.config")
local parser = require("nuxifier.parser")
local partial = require("nuxifier.partial")
local preamble = require("nuxifier.preamble")
local root = require("nuxifier.root")
local shadow = require("nuxifier.shadow")
local warm_worker = require("nuxifier.warm_worker")

---@class NuxifierBuildRequest
---@field mode "full" | "partial"
---@field granularity NuxifierPartialGranularity | nil
---@field view_top integer | nil
---@field view_bottom integer | nil
---@field rebuild_preamble boolean | nil
---@field sync_to_root boolean | nil
---@field fast_initial boolean | nil
---@field bufnr integer | nil
---@field cursor_line integer | nil
---@field trigger "edit" | "save" | "manual"
---@field delay_ms integer | nil
---@field in_insert boolean | nil

---@class NuxifierBuildResult
---@field ok boolean
---@field mode "full" | "partial"
---@field engine NuxifierResolvedEngine
---@field used_fmt boolean
---@field used_warm_worker boolean | nil
---@field pdf_updated boolean
---@field live_pdf string | nil
---@field live_synctex string | nil
---@field log_path string | nil
---@field duration_ms number
---@field exit_code integer
---@field cancelled boolean
---@field line_offset integer
---@field source_override string | nil

local M = {}

local DIR_MODE = 493 -- 0755
local FILE_MODE = 438 -- 0666 (subject to umask)
local READ_CHUNK_SIZE = 65536
local PDF_HEADER = "%PDF-"
local PDF_TAIL_SCAN_BYTES = 64

---@type table<string, integer>
local TRIGGER_PRIORITY = {
  edit = 1,
  save = 2,
  manual = 3,
}

---@type string[]
local RERUN_PATTERNS = {
  "Rerun to get cross%-references right",
  "Rerun to get citations correct",
  "Rerun to get outlines right",
  "Rerun to get the bars right",
  "Rerun to get the final file",
  "Rerun to get transparencies right",
  "Please rerun LaTeX",
  "Please %(re%)run LaTeX",
  "Rerun LaTeX",
  "Label%(s%) may have changed",
  "Citation%(s%) may have changed",
  "Table widths have changed",
}

---@type table<string, table>
local states = {}

---@type (fun(project: NuxifierProject, snapshot: table)) | nil
local state_listener = nil

local tmp_seq = 0
local cleanup_augroup_registered = false

---Safely stop and close a libuv timer or handle.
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

---Return the relative path of `child` inside `parent`, or nil if `child` is not strictly under `parent`.
---@param parent string
---@param child string
---@return string | nil
local function relative_under(parent, child)
  local norm_parent = normalize_abs(parent)
  local norm_child = normalize_abs(child)
  local prefix = norm_parent == "/" and "/" or (norm_parent .. "/")
  if not vim.startswith(norm_child, prefix) then
    return nil
  end
  local rel = norm_child:sub(#prefix + 1)
  if rel == "" then
    return nil
  end
  return rel
end

---Split file content into buffer-equivalent lines (stripping one trailing newline and CRs).
---@param text string
---@return string[]
local function split_tex_lines(text)
  if text == "" then
    return {}
  end
  local stripped = text:gsub("\n$", "")
  local lines = vim.split(stripped, "\n", { plain = true })
  for idx, line in ipairs(lines) do
    if line:sub(-1) == "\r" then
      lines[idx] = line:sub(1, -2)
    end
  end
  return lines
end

---Check whether TeX subprocess output indicates a corrupted or incompatible `.fmt` load failure.
---@param step_res table
---@return boolean
local function is_format_load_error(step_res)
  local combined = ((step_res.stdout or "") .. "\n" .. (step_res.stderr or "")):lower()
  if combined:find("fatal format file error", 1, true) then
    return true
  end
  if combined:find("i'm stymied", 1, true) then
    return true
  end
  if combined:find("can't read the format file", 1, true) then
    return true
  end
  if combined:find("format file", 1, true) and combined:find("doesn't match", 1, true) then
    return true
  end
  return false
end

---Create a directory and any missing ancestors using vim.uv.
---@param dir string
---@return boolean ok
---@return string | nil err
local function mkdir_p(dir)
  local norm = normalize_abs(dir)
  local stat = vim.uv.fs_stat(norm)
  if stat then
    if stat.type == "directory" then
      return true, nil
    end
    return false, "path exists and is not a directory: " .. norm
  end

  local missing = {}
  local cur = norm
  while cur and cur ~= "" do
    local st = vim.uv.fs_stat(cur)
    if st then
      if st.type ~= "directory" then
        return false, "ancestor path is not a directory: " .. cur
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
    local ok, err_msg, err_name = vim.uv.fs_mkdir(missing[i], DIR_MODE)
    if not ok and err_name ~= "EEXIST" then
      return false, "failed to create directory " .. missing[i] .. ": " .. tostring(err_msg)
    end
  end

  return true, nil
end

---Strip an unescaped TeX comment (`%...`) from a line.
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

---Build a unique temporary staging path in the same directory as target_path.
---@param target_path string
---@return string
local function make_temp_path(target_path)
  tmp_seq = tmp_seq + 1
  local dir = vim.fs.dirname(target_path)
  local base = vim.fs.basename(target_path)
  return vim.fs.joinpath(dir, string.format(".%s.nuxifier.tmp.%d.%d", base, vim.fn.getpid(), tmp_seq))
end

---Derive matching `.synctex.gz` and uncompressed `.synctex` paths for a `.pdf` path.
---@param pdf_path string
---@return string | nil gz_path
---@return string | nil raw_path
local function synctex_variants_for(pdf_path)
  if type(pdf_path) == "string" and pdf_path:lower():sub(-4) == ".pdf" then
    local base = pdf_path:sub(1, -5)
    return base .. ".synctex.gz", base .. ".synctex"
  end
  return nil, nil
end

---Derive matching `.synctex.gz` path for a `.pdf` path, if applicable.
---@param pdf_path string
---@return string | nil
local function synctex_path_for(pdf_path)
  local gz_path = synctex_variants_for(pdf_path)
  return gz_path
end

---Locate an existing non-empty SyncTeX companion file (`.synctex` or `.synctex.gz`) for `pdf_path`.
---@param pdf_path string | nil
---@param prefer_ext ".synctex" | ".synctex.gz" | nil
---@return string | nil path
---@return ".synctex" | ".synctex.gz" | nil ext
local function find_existing_synctex(pdf_path, prefer_ext)
  if type(pdf_path) ~= "string" or pdf_path == "" then
    return nil, nil
  end
  local gz_path, raw_path = synctex_variants_for(pdf_path)
  if not gz_path or not raw_path then
    return nil, nil
  end
  local order
  if prefer_ext == ".synctex" then
    order = { { raw_path, ".synctex" }, { gz_path, ".synctex.gz" } }
  else
    order = { { gz_path, ".synctex.gz" }, { raw_path, ".synctex" } }
  end
  for _, item in ipairs(order) do
    local st = vim.uv.fs_stat(item[1])
    if st and st.type == "file" and st.size > 0 then
      return item[1], item[2]
    end
  end
  return nil, nil
end

---Remove the stale alternate SyncTeX file extension in `live_dir` after swapping `active_ext`.
---@param live_pdf string
---@param active_ext ".synctex" | ".synctex.gz"
local function unlink_stale_synctex_sibling(live_pdf, active_ext)
  local gz_path, raw_path = synctex_variants_for(live_pdf)
  local stale = (active_ext == ".synctex") and gz_path or raw_path
  if stale and vim.uv.fs_stat(stale) ~= nil then
    pcall(vim.uv.fs_unlink, stale)
  end
end

---Check whether header/tail bytes satisfy PDF header and trailer invariants.
---@param head string | nil
---@param tail string | nil
---@param path string
---@return boolean ok
---@return string | nil err
local function check_pdf_bytes(head, tail, path)
  if head ~= PDF_HEADER then
    return false, "PDF missing %PDF- header: " .. path
  end
  if type(tail) ~= "string" or tail:find("%%EOF", 1, true) == nil then
    return false, "PDF missing %%EOF trailer: " .. path
  end
  return true, nil
end

---Synchronously validate that `path` is a non-empty PDF with `%PDF-` header and `%%EOF` trailer.
---@param path string
---@return boolean ok
---@return string | nil err
local function validate_pdf_sync(path)
  if type(path) ~= "string" or path == "" then
    return false, "nuxifier.compiler.stage_and_swap_pdf: build_pdf must be a non-empty path"
  end

  local stat = vim.uv.fs_stat(path)
  if not stat or stat.type ~= "file" then
    return false, "nuxifier.compiler.stage_and_swap_pdf: PDF file not found: " .. path
  end
  if stat.size < 10 then
    return false, "nuxifier.compiler.stage_and_swap_pdf: PDF file is empty or truncated: " .. path
  end

  local fd, open_err = vim.uv.fs_open(path, "r", FILE_MODE)
  if not fd then
    return false, "nuxifier.compiler.stage_and_swap_pdf: failed to open PDF: " .. tostring(open_err)
  end

  local head, head_err = vim.uv.fs_read(fd, #PDF_HEADER, 0)
  local tail_len = math.min(PDF_TAIL_SCAN_BYTES, stat.size)
  local tail_offset = stat.size - tail_len
  local tail, tail_err = vim.uv.fs_read(fd, tail_len, tail_offset)
  vim.uv.fs_close(fd)

  if not head then
    return false, "nuxifier.compiler.stage_and_swap_pdf: failed to read PDF header: " .. tostring(head_err)
  end
  if not tail then
    return false, "nuxifier.compiler.stage_and_swap_pdf: failed to read PDF trailer: " .. tostring(tail_err)
  end

  local ok, err = check_pdf_bytes(head, tail, path)
  if not ok then
    return false, "nuxifier.compiler.stage_and_swap_pdf: " .. tostring(err)
  end
  return true, nil
end

---Read a full file asynchronously via vim.uv without blocking the UI thread.
---@param path string
---@param cb fun(data: string | nil, err: string | nil)
local function read_file_async(path, cb)
  vim.uv.fs_open(path, "r", FILE_MODE, function(open_err, fd)
    if open_err or not fd then
      vim.schedule(function()
        cb(nil, tostring(open_err or "failed to open file"))
      end)
      return
    end

    vim.uv.fs_fstat(fd, function(stat_err, stat)
      if stat_err or not stat or stat.type ~= "file" then
        vim.uv.fs_close(fd, function()
          vim.schedule(function()
            cb(nil, tostring(stat_err or "not a regular file"))
          end)
        end)
        return
      end

      if stat.size == 0 then
        vim.uv.fs_close(fd, function()
          vim.schedule(function()
            cb("", nil)
          end)
        end)
        return
      end

      local chunks = {}
      local offset = 0
      local total = stat.size

      local function read_next()
        local to_read = math.min(READ_CHUNK_SIZE, total - offset)
        if to_read <= 0 then
          vim.uv.fs_close(fd, function()
            local content = table.concat(chunks)
            vim.schedule(function()
              cb(content, nil)
            end)
          end)
          return
        end

        vim.uv.fs_read(fd, to_read, offset, function(read_err, chunk)
          if read_err then
            vim.uv.fs_close(fd, function()
              vim.schedule(function()
                cb(nil, tostring(read_err))
              end)
            end)
            return
          end
          if not chunk or #chunk == 0 then
            vim.uv.fs_close(fd, function()
              local content = table.concat(chunks)
              vim.schedule(function()
                cb(content, nil)
              end)
            end)
            return
          end
          table.insert(chunks, chunk)
          offset = offset + #chunk
          read_next()
        end)
      end

      read_next()
    end)
  end)
end

---Read multiple files asynchronously and return an array of contents (or nil for missing files).
---@param paths string[]
---@param cb fun(results: (string | nil)[])
local function read_files_async(paths, cb)
  local count = #paths
  if count == 0 then
    vim.schedule(function()
      cb({})
    end)
    return
  end

  local results = {}
  local remaining = count
  for idx, p in ipairs(paths) do
    read_file_async(p, function(data)
      results[idx] = data
      remaining = remaining - 1
      if remaining == 0 then
        cb(results)
      end
    end)
  end
end

---Asynchronously validate a PDF's `%PDF-` header and `%%EOF` trailer.
---@param path string
---@param cb fun(ok: boolean, err: string | nil)
local function validate_pdf_async(path, cb)
  if type(path) ~= "string" or path == "" then
    vim.schedule(function()
      cb(false, "build_pdf must be a non-empty path")
    end)
    return
  end

  vim.uv.fs_open(path, "r", FILE_MODE, function(open_err, fd)
    if open_err or not fd then
      vim.schedule(function()
        cb(false, "PDF file not found or unreadable: " .. path)
      end)
      return
    end

    vim.uv.fs_fstat(fd, function(stat_err, stat)
      if stat_err or not stat or stat.type ~= "file" then
        vim.uv.fs_close(fd, function()
          vim.schedule(function()
            cb(false, "PDF path is not a regular file: " .. path)
          end)
        end)
        return
      end

      if stat.size < 10 then
        vim.uv.fs_close(fd, function()
          vim.schedule(function()
            cb(false, "PDF file is empty or truncated: " .. path)
          end)
        end)
        return
      end

      vim.uv.fs_read(fd, #PDF_HEADER, 0, function(head_err, head)
        if head_err or not head then
          vim.uv.fs_close(fd, function()
            vim.schedule(function()
              cb(false, "failed to read PDF header: " .. tostring(head_err))
            end)
          end)
          return
        end

        local tail_len = math.min(PDF_TAIL_SCAN_BYTES, stat.size)
        local tail_offset = stat.size - tail_len
        vim.uv.fs_read(fd, tail_len, tail_offset, function(tail_err, tail)
          vim.uv.fs_close(fd, function()
            vim.schedule(function()
              if tail_err or not tail then
                cb(false, "failed to read PDF trailer: " .. tostring(tail_err))
                return
              end
              local ok, err = check_pdf_bytes(head, tail, path)
              cb(ok, err)
            end)
          end)
        end)
      end)
    end)
  end)
end

---Asynchronously copy `src` to a same-directory temp file and atomically rename to `dst`.
---@param src string
---@param dst string
---@param cb fun(ok: boolean, err: string | nil)
local function atomic_copy_rename_async(src, dst, cb)
  local ok_dir, dir_err = mkdir_p(vim.fs.dirname(dst))
  if not ok_dir then
    vim.schedule(function()
      cb(false, dir_err)
    end)
    return
  end

  local tmp = make_temp_path(dst)
  vim.uv.fs_copyfile(src, tmp, function(copy_err)
    if copy_err then
      vim.uv.fs_unlink(tmp, function()
        vim.schedule(function()
          cb(false, "failed to stage " .. dst .. ": " .. tostring(copy_err))
        end)
      end)
      return
    end

    vim.uv.fs_rename(tmp, dst, function(ren_err)
      if ren_err then
        vim.uv.fs_unlink(tmp, function()
          vim.schedule(function()
            cb(false, "failed to rename " .. tmp .. " -> " .. dst .. ": " .. tostring(ren_err))
          end)
        end)
        return
      end

      vim.schedule(function()
        cb(true, nil)
      end)
    end)
  end)
end

---Synchronously check whether two regular files exist and contain identical bytes.
---@param path_a string
---@param path_b string
---@return boolean
local function files_equal_sync(path_a, path_b)
  local st_a = vim.uv.fs_stat(path_a)
  if not st_a or st_a.type ~= "file" then
    return false
  end
  local st_b = vim.uv.fs_stat(path_b)
  if not st_b or st_b.type ~= "file" or st_a.size ~= st_b.size then
    return false
  end
  if st_a.size == 0 then
    return true
  end

  local fd_a = vim.uv.fs_open(path_a, "r", FILE_MODE)
  if not fd_a then
    return false
  end
  local fd_b = vim.uv.fs_open(path_b, "r", FILE_MODE)
  if not fd_b then
    pcall(vim.uv.fs_close, fd_a)
    return false
  end

  local equal = true
  local offset = 0
  local total = st_a.size
  while offset < total do
    local to_read = math.min(READ_CHUNK_SIZE, total - offset)
    local chunk_a = vim.uv.fs_read(fd_a, to_read, offset)
    if not chunk_a or #chunk_a == 0 then
      equal = false
      break
    end
    local chunk_b = vim.uv.fs_read(fd_b, #chunk_a, offset)
    if chunk_b ~= chunk_a then
      equal = false
      break
    end
    offset = offset + #chunk_a
  end

  pcall(vim.uv.fs_close, fd_a)
  pcall(vim.uv.fs_close, fd_b)
  return equal
end

---Asynchronously check whether two regular files exist and contain identical bytes.
---@param path_a string
---@param path_b string
---@param cb fun(equal: boolean)
local function files_equal_async(path_a, path_b, cb)
  vim.uv.fs_stat(path_a, function(err_a, st_a)
    if err_a or not st_a or st_a.type ~= "file" then
      vim.schedule(function()
        cb(false)
      end)
      return
    end
    vim.uv.fs_stat(path_b, function(err_b, st_b)
      if err_b or not st_b or st_b.type ~= "file" or st_a.size ~= st_b.size then
        vim.schedule(function()
          cb(false)
        end)
        return
      end
      local total = st_a.size
      if total == 0 then
        vim.schedule(function()
          cb(true)
        end)
        return
      end

      vim.uv.fs_open(path_a, "r", FILE_MODE, function(open_err_a, fd_a)
        if open_err_a or not fd_a then
          vim.schedule(function()
            cb(false)
          end)
          return
        end
        vim.uv.fs_open(path_b, "r", FILE_MODE, function(open_err_b, fd_b)
          if open_err_b or not fd_b then
            vim.uv.fs_close(fd_a, function()
              vim.schedule(function()
                cb(false)
              end)
            end)
            return
          end

          local function finish(equal)
            vim.uv.fs_close(fd_a, function()
              vim.uv.fs_close(fd_b, function()
                vim.schedule(function()
                  cb(equal)
                end)
              end)
            end)
          end

          local offset = 0
          local function compare_next()
            local to_read = math.min(READ_CHUNK_SIZE, total - offset)
            if to_read <= 0 then
              finish(true)
              return
            end
            vim.uv.fs_read(fd_a, to_read, offset, function(ra_err, chunk_a)
              if ra_err or not chunk_a or #chunk_a == 0 then
                finish(false)
                return
              end
              vim.uv.fs_read(fd_b, #chunk_a, offset, function(rb_err, chunk_b)
                if rb_err or chunk_b ~= chunk_a then
                  finish(false)
                  return
                end
                offset = offset + #chunk_a
                compare_next()
              end)
            end)
          end

          compare_next()
        end)
      end)
    end)
  end)
end

---Asynchronously validate build_pdf and atomically swap live_pdf, paired synctex, and optional root_pdf.
---@param build_pdf string
---@param live_pdf string
---@param root_pdf string | nil
---@param cb fun(ok: boolean, err: string | nil)
---@param is_cancelled (fun(): boolean) | nil
---@param opts { zero_copy?: boolean, prefer_synctex?: ".synctex" | ".synctex.gz" | nil } | nil
local function stage_and_swap_pdf_async(build_pdf, live_pdf, root_pdf, cb, is_cancelled, opts)
  local swap_opts = opts or {}
  local use_zero_copy = (swap_opts.zero_copy == true) and (type(root_pdf) ~= "string" or root_pdf == "")

  validate_pdf_async(build_pdf, function(ok_val, val_err)
    if not ok_val then
      cb(false, val_err)
      return
    end

    if is_cancelled and is_cancelled() then
      cb(false, "cancelled")
      return
    end

    if type(live_pdf) ~= "string" or live_pdf == "" then
      cb(false, "live_pdf must be a non-empty path")
      return
    end

    local ok_live_dir, live_dir_err = mkdir_p(vim.fs.dirname(live_pdf))
    if not ok_live_dir then
      cb(false, live_dir_err)
      return
    end

    local build_synctex, build_sync_ext = find_existing_synctex(build_pdf, swap_opts.prefer_synctex)
    local live_gz, live_raw = synctex_variants_for(live_pdf)
    local live_synctex = (build_sync_ext == ".synctex") and live_raw or live_gz

    -- Fast zero-copy path on same filesystem (/dev/shm) for live edit builds.
    if use_zero_copy then
      local function swap_pdf_direct()
        if is_cancelled and is_cancelled() then
          cb(false, "cancelled")
          return
        end

        local function do_rename()
          vim.uv.fs_rename(build_pdf, live_pdf, function(ren_err, _, ren_name)
            if not ren_err then
              vim.schedule(function()
                cb(true, nil)
              end)
              return
            end
            if ren_name == "EXDEV" then
              vim.schedule(function()
                atomic_copy_rename_async(build_pdf, live_pdf, cb)
              end)
              return
            end
            vim.schedule(function()
              cb(false, "failed to rename " .. build_pdf .. " -> " .. live_pdf .. ": " .. tostring(ren_err))
            end)
          end)
        end

        local st_b = vim.uv.fs_stat(build_pdf)
        local st_l = vim.uv.fs_stat(live_pdf)
        if st_b and st_l and st_l.type == "file" and st_b.size == st_l.size then
          files_equal_async(build_pdf, live_pdf, function(same_live)
            if is_cancelled and is_cancelled() then
              cb(false, "cancelled")
              return
            end
            if same_live then
              vim.uv.fs_unlink(build_pdf, function()
                vim.schedule(function()
                  cb(true, nil)
                end)
              end)
              return
            end
            do_rename()
          end)
          return
        end
        do_rename()
      end

      if not build_synctex or not live_synctex or not build_sync_ext then
        swap_pdf_direct()
        return
      end

      vim.uv.fs_rename(build_synctex, live_synctex, function(sren_err, _, sren_name)
        if is_cancelled and is_cancelled() then
          vim.schedule(function()
            cb(false, "cancelled")
          end)
          return
        end
        if not sren_err then
          unlink_stale_synctex_sibling(live_pdf, build_sync_ext)
          vim.schedule(swap_pdf_direct)
          return
        end
        if sren_name == "EXDEV" then
          vim.schedule(function()
            atomic_copy_rename_async(build_synctex, live_synctex, function(sync_ok, sync_err)
              if not sync_ok then
                cb(false, sync_err)
                return
              end
              unlink_stale_synctex_sibling(live_pdf, build_sync_ext)
              swap_pdf_direct()
            end)
          end)
          return
        end
        vim.schedule(swap_pdf_direct)
      end)
      return
    end

    local tmp_pdf = make_temp_path(live_pdf)

    local function abort_if_cancelled()
      if is_cancelled and is_cancelled() then
        vim.uv.fs_unlink(tmp_pdf, function()
          vim.schedule(function()
            cb(false, "cancelled")
          end)
        end)
        return true
      end
      return false
    end

    local function finish_root_sync()
      if type(root_pdf) ~= "string" or root_pdf == "" then
        cb(true, nil)
        return
      end
      files_equal_async(live_pdf, root_pdf, function(same_root)
        if is_cancelled and is_cancelled() then
          cb(false, "cancelled")
          return
        end
        if same_root then
          cb(true, nil)
          return
        end
        atomic_copy_rename_async(live_pdf, root_pdf, cb)
      end)
    end

    local function swap_pdf_then_root()
      if abort_if_cancelled() then
        return
      end
      files_equal_async(tmp_pdf, live_pdf, function(same_live)
        if abort_if_cancelled() then
          return
        end
        if same_live then
          vim.uv.fs_unlink(tmp_pdf, function()
            vim.schedule(finish_root_sync)
          end)
          return
        end
        vim.uv.fs_rename(tmp_pdf, live_pdf, function(ren_err)
          if ren_err then
            vim.uv.fs_unlink(tmp_pdf, function()
              vim.schedule(function()
                cb(false, "failed to rename " .. tmp_pdf .. " -> " .. live_pdf .. ": " .. tostring(ren_err))
              end)
            end)
            return
          end
          vim.schedule(finish_root_sync)
        end)
      end)
    end

    -- Stage PDF onto live_pdf's filesystem first so live_synctex is never updated if PDF copy fails.
    vim.uv.fs_copyfile(build_pdf, tmp_pdf, function(copy_err)
      if copy_err then
        vim.uv.fs_unlink(tmp_pdf, function()
          vim.schedule(function()
            cb(false, "failed to stage " .. live_pdf .. ": " .. tostring(copy_err))
          end)
        end)
        return
      end

      if abort_if_cancelled() then
        return
      end

      if not build_synctex or not live_synctex or not build_sync_ext then
        swap_pdf_then_root()
        return
      end

      vim.schedule(function()
        if abort_if_cancelled() then
          return
        end
        atomic_copy_rename_async(build_synctex, live_synctex, function(sync_ok, sync_err)
          if not sync_ok then
            vim.uv.fs_unlink(tmp_pdf, function()
              vim.schedule(function()
                cb(false, sync_err)
              end)
            end)
            return
          end
          unlink_stale_synctex_sibling(live_pdf, build_sync_ext)
          swap_pdf_then_root()
        end)
      end)
    end)
  end)
end

---Validate build_pdf and atomically swap it into live_pdf (and optionally root_pdf).
---@param build_pdf string
---@param live_pdf string
---@param root_pdf string | nil
---@return boolean ok
---@return string | nil err
function M.stage_and_swap_pdf(build_pdf, live_pdf, root_pdf)
  local ok_val, val_err = validate_pdf_sync(build_pdf)
  if not ok_val then
    return false, val_err
  end

  if type(live_pdf) ~= "string" or live_pdf == "" then
    return false, "nuxifier.compiler.stage_and_swap_pdf: live_pdf must be a non-empty path"
  end

  local ok_live_dir, live_dir_err = mkdir_p(vim.fs.dirname(live_pdf))
  if not ok_live_dir then
    return false, "nuxifier.compiler.stage_and_swap_pdf: " .. tostring(live_dir_err)
  end

  local tmp_pdf = make_temp_path(live_pdf)
  local copy_ok, copy_err = vim.uv.fs_copyfile(build_pdf, tmp_pdf)
  if not copy_ok then
    pcall(vim.uv.fs_unlink, tmp_pdf)
    return false, "nuxifier.compiler.stage_and_swap_pdf: failed to stage PDF: " .. tostring(copy_err)
  end

  -- Swap paired SyncTeX before moving live_pdf into place so viewers see matching coordinates.
  local build_synctex = synctex_path_for(build_pdf)
  local live_synctex = synctex_path_for(live_pdf)
  if build_synctex and live_synctex then
    local st_sync = vim.uv.fs_stat(build_synctex)
    if st_sync and st_sync.type == "file" and st_sync.size > 0 then
      local tmp_sync = make_temp_path(live_synctex)
      local sc_ok, sc_err = vim.uv.fs_copyfile(build_synctex, tmp_sync)
      if not sc_ok then
        pcall(vim.uv.fs_unlink, tmp_sync)
        pcall(vim.uv.fs_unlink, tmp_pdf)
        return false, "nuxifier.compiler.stage_and_swap_pdf: failed to stage SyncTeX: " .. tostring(sc_err)
      end
      local sr_ok, sr_err = vim.uv.fs_rename(tmp_sync, live_synctex)
      if not sr_ok then
        pcall(vim.uv.fs_unlink, tmp_sync)
        pcall(vim.uv.fs_unlink, tmp_pdf)
        return false, "nuxifier.compiler.stage_and_swap_pdf: failed to rename SyncTeX: " .. tostring(sr_err)
      end
    end
  end

  if files_equal_sync(tmp_pdf, live_pdf) then
    pcall(vim.uv.fs_unlink, tmp_pdf)
  else
    local ren_ok, ren_err = vim.uv.fs_rename(tmp_pdf, live_pdf)
    if not ren_ok then
      pcall(vim.uv.fs_unlink, tmp_pdf)
      return false, "nuxifier.compiler.stage_and_swap_pdf: failed to rename live PDF: " .. tostring(ren_err)
    end
  end

  if type(root_pdf) == "string" and root_pdf ~= "" and not files_equal_sync(live_pdf, root_pdf) then
    local ok_root_dir, root_dir_err = mkdir_p(vim.fs.dirname(root_pdf))
    if not ok_root_dir then
      return false, "nuxifier.compiler.stage_and_swap_pdf: " .. tostring(root_dir_err)
    end
    local tmp_root = make_temp_path(root_pdf)
    local rc_ok, rc_err = vim.uv.fs_copyfile(live_pdf, tmp_root)
    if not rc_ok then
      pcall(vim.uv.fs_unlink, tmp_root)
      return false, "nuxifier.compiler.stage_and_swap_pdf: failed to stage root PDF: " .. tostring(rc_err)
    end
    local rr_ok, rr_err = vim.uv.fs_rename(tmp_root, root_pdf)
    if not rr_ok then
      pcall(vim.uv.fs_unlink, tmp_root)
      return false, "nuxifier.compiler.stage_and_swap_pdf: failed to rename root PDF: " .. tostring(rr_err)
    end
  end

  return true, nil
end

---Normalize an incoming build request.
---@param req NuxifierBuildRequest | nil
---@return NuxifierBuildRequest
local function normalize_request(req)
  local src = req or {}
  local mode = (src.mode == "partial") and "partial" or "full"
  local trigger = TRIGGER_PRIORITY[src.trigger] and src.trigger or "manual"
  return {
    mode = mode,
    granularity = type(src.granularity) == "string" and src.granularity or nil,
    view_top = (type(src.view_top) == "number" and src.view_top >= 1) and math.floor(src.view_top) or nil,
    view_bottom = (type(src.view_bottom) == "number" and src.view_bottom >= 1) and math.floor(src.view_bottom) or nil,
    rebuild_preamble = src.rebuild_preamble == true,
    sync_to_root = src.sync_to_root == true,
    fast_initial = src.fast_initial == true,
    bufnr = src.bufnr,
    cursor_line = src.cursor_line,
    trigger = trigger,
    delay_ms = (type(src.delay_ms) == "number" and src.delay_ms >= 0) and src.delay_ms or nil,
    in_insert = src.in_insert == true,
  }
end

---Coalesce an incoming request into an existing pending request.
---@param existing NuxifierBuildRequest | nil
---@param incoming NuxifierBuildRequest
---@return NuxifierBuildRequest
local function coalesce_requests(existing, incoming)
  local norm_in = normalize_request(incoming)
  if not existing then
    return norm_in
  end

  local mode = (existing.mode == "full" or norm_in.mode == "full") and "full" or "partial"
  local trigger = (TRIGGER_PRIORITY[norm_in.trigger] >= TRIGGER_PRIORITY[existing.trigger]) and norm_in.trigger
    or existing.trigger
  local cursor_line = norm_in.cursor_line
  if cursor_line == nil and (norm_in.bufnr == nil or norm_in.bufnr == existing.bufnr) then
    cursor_line = existing.cursor_line
  end

  local delay_ms = norm_in.delay_ms
  if delay_ms == nil then
    delay_ms = existing.delay_ms
  elseif existing.delay_ms ~= nil then
    delay_ms = math.min(delay_ms, existing.delay_ms)
  end

  return {
    mode = mode,
    granularity = norm_in.granularity or existing.granularity,
    view_top = norm_in.view_top or existing.view_top,
    view_bottom = norm_in.view_bottom or existing.view_bottom,
    rebuild_preamble = (existing.rebuild_preamble == true) or (norm_in.rebuild_preamble == true),
    sync_to_root = (existing.sync_to_root == true) or (norm_in.sync_to_root == true),
    fast_initial = (existing.fast_initial == true) and (norm_in.fast_initial == true),
    bufnr = (norm_in.bufnr ~= nil) and norm_in.bufnr or existing.bufnr,
    cursor_line = cursor_line,
    trigger = trigger,
    delay_ms = delay_ms,
    in_insert = norm_in.in_insert == true,
  }
end

---Extract a compact signature of lines affecting `.aux`, `.toc`, or `.bcf` (labels, cites, headings).
---@param lines string[] | nil
---@return string
local function extract_aux_ref_signature(lines)
  if type(lines) ~= "table" then
    return ""
  end
  local parts = {}
  for _, raw in ipairs(lines) do
    if type(raw) == "string" and raw:find("\\", 1, true) then
      if
        raw:find("\\label", 1, true)
        or raw:find("cite", 1, true)
        or raw:find("\\bib", 1, true)
        or raw:find("\\addbibresource", 1, true)
        or raw:find("\\section", 1, true)
        or raw:find("\\subsection", 1, true)
        or raw:find("\\subsubsection", 1, true)
        or raw:find("\\chapter", 1, true)
        or raw:find("\\part", 1, true)
        or raw:find("\\caption", 1, true)
        or raw:find("\\tableofcontents", 1, true)
        or raw:find("\\listof", 1, true)
        or raw:find("\\include", 1, true)
        or raw:find("\\input", 1, true)
        or raw:find("\\ref", 1, true)
        or raw:find("\\eqref", 1, true)
        or raw:find("\\cref", 1, true)
      then
        parts[#parts + 1] = strip_tex_comment(raw)
      end
    end
  end
  return table.concat(parts, "\n")
end

---Extract `\include{...}` relative targets from TeX source text.
---@param text string | nil
---@return string[]
local function extract_include_targets(text)
  if type(text) ~= "string" or text == "" then
    return {}
  end

  local seen = {}
  local targets = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do
    local code = strip_tex_comment(line)
    for raw in code:gmatch("\\include%s*{%s*([^}]+)%s*}") do
      local trimmed = vim.trim(raw)
      if trimmed ~= "" and not seen[trimmed] then
        seen[trimmed] = true
        table.insert(targets, trimmed)
      end
    end
  end
  return targets
end

---Check whether TeX log text contains a rerun warning cue.
---@param log_text string | nil
---@return boolean
local function log_needs_rerun(log_text)
  if type(log_text) ~= "string" or log_text == "" then
    return false
  end

  local normalized = log_text:gsub("\r\n", "\n")
  local collapsed = normalized:gsub("\n%s+", " ")
  for _, pat in ipairs(RERUN_PATTERNS) do
    if normalized:find(pat) or collapsed:find(pat) then
      return true
    end
  end
  return false
end

---Resolve a `.bib` resource path preferring ws.src_dir over ws.root_dir.
---@param ws NuxifierWorkspace
---@param name string
---@return string | nil
local function resolve_bib_resource(ws, name)
  local trimmed = vim.trim(name)
  if trimmed == "" then
    return nil
  end

  local candidates = {}
  if vim.startswith(trimmed, "/") then
    table.insert(candidates, trimmed)
    if not trimmed:lower():match("%.bib$") then
      table.insert(candidates, trimmed .. ".bib")
    end
  else
    table.insert(candidates, vim.fs.joinpath(ws.src_dir, trimmed))
    if not trimmed:lower():match("%.bib$") then
      table.insert(candidates, vim.fs.joinpath(ws.src_dir, trimmed .. ".bib"))
    end
    table.insert(candidates, vim.fs.joinpath(ws.root_dir, trimmed))
    if not trimmed:lower():match("%.bib$") then
      table.insert(candidates, vim.fs.joinpath(ws.root_dir, trimmed .. ".bib"))
    end
  end

  for _, candidate in ipairs(candidates) do
    local st = vim.uv.fs_stat(candidate)
    if st and st.type == "file" then
      return candidate
    end
  end
  return nil
end

---Recursively collect bibliography lines (`\bibdata`, `\bibstyle`, `\citation`) from `.aux` files asynchronously.
---@param build_dir string
---@param root_aux string
---@param cb fun(has_bibdata: boolean, bib_lines: string[], bib_names: string[])
local function collect_bibtex_aux_async(build_dir, root_aux, cb)
  local visited = {}
  local bib_lines = {}
  local bib_name_set = {}
  local bib_names = {}
  local has_bibdata = false
  local queue = { root_aux }

  local function process_next()
    local next_path = table.remove(queue, 1)
    if not next_path then
      table.sort(bib_names)
      cb(has_bibdata, bib_lines, bib_names)
      return
    end

    local norm = normalize_abs(next_path)
    if visited[norm] then
      process_next()
      return
    end
    visited[norm] = true

    read_file_async(norm, function(data)
      if data then
        for line in (data .. "\n"):gmatch("(.-)\n") do
          local clean = line:gsub("\r$", "")
          local sub_aux = clean:match("^\\@input{([^}]+)}")
          if sub_aux and sub_aux ~= "" then
            local sub_path = vim.startswith(sub_aux, "/") and sub_aux or vim.fs.joinpath(build_dir, sub_aux)
            table.insert(queue, sub_path)
          elseif clean:match("^\\bibdata{") then
            has_bibdata = true
            table.insert(bib_lines, clean)
            local inner = clean:match("^\\bibdata{([^}]*)}")
            if inner then
              for entry in inner:gmatch("[^,]+") do
                local trimmed = vim.trim(entry)
                if trimmed ~= "" and not bib_name_set[trimmed] then
                  bib_name_set[trimmed] = true
                  table.insert(bib_names, trimmed)
                end
              end
            end
          elseif clean:match("^\\bibstyle{") or clean:match("^\\citation{") then
            table.insert(bib_lines, clean)
          end
        end
      end
      process_next()
    end)
  end

  process_next()
end

---Detect bibliography tool and compute a deterministic hash covering `.bcf`/`.aux` and referenced `.bib` files.
---@param ws NuxifierWorkspace
---@param project NuxifierProject
---@param cfg NuxifierConfig
---@param cb fun(tool: ("biber" | "bibtex" | nil), sig: string | nil, bbl_exists: boolean)
local function compute_bib_signature_async(ws, project, cfg, cb)
  local bib_pref = cfg.compiler.bib_tool
  if bib_pref == "none" then
    vim.schedule(function()
      cb(nil, nil, false)
    end)
    return
  end

  local bcf_path = vim.fs.joinpath(ws.build_dir, project.jobname .. ".bcf")
  local aux_path = vim.fs.joinpath(ws.build_dir, project.jobname .. ".aux")
  local bbl_path = vim.fs.joinpath(ws.build_dir, project.jobname .. ".bbl")

  local function sha256_chunks(chunks)
    local encoded = {}
    for _, chunk in ipairs(chunks) do
      local safe = tostring(chunk):gsub("\\", "\\\\"):gsub("%z", "\\x00")
      table.insert(encoded, string.format("%d:%s", #safe, safe))
    end
    return vim.fn.sha256(table.concat(encoded, "|"))
  end

  local function finish_with_bbl(tool, chunks)
    local sig = sha256_chunks(chunks)
    vim.uv.fs_stat(bbl_path, function(st_err, st)
      local exists = (not st_err) and st ~= nil and st.type == "file"
      vim.schedule(function()
        cb(tool, sig, exists)
      end)
    end)
  end

  local function try_bibtex()
    if bib_pref ~= "auto" and bib_pref ~= "bibtex" then
      cb(nil, nil, false)
      return
    end

    collect_bibtex_aux_async(ws.build_dir, aux_path, function(has_bibdata, bib_lines, bib_names)
      if not has_bibdata then
        cb(nil, nil, false)
        return
      end

      local resolved_paths = {}
      local lookup_order = {}
      for _, name in ipairs(bib_names) do
        local resolved = resolve_bib_resource(ws, name)
        table.insert(lookup_order, { name = name, path = resolved })
        if resolved then
          table.insert(resolved_paths, resolved)
        end
      end

      read_files_async(resolved_paths, function(contents)
        local by_path = {}
        for i, p in ipairs(resolved_paths) do
          by_path[p] = contents[i] or ""
        end
        local chunks = { "bibtex", table.concat(bib_lines, "\n") }
        for _, item in ipairs(lookup_order) do
          if item.path then
            table.insert(chunks, item.name)
            table.insert(chunks, by_path[item.path] or "")
          else
            table.insert(chunks, item.name)
            table.insert(chunks, "<missing>")
          end
        end
        finish_with_bbl("bibtex", chunks)
      end)
    end)
  end

  if bib_pref == "auto" or bib_pref == "biber" then
    read_file_async(bcf_path, function(bcf_data)
      if bcf_data and #bcf_data > 0 then
        local ds_set = {}
        local ds_names = {}
        for ds in bcf_data:gmatch("<bcf:datasource[^>]*>([^<]+)</bcf:datasource>") do
          local trimmed = vim.trim(ds)
          if trimmed ~= "" and not ds_set[trimmed] then
            ds_set[trimmed] = true
            table.insert(ds_names, trimmed)
          end
        end
        table.sort(ds_names)

        local resolved_paths = {}
        local lookup_order = {}
        for _, name in ipairs(ds_names) do
          local resolved = resolve_bib_resource(ws, name)
          table.insert(lookup_order, { name = name, path = resolved })
          if resolved then
            table.insert(resolved_paths, resolved)
          end
        end

        read_files_async(resolved_paths, function(contents)
          local by_path = {}
          for i, p in ipairs(resolved_paths) do
            by_path[p] = contents[i] or ""
          end
          local chunks = { "biber", bcf_data }
          for _, item in ipairs(lookup_order) do
            if item.path then
              table.insert(chunks, item.name)
              table.insert(chunks, by_path[item.path] or "")
            else
              table.insert(chunks, item.name)
              table.insert(chunks, "<missing>")
            end
          end
          finish_with_bbl("biber", chunks)
        end)
      else
        try_bibtex()
      end
    end)
  else
    try_bibtex()
  end
end

---Build a safe public snapshot of a project's internal queue state.
---@param entry table
---@return table
local function snapshot_entry(entry)
  local active_pid = nil
  if entry.active_run and entry.active_run.current_step and not entry.active_run.current_step.exited then
    active_pid = entry.active_run.current_step.pid
  end

  local mode = entry.last_mode
  if entry.active_run then
    mode = entry.active_run.req.mode
  elseif entry.pending_req then
    mode = entry.pending_req.mode
  end

  return {
    state = entry.state,
    project = vim.deepcopy(entry.project),
    mode = mode,
    engine = entry.project.engine,
    root = entry.project.root_dir,
    active_pid = active_pid,
    active_pgid = active_pid,
    has_active_run = entry.active_run ~= nil,
    has_timer = entry.timer ~= nil,
    pending_req = entry.pending_req and vim.deepcopy(entry.pending_req) or nil,
    last_duration_ms = entry.last_duration_ms,
    ema_build_ms = entry.ema_build_ms,
    has_completed_full_build = entry.has_completed_full_build == true,
    needs_synctex_refresh = entry.needs_synctex_refresh == true,
    last_result = entry.last_result and vim.deepcopy(entry.last_result) or nil,
    run_count = entry.run_count,
    engine_invocations = entry.engine_invocations,
    bib_invocations = entry.bib_invocations,
    bib_tool = entry.bib_tool_used,
    bib_hash = entry.bib_hash,
    preamble_cached = entry.preamble_cached == true,
    preamble_poisoned = entry.preamble_poisoned == true,
    preamble_hash = entry.preamble_hash,
    preamble_dumps = entry.preamble_dumps,
    warm_worker_ready = warm_worker.is_ready(entry.project.project_hash),
    errors = entry.errors or 0,
    warnings = entry.warnings or 0,
    last_diagnostics = vim.deepcopy(entry.last_diagnostics or {}),
    last_log_path = entry.last_log_path,
    last_sync_meta = entry.last_sync_meta and vim.deepcopy(entry.last_sync_meta) or nil,
    ws_base_dir = (entry.ws and entry.ws.base_dir) or nil,
  }
end

---Notify the registered status listener (if any) about a state update.
---@param entry table
local function notify_state_change(entry)
  if states[entry.project.project_hash] ~= entry then
    return
  end
  if type(state_listener) == "function" then
    pcall(state_listener, entry.project, snapshot_entry(entry))
  end
end

---Get or create a queue state record for a project.
---@param project NuxifierProject
---@return table
local function ensure_entry(project)
  if type(project) ~= "table" or type(project.project_hash) ~= "string" or project.project_hash == "" then
    error("nuxifier.compiler: invalid project (missing project_hash)", 2)
  end

  local entry = states[project.project_hash]
  if not entry then
    entry = {
      project = vim.deepcopy(project),
      state = "idle",
      timer = nil,
      debounce_started_at = nil,
      active_run = nil,
      pending_req = nil,
      pending_callbacks = {},
      ws = nil,
      last_result = nil,
      last_duration_ms = nil,
      ema_build_ms = nil,
      last_mode = "full",
      bib_hash = nil,
      bib_tool_used = nil,
      has_completed_full_build = false,
      last_aux_ref_sig = nil,
      needs_synctex_refresh = false,
      run_count = 0,
      engine_invocations = 0,
      bib_invocations = 0,
      preamble_cached = false,
      preamble_poisoned = false,
      preamble_hash = nil,
      preamble_dumps = 0,
      errors = 0,
      warnings = 0,
      last_diagnostics = {},
      last_log_path = nil,
      last_sync_meta = nil,
      last_diag_run_id = 0,
      dying_steps = {},
      alt_slot = false,
      seq = 0,
    }
    states[project.project_hash] = entry
  else
    entry.project = vim.deepcopy(project)
  end
  return entry
end

---Construct a NuxifierBuildResult record.
---@param project NuxifierProject
---@param req NuxifierBuildRequest
---@param opts table
---@return NuxifierBuildResult
local function make_result(project, req, opts)
  return {
    ok = opts.ok == true,
    mode = req.mode,
    engine = project.engine,
    used_fmt = opts.used_fmt == true,
    used_warm_worker = opts.used_warm_worker == true,
    pdf_updated = opts.pdf_updated == true,
    live_pdf = opts.live_pdf,
    live_synctex = opts.live_synctex,
    log_path = opts.log_path,
    duration_ms = opts.duration_ms or 0,
    exit_code = opts.exit_code ~= nil and opts.exit_code or -1,
    cancelled = opts.cancelled == true,
    line_offset = opts.line_offset or 0,
    source_override = opts.source_override,
  }
end

---Send SIGTERM to a detached process group, escalating to SIGKILL after cancel_grace_ms.
---@param step table
---@param grace_ms integer
local function kill_step_process_group(step, grace_ms)
  if not step then
    return
  end
  close_handle(step.timeout_timer)
  step.timeout_timer = nil

  if step.exited or step.kill_initiated then
    return
  end

  local pid = step.pid
  if type(pid) ~= "number" or pid <= 1 then
    return
  end
  step.kill_initiated = true

  local ok_term, _, err_name = vim.uv.kill(-pid, "sigterm")
  if not ok_term and err_name == "ESRCH" then
    pcall(vim.uv.kill, pid, "sigterm")
  end

  if grace_ms <= 0 then
    if not step.exited then
      local ok_kill, _, kerr = vim.uv.kill(-pid, "sigkill")
      if not ok_kill and kerr == "ESRCH" then
        pcall(vim.uv.kill, pid, "sigkill")
      end
    end
    return
  end

  local gtimer = vim.uv.new_timer()
  if not gtimer then
    return
  end
  step.grace_timer = gtimer
  gtimer:start(grace_ms, 0, function()
    close_handle(gtimer)
    if step.grace_timer == gtimer then
      step.grace_timer = nil
    end
    if not step.exited and type(step.pid) == "number" and step.pid > 1 then
      local ok_kill, _, kerr = vim.uv.kill(-step.pid, "sigkill")
      if not ok_kill and kerr == "ESRCH" then
        pcall(vim.uv.kill, step.pid, "sigkill")
      end
    end
  end)
end

---Spawn a single detached subprocess step inside an active build run.
---@param run table
---@param cmd string[]
---@param opts { cwd: string, env: table<string, string>, timeout_ms: integer }
---@param on_step_done fun(step_res: table)
local function spawn_step(run, cmd, opts, on_step_done)
  if run.cancelled then
    vim.schedule(function()
      on_step_done({
        code = -1,
        signal = 0,
        stdout = "",
        stderr = "",
        cancelled = true,
        timed_out = false,
      })
    end)
    return
  end

  if vim.fn.executable(cmd[1]) ~= 1 then
    vim.schedule(function()
      on_step_done({
        code = 127,
        signal = 0,
        stdout = "",
        stderr = "executable not found: " .. tostring(cmd[1]),
        cancelled = false,
        timed_out = false,
      })
    end)
    return
  end

  local grace_ms = run.cfg.compiler.cancel_grace_ms or 150
  local step = {
    pid = nil,
    exited = false,
    kill_initiated = false,
    timed_out = false,
    proc = nil,
    grace_timer = nil,
    timeout_timer = nil,
  }
  step.kill = function(immediate)
    if immediate then
      kill_step_process_group(step, 0)
    else
      kill_step_process_group(step, grace_ms)
    end
  end
  run.current_step = step

  local ok_spawn, proc_or_err = pcall(vim.system, cmd, {
    cwd = opts.cwd,
    env = opts.env,
    text = true,
    detach = true,
  }, function(res)
    -- Stop timers synchronously in the libuv callback before scheduling to prevent PID reuse races.
    step.exited = true
    if run.entry and run.entry.dying_steps then
      run.entry.dying_steps[step] = nil
    end
    close_handle(step.grace_timer)
    step.grace_timer = nil
    close_handle(step.timeout_timer)
    step.timeout_timer = nil

    vim.schedule(function()
      if run.current_step == step then
        run.current_step = nil
      end
      on_step_done({
        code = res.code ~= nil and res.code or -1,
        signal = res.signal or 0,
        stdout = res.stdout or "",
        stderr = res.stderr or "",
        cancelled = run.cancelled,
        timed_out = step.timed_out,
      })
    end)
  end)

  if not ok_spawn then
    step.exited = true
    if run.current_step == step then
      run.current_step = nil
    end
    vim.schedule(function()
      on_step_done({
        code = -1,
        signal = 0,
        stdout = "",
        stderr = tostring(proc_or_err),
        cancelled = run.cancelled,
        timed_out = false,
      })
    end)
    return
  end

  step.proc = proc_or_err
  step.pid = proc_or_err.pid

  local timeout_ms = opts.timeout_ms
  if type(timeout_ms) == "number" and timeout_ms > 0 then
    local ttimer = vim.uv.new_timer()
    if ttimer then
      step.timeout_timer = ttimer
      ttimer:start(timeout_ms, 0, function()
        close_handle(ttimer)
        if step.timeout_timer == ttimer then
          step.timeout_timer = nil
        end
        if not step.exited then
          step.timed_out = true
          step.kill()
        end
      end)
    end
  end

  if run.cancelled and not step.exited then
    step.kill()
  end
end

---Build TeX engine argument vector.
---@param run table
---@return string[]
local function build_engine_cmd(run)
  local cmd = { run.project.engine }
  if run.used_fmt and type(run.fmt_path) == "string" and run.fmt_path ~= "" then
    table.insert(cmd, "-fmt=" .. run.fmt_path)
  end

  local is_edit_draft = (run.req.trigger == "edit") and not run.req.sync_to_root
  local synctex_enabled = not (run.cfg.synctex and run.cfg.synctex.enabled == false)
  local desired_synctex_flag = nil
  run.expected_synctex_ext = nil
  run.skipped_synctex = false
  if synctex_enabled then
    if is_edit_draft then
      local mode = run.cfg.compiler and run.cfg.compiler.draft_synctex or "uncompressed"
      if mode == "off" and run.req.in_insert then
        desired_synctex_flag = "-synctex=0"
        run.skipped_synctex = true
      elseif mode == "uncompressed" then
        desired_synctex_flag = "-synctex=-1"
        run.expected_synctex_ext = ".synctex"
      else
        desired_synctex_flag = "-synctex=1"
        run.expected_synctex_ext = ".synctex.gz"
      end
    else
      desired_synctex_flag = "-synctex=1"
      run.expected_synctex_ext = ".synctex.gz"
    end
  end

  local has_shell_escape = false
  local has_interaction = false
  local has_file_line_error = false
  local has_halt_on_error = false
  local has_synctex = false
  for _, arg in ipairs(run.cfg.compiler.extra_args or {}) do
    local pushed_arg = arg
    if arg == "-shell-escape" or arg == "--shell-escape" then
      has_shell_escape = true
    elseif vim.startswith(arg, "-interaction=") or vim.startswith(arg, "--interaction=") then
      has_interaction = true
    elseif
      arg == "-file-line-error"
      or arg == "--file-line-error"
      or arg == "-no-file-line-error"
      or arg == "--no-file-line-error"
    then
      has_file_line_error = true
    elseif arg == "-halt-on-error" or arg == "--halt-on-error" then
      has_halt_on_error = true
    elseif vim.startswith(arg, "-synctex=") or vim.startswith(arg, "--synctex=") then
      has_synctex = true
      if is_edit_draft and desired_synctex_flag and (arg == "-synctex=1" or arg == "--synctex=1") then
        pushed_arg = desired_synctex_flag
      end
    end
    table.insert(cmd, pushed_arg)
  end
  if not has_synctex and desired_synctex_flag then
    table.insert(cmd, desired_synctex_flag)
  end
  if not has_interaction then
    table.insert(cmd, "-interaction=nonstopmode")
  end
  if not has_file_line_error then
    table.insert(cmd, "-file-line-error")
  end
  if not has_halt_on_error then
    table.insert(cmd, "-halt-on-error")
  end
  if run.cfg.compiler.shell_escape and not has_shell_escape then
    table.insert(cmd, "-shell-escape")
  end
  table.insert(cmd, "-jobname=" .. run.jobname)
  table.insert(cmd, "-output-directory=" .. (run.build_dir or run.ws.build_dir))

  local tex_arg = run.tex_input
  if
    is_edit_draft
    and run.project.engine == "pdflatex"
    and not run.skip_padding
    and type(run.tex_input) == "string"
    and not run.tex_input:find('"', 1, true)
  then
    local prefix = ""
    if run.cfg.compiler and run.cfg.compiler.draft_uncompressed_pdf then
      prefix = prefix .. "\\pdfcompresslevel=0\\pdfobjcompresslevel=0"
    end
    if run.cfg.compiler and run.cfg.compiler.draft_nofiles and run.req.mode == "full" and run.allow_draft_nofiles then
      prefix = prefix .. "\\nofiles"
    end
    if prefix ~= "" then
      tex_arg = prefix .. '\\input{"' .. run.tex_input .. '"}'
    end
  end

  table.insert(cmd, tex_arg)
  return cmd
end

---Resolve the 1-indexed cursor line for a target buffer.
---@param bufnr integer
---@param explicit_line integer | nil
---@return integer | nil
local function resolve_cursor_line(bufnr, explicit_line)
  if type(explicit_line) == "number" and explicit_line >= 1 then
    return math.floor(explicit_line)
  end
  if vim.api.nvim_win_get_buf(0) == bufnr then
    local ok_cur, pos = pcall(vim.api.nvim_win_get_cursor, 0)
    if ok_cur and type(pos) == "table" and type(pos[1]) == "number" and pos[1] >= 1 then
      return pos[1]
    end
  end
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == bufnr then
      local ok_cur, pos = pcall(vim.api.nvim_win_get_cursor, win)
      if ok_cur and type(pos) == "table" and type(pos[1]) == "number" and pos[1] >= 1 then
        return pos[1]
      end
    end
  end
  return nil
end

---Attempt to extract an enclosing structural unit for a partial build request.
---@param ws NuxifierWorkspace
---@param project NuxifierProject
---@param req NuxifierBuildRequest
---@param cfg NuxifierConfig
---@return NuxifierPartialSlice | nil
local function resolve_partial_slice(ws, project, req, cfg)
  local target_buf = (req.bufnr == nil or req.bufnr == 0) and vim.api.nvim_get_current_buf() or req.bufnr
  if not vim.api.nvim_buf_is_valid(target_buf) or not vim.api.nvim_buf_is_loaded(target_buf) then
    return nil
  end
  local raw_name = vim.api.nvim_buf_get_name(target_buf)
  if raw_name == "" then
    return nil
  end
  local source_file = normalize_abs(raw_name)
  local main_norm = normalize_abs(project.main_tex)
  if source_file ~= main_norm and relative_under(ws.root_dir, source_file) == nil then
    return nil
  end
  local cursor_line = resolve_cursor_line(target_buf, req.cursor_line)
  if not cursor_line then
    return nil
  end
  local active_lines = vim.api.nvim_buf_get_lines(target_buf, 0, -1, false)
  local granularity = req.granularity or (cfg.partial and cfg.partial.granularity) or "auto"
  local view_top = req.view_top
  local view_bottom = req.view_bottom
  if (view_top == nil or view_bottom == nil) and vim.api.nvim_win_get_buf(0) == target_buf then
    local ok_top, top_l = pcall(vim.fn.line, "w0")
    local ok_bot, bot_l = pcall(vim.fn.line, "w$")
    if ok_top and type(top_l) == "number" and top_l >= 1 then
      view_top = view_top or top_l
    end
    if ok_bot and type(bot_l) == "number" and bot_l >= 1 then
      view_bottom = view_bottom or bot_l
    end
  end
  return partial.find_enclosing_unit(active_lines, cursor_line, source_file, granularity, {
    bufnr = target_buf,
    view_top = view_top,
    view_bottom = view_bottom,
    margin_lines = cfg.partial and cfg.partial.viewport_margin_lines or 25,
  })
end

---Build `%`-padded preamble lines (lines 1 .. document_line - 1) for compiling against a precompiled `.fmt`.
---@param main_lines string[]
---@param plan NuxifierPreamblePlan
---@param document_line integer
---@return string[]
local function build_padded_preamble_lines(main_lines, plan, document_line)
  local out = {}
  local split = math.min(plan.split_line, document_line)
  for i = 1, split - 1 do
    out[i] = "%"
  end
  for i = split, document_line - 1 do
    out[i] = main_lines[i]
  end
  return out
end

---Build and write `src/partial_main.tex` and configure `run` for a `-jobname=partial` compile.
---@param run table
---@param use_fmt boolean
---@param skip_padding boolean | nil
---@return boolean ok
local function prepare_partial_input(run, use_fmt, skip_padding)
  local slice = run.partial_slice
  local main_lines = run.orig_main_lines
  local doc_line = run.partial_document_line
  if not slice or type(main_lines) ~= "table" or type(doc_line) ~= "number" or doc_line <= 1 then
    return false
  end

  local plan = run.preamble_plan
  local padded = false
  local use_endofdump = false
  local preamble_lines = {}
  if use_fmt and skip_padding and plan and plan.supported then
    use_endofdump = true
    for _, line in ipairs(plan.tail_lines or {}) do
      table.insert(preamble_lines, line)
    end
  elseif use_fmt and plan and plan.supported and type(plan.split_line) == "number" and plan.split_line > 1 then
    preamble_lines = build_padded_preamble_lines(main_lines, plan, doc_line)
    padded = true
  else
    for i = 1, doc_line - 1 do
      preamble_lines[i] = main_lines[i]
    end
  end

  local main_aux_path = nil
  if run.cfg.partial and run.cfg.partial.import_main_aux then
    local candidate = vim.fs.joinpath(run.ws.build_dir, run.project.jobname .. ".aux")
    local st = vim.uv.fs_stat(candidate)
    if st and st.type == "file" and st.size > 0 then
      main_aux_path = candidate
    end
  end

  local is_edit_draft = (run.req.trigger == "edit") and not run.req.sync_to_root
  local uncompressed_pdf = use_endofdump
    and is_edit_draft
    and (run.project.engine == "pdflatex")
    and (run.cfg.compiler and run.cfg.compiler.draft_uncompressed_pdf == true)

  local partial_doc = partial.build_document(preamble_lines, slice, {
    main_aux_path = main_aux_path,
    use_nofiles = true,
    padded_preamble = padded,
    use_endofdump = use_endofdump,
    uncompressed_pdf = uncompressed_pdf,
  })

  local synth_path = shadow.write_entrypoint(run.ws, "partial_main.tex", partial_doc.lines)
  if not synth_path then
    return false
  end

  local target_build_dir = run.build_dir or run.ws.build_dir
  run.jobname = "partial"
  run.tex_input = synth_path
  run.build_pdf = vim.fs.joinpath(target_build_dir, "partial.pdf")
  run.live_pdf = vim.fs.joinpath(run.ws.live_dir, run.project.jobname .. ".pdf")
  run.live_synctex = vim.fs.joinpath(run.ws.live_dir, run.project.jobname .. ".synctex.gz")
  run.log_path = vim.fs.joinpath(target_build_dir, "partial.log")
  run.root_pdf = nil
  run.line_offset = partial_doc.line_offset
  run.source_override = slice.source_file
  run.synthetic_file = synth_path
  run.partial_padded = padded
  return true
end

---Convert a partial build run cleanly back to a full build when no enclosing unit or preamble is available.
---@param entry table
---@param run table
local function fallback_run_to_full(entry, run)
  local target_build_dir = run.build_dir or run.ws.build_dir
  run.req.mode = "full"
  run.partial_slice = nil
  run.partial_document_line = nil
  run.partial_padded = false
  run.jobname = run.project.jobname
  run.tex_input = run.orig_main_shadow or run.project.main_tex
  run.build_pdf = vim.fs.joinpath(target_build_dir, run.project.jobname .. ".pdf")
  run.live_pdf = vim.fs.joinpath(run.ws.live_dir, run.project.jobname .. ".pdf")
  run.live_synctex = vim.fs.joinpath(run.ws.live_dir, run.project.jobname .. ".synctex.gz")
  run.log_path = vim.fs.joinpath(target_build_dir, run.project.jobname .. ".log")
  run.root_pdf = (run.req.sync_to_root == true)
      and vim.fs.joinpath(run.project.root_dir, run.project.jobname .. ".pdf")
    or nil
  run.line_offset = 0
  run.source_override = nil
  run.synthetic_file = nil
  entry.last_mode = "full"
  notify_state_change(entry)
end

---Restore unpadded main.tex (or unpadded partial_main.tex) input when falling back from `-fmt` to plain `pdflatex`.
---@param run table
local function restore_plain_main_input(run)
  run.skip_padding = false
  if run.req and run.req.mode == "partial" and run.partial_slice then
    prepare_partial_input(run, false, false)
    return
  end

  if not run.padded_main_written then
    return
  end
  run.padded_main_written = false
  local main_norm = normalize_abs(run.project.main_tex)
  if run.orig_main_was_shadowed and run.orig_main_lines and run.main_relpath then
    local restored_path = shadow.write_entrypoint(run.ws, run.main_relpath, run.orig_main_lines)
    if restored_path then
      run.ws.shadowed_files[main_norm] = restored_path
      run.tex_input = restored_path
      return
    end
  end

  local synthetic_path = run.ws.shadowed_files[main_norm]
  if synthetic_path and vim.uv.fs_stat(synthetic_path) ~= nil then
    pcall(vim.uv.fs_unlink, synthetic_path)
  end
  run.ws.shadowed_files[main_norm] = nil
  run.tex_input = run.project.main_tex
end

---Determine whether a failed `-fmt` engine pass should retry once with plain `pdflatex`.
---@param run table
---@param step_res table
---@return boolean
local function should_retry_without_fmt(run, step_res)
  if not run.used_fmt or run.fmt_fallback_tried then
    return false
  end
  if is_format_load_error(step_res) then
    return true
  end
  local plan = run.preamble_plan
  if not plan or not plan.hash or not run.fmt_path then
    return true
  end
  return not preamble.is_verified(run.project.project_hash, plan.hash, run.fmt_path)
end

local start_pending_run

---Complete an active run, parse diagnostics asynchronously, update state, invoke callbacks, and start queued work if ready.
---@param entry table
---@param run table
---@param outcome { ok: boolean, cancelled: boolean, exit_code: integer, pdf_updated: boolean }
local function finish_run(entry, run, outcome)
  if run.finishing or run.finished then
    return
  end
  run.finishing = true

  if run.current_step then
    close_handle(run.current_step.grace_timer)
    run.current_step.grace_timer = nil
    close_handle(run.current_step.timeout_timer)
    run.current_step.timeout_timer = nil
    run.current_step = nil
  end

  local duration_ms = (vim.uv.hrtime() - run.t0) / 1e6
  local live_pdf = (run.live_pdf and vim.uv.fs_stat(run.live_pdf) ~= nil) and run.live_pdf or nil
  local live_synctex = find_existing_synctex(run.live_pdf, run.expected_synctex_ext)
  if not live_synctex and run.live_synctex and vim.uv.fs_stat(run.live_synctex) ~= nil then
    live_synctex = run.live_synctex
  end
  local log_path = (run.log_path and vim.uv.fs_stat(run.log_path) ~= nil) and run.log_path or nil

  ---@type NuxifierSyncMeta
  local build_meta = {
    mode = run.req.mode,
    live_pdf = live_pdf,
    line_offset = run.line_offset or 0,
    source_override = run.source_override,
    synthetic_file = run.synthetic_file,
    slice_start_line = run.partial_slice and run.partial_slice.start_line or nil,
    slice_end_line = run.partial_slice and run.partial_slice.end_line or nil,
  }

  ---@param final_outcome { ok: boolean, cancelled: boolean, exit_code: integer, pdf_updated: boolean }
  ---@param diag_items NuxifierDiagnosticItem[] | nil
  ---@param diag_counts NuxifierDiagnosticCounts | nil
  local function finalize(final_outcome, diag_items, diag_counts)
    if run.finished then
      return
    end
    run.finished = true

    local result = make_result(run.project, run.req, {
      ok = final_outcome.ok,
      used_fmt = run.used_fmt == true,
      used_warm_worker = run.used_warm_worker == true,
      pdf_updated = final_outcome.pdf_updated,
      live_pdf = live_pdf,
      live_synctex = live_synctex,
      log_path = log_path,
      duration_ms = duration_ms,
      exit_code = final_outcome.exit_code,
      cancelled = final_outcome.cancelled,
      line_offset = run.line_offset or 0,
      source_override = run.source_override,
    })

    if entry.active_run == run then
      entry.active_run = nil
    end

    entry.last_result = result
    if final_outcome.pdf_updated then
      entry.last_sync_meta = vim.deepcopy(build_meta)
    end
    if log_path then
      entry.last_log_path = log_path
    end
    if not final_outcome.cancelled then
      entry.last_duration_ms = duration_ms
      if final_outcome.ok and run.reruns_done == 0 and run.bib_runs_done == 0 then
        entry.ema_build_ms = entry.ema_build_ms and (0.7 * entry.ema_build_ms + 0.3 * duration_ms) or duration_ms
      end
      if diag_items ~= nil and diag_counts ~= nil then
        entry.last_diag_run_id = math.max(entry.last_diag_run_id or 0, run.id)
        entry.errors = diag_counts.errors or 0
        entry.warnings = diag_counts.warnings or 0
        entry.last_diagnostics = diag_items
      end
    end

    local should_drain_now = false
    if not entry.active_run and entry.pending_req then
      local min_drain = math.min(run.cfg.debounce_ms or 0, run.cfg.debounce_boundary_ms or 15)
      should_drain_now = (not entry.timer)
        or (not final_outcome.cancelled and run.cfg.smart_debounce ~= false and duration_ms >= min_drain)
    end

    if entry.pending_req then
      if entry.timer and not should_drain_now then
        entry.state = "debouncing"
      else
        entry.state = "compiling"
      end
    elseif final_outcome.cancelled or final_outcome.ok then
      entry.state = "idle"
    else
      entry.state = "error"
    end

    notify_state_change(entry)

    local cb_err = nil
    for _, cb in ipairs(run.callbacks) do
      local ok_cb, err_cb = pcall(cb, result)
      if not ok_cb and not cb_err then
        cb_err = err_cb
      end
    end

    if not entry.active_run and entry.pending_req and should_drain_now then
      if entry.timer then
        close_handle(entry.timer)
        entry.timer = nil
      end
      start_pending_run(entry)
    end

    if cb_err then
      error(cb_err, 0)
    end
  end

  if outcome.cancelled or run.cancelled or not run.ws then
    finalize(outcome, nil, nil)
    return
  end

  ---@param tex_items NuxifierDiagnosticItem[]
  ---@return NuxifierDiagnosticItem[] all_items
  ---@return NuxifierDiagnosticCounts counts
  local function merge_and_publish_diagnostics(tex_items)
    ---@type NuxifierDiagnosticItem[]
    local all_items = {}
    local seen = {}
    local function append_item(item)
      if type(item) ~= "table" then
        return
      end
      if type(item.file) ~= "string" or item.file == "" then
        item.file = run.project.main_tex
      end
      local key = string.format(
        "%s|%d|%d|%s|%s",
        item.file,
        item.lnum or 0,
        item.severity or 0,
        item.source or "nuxifier",
        item.message or ""
      )
      if not seen[key] then
        seen[key] = true
        table.insert(all_items, item)
      end
    end

    for _, item in ipairs(tex_items or {}) do
      append_item(item)
    end

    if type(run.bib_outputs) == "table" and #run.bib_outputs > 0 then
      local combined_bib = table.concat(run.bib_outputs, "\n")
      local bib_items = parser.parse_log_text(combined_bib, run.ws, build_meta, run.cfg)
      for _, item in ipairs(bib_items) do
        append_item(item)
      end
    end

    local counts = parser.publish_diagnostics(all_items, run.project.root_dir)
    return all_items, counts
  end

  -- Fast path: on clean edit builds, release active_run and drain pending edits BEFORE log parsing.
  if outcome.ok and run.req.trigger == "edit" then
    if entry.errors and entry.errors > 0 then
      entry.errors = 0
      entry.last_diagnostics = {}
      parser.publish_diagnostics({}, run.project.root_dir)
    end

    local mode_str = (vim.api.nvim_get_mode().mode or "n")
    local in_insert = (run.req.in_insert == true) or vim.startswith(mode_str, "i") or vim.startswith(mode_str, "R")
    local diag_cfg = run.cfg.diagnostics or {}
    local skip_log_parse = in_insert and (diag_cfg.update_in_insert ~= true) and (diag_cfg.parse_in_insert ~= true)

    finalize(outcome, nil, nil)

    if not skip_log_parse and log_path then
      local captured_run_id = run.id
      parser.parse_log_async(log_path, run.ws, build_meta, run.cfg, function(tex_items)
        if states[entry.project.project_hash] ~= entry or captured_run_id < (entry.last_diag_run_id or 0) then
          return
        end
        local all_items, counts = merge_and_publish_diagnostics(tex_items or {})
        entry.last_diag_run_id = captured_run_id
        entry.errors = counts.errors or 0
        entry.warnings = counts.warnings or 0
        entry.last_diagnostics = all_items
        notify_state_change(entry)
      end)
    end
    return
  end

  ---@param tex_items NuxifierDiagnosticItem[]
  local function publish_and_finalize(tex_items)
    if run.cancelled or states[entry.project.project_hash] ~= entry then
      finalize({
        ok = false,
        cancelled = true,
        exit_code = outcome.exit_code,
        pdf_updated = outcome.pdf_updated,
      }, nil, nil)
      return
    end

    local all_items, counts = merge_and_publish_diagnostics(tex_items)
    finalize(outcome, all_items, counts)
  end

  if log_path then
    parser.parse_log_async(log_path, run.ws, build_meta, run.cfg, function(tex_items)
      publish_and_finalize(tex_items or {})
    end)
  else
    vim.schedule(function()
      publish_and_finalize({})
    end)
  end
end

---Launch an async build pipeline for `entry`.
---@param entry table
---@param req NuxifierBuildRequest
---@param callbacks (fun(result: NuxifierBuildResult))[]
local function start_run(entry, req, callbacks)
  entry.run_count = entry.run_count + 1
  entry.seq = entry.seq + 1

  local cfg = config.get()
  local project = vim.deepcopy(entry.project)
  local run_req = vim.deepcopy(req)
  local run = {
    id = entry.seq,
    entry = entry,
    project = project,
    req = run_req,
    cfg = cfg,
    callbacks = callbacks,
    cancelled = false,
    finishing = false,
    finished = false,
    t0 = vim.uv.hrtime(),
    current_step = nil,
    ws = nil,
    build_dir = nil,
    env = nil,
    jobname = project.jobname,
    tex_input = project.main_tex,
    build_pdf = nil,
    live_pdf = nil,
    live_synctex = nil,
    log_path = nil,
    root_pdf = nil,
    reruns_done = 0,
    bib_runs_done = 0,
    bib_outputs = {},
    last_exit_code = 0,
    used_fmt = false,
    used_warm_worker = false,
    warm_ctx = nil,
    warm_fallback_tried = false,
    warm_saved_use_fmt = false,
    warm_saved_fmt_path = nil,
    warm_saved_skip_padding = false,
    warm_saved_build_pdf = nil,
    warm_saved_log_path = nil,
    warm_saved_line_offset = 0,
    warm_saved_source_override = nil,
    warm_saved_synthetic_file = nil,
    include_targets = nil,
    fmt_path = nil,
    preamble_plan = nil,
    fmt_fallback_tried = false,
    fmt_fallback_poisoned = false,
    orig_main_lines = nil,
    orig_main_shadow = nil,
    orig_main_was_shadowed = false,
    main_relpath = nil,
    padded_main_written = false,
    partial_slice = nil,
    partial_document_line = nil,
    partial_padded = false,
    line_offset = 0,
    source_override = nil,
    synthetic_file = nil,
  }

  entry.active_run = run
  entry.state = "compiling"
  entry.last_mode = run.req.mode
  notify_state_change(entry)

  local ws, ws_err = shadow.ensure(project, cfg)
  if not ws then
    vim.schedule(function()
      finish_run(entry, run, {
        ok = false,
        cancelled = run.cancelled,
        exit_code = -1,
        pdf_updated = false,
      })
    end)
    local _ = ws_err
    return
  end

  -- Preserve previously tracked shadowed files and ticks so unchanged dirty buffers skip rewrites.
  if entry.ws and entry.ws.base_dir == ws.base_dir then
    ws.shadowed_files = entry.ws.shadowed_files or {}
    ws.synced_ticks = entry.ws.synced_ticks or {}
  end

  local main_norm = normalize_abs(project.main_tex)
  local mem_main_lines, mem_main_dirty = shadow.get_loaded_buffer_lines(main_norm)
  -- If main.tex is dirty and we already have a cached padded .fmt plan, skip unpadded write in sync_buffers
  -- and let launch_engine write the padded main.tex once.
  local skip_write_paths = nil
  if
    mem_main_dirty
    and mem_main_lines
    and run.req.mode == "full"
    and cfg.preamble
    and cfg.preamble.enabled
    and cfg.preamble.mode ~= "off"
    and entry.preamble_cached
    and not run.req.rebuild_preamble
  then
    skip_write_paths = { [main_norm] = true }
  end

  local _, sync_err = shadow.sync_buffers(ws, nil, skip_write_paths and { skip_write_paths = skip_write_paths } or nil)
  if sync_err then
    vim.schedule(function()
      finish_run(entry, run, {
        ok = false,
        cancelled = run.cancelled,
        exit_code = -1,
        pdf_updated = false,
      })
    end)
    return
  end

  entry.ws = ws
  run.ws = ws
  run.build_dir = ws.build_dir
  if
    run.req.trigger == "edit"
    and cfg.compiler
    and cfg.compiler.double_buffer_build
    and entry.has_completed_full_build
    and next(entry.dying_steps) ~= nil
  then
    local slot_name = entry.alt_slot and "build_b" or "build_a"
    entry.alt_slot = not entry.alt_slot
    local alt_dir = vim.fs.joinpath(ws.base_dir, slot_name)
    if mkdir_p(alt_dir) then
      for _, ext in ipairs({ ".aux", ".bbl", ".bcf" }) do
        local src_f = vim.fs.joinpath(ws.build_dir, project.jobname .. ext)
        local dst_f = vim.fs.joinpath(alt_dir, project.jobname .. ext)
        local st_f = vim.uv.fs_stat(src_f)
        if st_f and st_f.type == "file" and st_f.size > 0 then
          pcall(vim.uv.fs_copyfile, src_f, dst_f)
        end
      end
      run.build_dir = alt_dir
    end
  end
  run.env = shadow.build_env(ws)

  if run.req.rebuild_preamble then
    preamble.clear_poison(project.project_hash)
    preamble.clear_cache(ws)
    warm_worker.stop(project.project_hash)
    warm_worker.clear_poison(project.project_hash)
    entry.preamble_cached = false
    entry.preamble_poisoned = false
    entry.preamble_hash = nil
    notify_state_change(entry)
  end

  local orig_shadow = ws.shadowed_files[main_norm]
  run.orig_main_shadow = orig_shadow
  run.orig_main_was_shadowed = orig_shadow ~= nil
  run.main_relpath = relative_under(ws.root_dir, main_norm) or vim.fs.basename(main_norm)
  run.tex_input = orig_shadow or project.main_tex
  run.live_pdf = vim.fs.joinpath(ws.live_dir, project.jobname .. ".pdf")
  run.live_synctex = vim.fs.joinpath(ws.live_dir, project.jobname .. ".synctex.gz")
  run.skip_padding = false
  run.allow_draft_nofiles = false
  run.ref_sig = nil
  run.expected_synctex_ext = nil
  run.skipped_synctex = false
  run.skipped_main_sync_write = (skip_write_paths ~= nil)

  if run.req.mode == "partial" then
    local slice = resolve_partial_slice(ws, project, run.req, cfg)
    if slice then
      run.partial_slice = slice
      run.jobname = "partial"
      run.build_pdf = vim.fs.joinpath(run.build_dir, "partial.pdf")
      run.log_path = vim.fs.joinpath(run.build_dir, "partial.log")
      run.root_pdf = nil
      run.source_override = slice.source_file
      local slice_includes = extract_include_targets(table.concat(slice.lines, "\n"))
      if #slice_includes > 0 then
        shadow.ensure_include_dirs(ws, slice_includes)
      end
    else
      fallback_run_to_full(entry, run)
    end
  else
    run.build_pdf = vim.fs.joinpath(run.build_dir, run.jobname .. ".pdf")
    run.log_path = vim.fs.joinpath(run.build_dir, run.jobname .. ".log")
    run.root_pdf = (run.req.sync_to_root == true)
        and vim.fs.joinpath(project.root_dir, run.jobname .. ".pdf")
      or nil
  end

  local function promote_pdf()
    if run.cancelled then
      finish_run(entry, run, {
        ok = false,
        cancelled = true,
        exit_code = -1,
        pdf_updated = false,
      })
      return
    end

    stage_and_swap_pdf_async(
      run.build_pdf,
      run.live_pdf,
      run.root_pdf,
      function(ok_swap)
        if run.cancelled then
          finish_run(entry, run, {
            ok = false,
            cancelled = true,
            exit_code = -1,
            pdf_updated = false,
          })
          return
        end

        if not ok_swap then
          finish_run(entry, run, {
            ok = false,
            cancelled = false,
            exit_code = (run.last_exit_code ~= 0) and run.last_exit_code or 1,
            pdf_updated = false,
          })
          return
        end

        if run.req.mode == "full" and not run.req.fast_initial then
          entry.has_completed_full_build = true
          if not run.allow_draft_nofiles and type(run.ref_sig) == "string" then
            entry.last_aux_ref_sig = run.ref_sig
          end
        end
        if run.skipped_synctex then
          entry.needs_synctex_refresh = true
        elseif run.expected_synctex_ext ~= nil then
          entry.needs_synctex_refresh = false
        end

        if run.used_fmt and run.preamble_plan and run.preamble_plan.hash and run.fmt_path then
          preamble.mark_verified(project.project_hash, run.preamble_plan.hash, run.fmt_path)
          entry.preamble_cached = true
          entry.preamble_poisoned = false
        end

        if run.req.mode == "full" and not run.req.fast_initial and not run.used_warm_worker then
          if run.orig_main_lines and warm_worker.is_enabled(project, run.cfg) then
            local prewarm_ctx = warm_worker.build_context(
              project,
              ws,
              run.orig_main_lines,
              run.preamble_plan,
              run.used_fmt and run.fmt_path or nil,
              run.skip_padding == true,
              run.cfg,
              { in_insert = false, include_targets = run.include_targets }
            )
            if prewarm_ctx then
              warm_worker.prewarm(project, ws, prewarm_ctx, run.cfg)
            end
          end
        end

        finish_run(entry, run, {
          ok = true,
          cancelled = false,
          exit_code = 0,
          pdf_updated = true,
        })
      end,
      function()
        return run.cancelled
      end,
      {
        zero_copy = (run.req.trigger == "edit") and (run.root_pdf == nil),
        prefer_synctex = run.expected_synctex_ext,
      }
    )
  end

  local run_engine_pass
  local launch_engine_fn = nil

  local function check_reruns_then_promote()
    if run.cancelled then
      finish_run(entry, run, {
        ok = false,
        cancelled = true,
        exit_code = -1,
        pdf_updated = false,
      })
      return
    end

    if run.reruns_done >= run.cfg.compiler.max_reruns then
      promote_pdf()
      return
    end

    read_file_async(run.log_path, function(log_text)
      if run.cancelled then
        finish_run(entry, run, {
          ok = false,
          cancelled = true,
          exit_code = -1,
          pdf_updated = false,
        })
        return
      end

      if log_text and log_needs_rerun(log_text) then
        run.reruns_done = run.reruns_done + 1
        run_engine_pass()
      else
        promote_pdf()
      end
    end)
  end

  local function after_engine_pass(step_res)
    if run.cancelled or step_res.cancelled then
      finish_run(entry, run, {
        ok = false,
        cancelled = true,
        exit_code = step_res.code,
        pdf_updated = false,
      })
      return
    end

    if step_res.timed_out then
      finish_run(entry, run, {
        ok = false,
        cancelled = false,
        exit_code = 124,
        pdf_updated = false,
      })
      return
    end

    run.last_exit_code = step_res.code
    if step_res.code ~= 0 then
      if
        run.used_warm_worker
        and not run.warm_fallback_tried
        and run.warm_ctx
        and not warm_worker.is_verified(project.project_hash, run.warm_ctx.preamble_sig)
        and type(launch_engine_fn) == "function"
      then
        run.used_warm_worker = false
        run.warm_fallback_tried = true
        run.build_pdf = run.warm_saved_build_pdf
        run.log_path = run.warm_saved_log_path
        run.line_offset = run.warm_saved_line_offset
        run.source_override = run.warm_saved_source_override
        run.synthetic_file = run.warm_saved_synthetic_file
        launch_engine_fn(run.warm_saved_use_fmt, run.warm_saved_fmt_path, run.warm_saved_skip_padding, nil)
        return
      end

      if not run.used_warm_worker and should_retry_without_fmt(run, step_res) then
        local plan = run.preamble_plan
        if is_format_load_error(step_res) and plan and plan.hash then
          preamble.mark_poisoned(project.project_hash, plan.hash, "corrupted or incompatible .fmt file")
          run.fmt_fallback_poisoned = true
          entry.preamble_poisoned = true
        end
        restore_plain_main_input(run)
        run.used_fmt = false
        run.fmt_path = nil
        run.fmt_fallback_tried = true
        run.reruns_done = 0
        run.bib_runs_done = 0
        run.bib_outputs = {}
        entry.preamble_cached = false
        notify_state_change(entry)
        run_engine_pass()
        return
      end

      finish_run(entry, run, {
        ok = false,
        cancelled = false,
        exit_code = step_res.code,
        pdf_updated = false,
      })
      return
    end

    if run.used_warm_worker and run.warm_ctx then
      warm_worker.mark_verified(project.project_hash, run.warm_ctx.preamble_sig)
    elseif run.warm_fallback_tried and run.warm_ctx then
      warm_worker.mark_poisoned(
        project.project_hash,
        run.warm_ctx.preamble_sig,
        "warm worker failed while plain engine succeeded"
      )
    end

    if run.fmt_fallback_tried and not run.fmt_fallback_poisoned and run.preamble_plan and run.preamble_plan.hash then
      run.fmt_fallback_poisoned = true
      preamble.mark_poisoned(
        project.project_hash,
        run.preamble_plan.hash,
        "first-use .fmt compile failed while plain pdflatex succeeded"
      )
      entry.preamble_cached = false
      entry.preamble_poisoned = true
      entry.preamble_hash = run.preamble_plan.hash
      notify_state_change(entry)
    end

    -- Multi-pass bibliography and rerun pipeline applies on full builds (or first edit build).
    local allow_multipass = (run.req.mode == "full")
      and not run.req.fast_initial
      and (run.req.trigger ~= "edit" or not entry.has_completed_full_build)
    if not allow_multipass then
      promote_pdf()
      return
    end

    compute_bib_signature_async(ws, project, run.cfg, function(bib_tool, bib_sig, bbl_exists)
      if run.cancelled then
        finish_run(entry, run, {
          ok = false,
          cancelled = true,
          exit_code = -1,
          pdf_updated = false,
        })
        return
      end

      local need_bib = bib_tool ~= nil
        and bib_sig ~= nil
        and run.bib_runs_done < 2
        and run.reruns_done < run.cfg.compiler.max_reruns
        and (bib_sig ~= entry.bib_hash or bib_tool ~= entry.bib_tool_used or not bbl_exists)

      if not need_bib then
        check_reruns_then_promote()
        return
      end

      entry.bib_invocations = entry.bib_invocations + 1
      run.bib_runs_done = run.bib_runs_done + 1

      local bib_cmd
      if bib_tool == "biber" then
        bib_cmd = { "biber", "--output-directory", ws.build_dir, run.jobname }
      else
        bib_cmd = { "bibtex", run.jobname }
      end

      spawn_step(run, bib_cmd, {
        cwd = ws.build_dir,
        env = run.env,
        timeout_ms = run.cfg.compiler.timeout_ms,
      }, function(bib_res)
        if run.cancelled or bib_res.cancelled then
          finish_run(entry, run, {
            ok = false,
            cancelled = true,
            exit_code = bib_res.code,
            pdf_updated = false,
          })
          return
        end

        if bib_res.timed_out then
          finish_run(entry, run, {
            ok = false,
            cancelled = false,
            exit_code = 124,
            pdf_updated = false,
          })
          return
        end

        local bib_text = table.concat({ bib_res.stdout or "", bib_res.stderr or "" }, "\n")
        if vim.trim(bib_text) ~= "" then
          table.insert(run.bib_outputs, bib_text)
        end

        local bib_ok = (bib_tool == "biber" and bib_res.code == 0)
          or (bib_tool == "bibtex" and (bib_res.code == 0 or bib_res.code == 1))

        if not bib_ok then
          finish_run(entry, run, {
            ok = false,
            cancelled = false,
            exit_code = bib_res.code,
            pdf_updated = false,
          })
          return
        end

        entry.bib_hash = bib_sig
        entry.bib_tool_used = bib_tool
        run.reruns_done = run.reruns_done + 1
        run_engine_pass()
      end)
    end)
  end

  run_engine_pass = function()
    if run.cancelled then
      finish_run(entry, run, {
        ok = false,
        cancelled = true,
        exit_code = -1,
        pdf_updated = false,
      })
      return
    end

    entry.engine_invocations = entry.engine_invocations + 1
    local cmd = build_engine_cmd(run)
    spawn_step(run, cmd, {
      cwd = run.build_dir or ws.build_dir,
      env = run.env,
      timeout_ms = run.cfg.compiler.timeout_ms,
    }, after_engine_pass)
  end

  -- Ensure \include subdirectories exist, analyze preamble, and ensure .fmt before engine pass.
  local function process_main_lines(main_lines, tex_content_opt)
    if run.cancelled then
      finish_run(entry, run, {
        ok = false,
        cancelled = true,
        exit_code = -1,
        pdf_updated = false,
      })
      return
    end

    if type(main_lines) ~= "table" then
      if run.req.mode == "partial" then
        fallback_run_to_full(entry, run)
      end
      run_engine_pass()
      return
    end

    local include_targets = extract_include_targets(tex_content_opt or table.concat(main_lines, "\n"))
    run.include_targets = include_targets
    if #include_targets > 0 then
      shadow.ensure_include_dirs(ws, include_targets)
      if run.build_dir and run.build_dir ~= ws.build_dir then
        shadow.ensure_include_dirs({ build_dir = run.build_dir, root_dir = ws.root_dir }, include_targets)
      end
    end

    run.orig_main_lines = main_lines
    local ref_sig = extract_aux_ref_signature(main_lines)
    if run.req.bufnr and vim.api.nvim_buf_is_valid(run.req.bufnr) then
      local cur_name = vim.api.nvim_buf_get_name(run.req.bufnr)
      if cur_name ~= "" and normalize_abs(cur_name) ~= main_norm then
        local cur_lines = vim.api.nvim_buf_get_lines(run.req.bufnr, 0, -1, false)
        ref_sig = ref_sig .. "\0" .. extract_aux_ref_signature(cur_lines)
      end
    end
    run.ref_sig = ref_sig
    run.allow_draft_nofiles = (run.req.trigger == "edit")
      and (run.req.mode == "full")
      and entry.has_completed_full_build
      and (entry.last_aux_ref_sig ~= nil)
      and (entry.last_aux_ref_sig == ref_sig)

    local detected_engine = root.detect_engine(project.main_tex, main_lines, run.cfg)
    project.engine = detected_engine
    entry.project.engine = detected_engine

    if run.req.mode == "partial" and run.partial_slice then
      local _, doc_line = partial.extract_preamble(main_lines)
      if not doc_line or doc_line <= 1 then
        fallback_run_to_full(entry, run)
      else
        run.partial_document_line = doc_line
      end
    end

    local function ensure_unpadded_main_written()
      if run.skipped_main_sync_write and run.orig_main_lines and run.main_relpath then
        local p = shadow.write_entrypoint(ws, run.main_relpath, run.orig_main_lines)
        if p then
          ws.shadowed_files[main_norm] = p
          run.tex_input = p
          run.orig_main_shadow = p
          run.skipped_main_sync_write = false
        end
      end
    end

    ---@param use_fmt boolean
    ---@param fmt_path string | nil
    ---@param skip_padding boolean
    ---@param effective_split_line integer | nil
    local function launch_engine(use_fmt, fmt_path, skip_padding, effective_split_line)
      if use_fmt and type(effective_split_line) == "number" and run.preamble_plan then
        run.preamble_plan.split_line = effective_split_line
      end
      run.skip_padding = (use_fmt == true) and (skip_padding == true)

      -- Fast path: dispatch directly to a prewarmed standby TeX worker paused at `\read-1`.
      local warm_eligible = (run.req.trigger == "edit")
        and not run.req.sync_to_root
        and not run.req.fast_initial
        and not run.req.rebuild_preamble
        and entry.has_completed_full_build
        and not run.warm_fallback_tried
        and warm_worker.is_enabled(project, run.cfg)
        and (
          (run.req.mode == "partial" and run.partial_slice ~= nil)
          or (run.req.mode == "full" and run.allow_draft_nofiles)
        )

      if warm_eligible then
        local warm_ctx = warm_worker.build_context(
          project,
          ws,
          main_lines,
          run.preamble_plan,
          use_fmt and fmt_path or nil,
          skip_padding == true,
          run.cfg,
          { in_insert = run.req.in_insert, include_targets = run.include_targets }
        )
        local body_lines = nil
        local body_offset = 0
        local body_source_override = nil
        if warm_ctx then
          if run.req.mode == "partial" and run.partial_slice then
            body_lines, body_offset = warm_worker.build_partial_body_lines(run.partial_slice)
            body_source_override = run.partial_slice.source_file
          else
            body_lines = warm_worker.build_full_body_lines(main_lines, warm_ctx.doc_start, warm_ctx.doc_end)
            body_offset = 0
            body_source_override = project.main_tex
          end
        end

        if warm_ctx and body_lines then
          local warm_step = warm_worker.dispatch(project, ws, warm_ctx, body_lines, run.cfg, after_engine_pass)
          if warm_step then
            run.warm_saved_use_fmt = use_fmt == true
            run.warm_saved_fmt_path = fmt_path
            run.warm_saved_skip_padding = skip_padding == true
            run.warm_saved_build_pdf = run.build_pdf
            run.warm_saved_log_path = run.log_path
            run.warm_saved_line_offset = run.line_offset
            run.warm_saved_source_override = run.source_override
            run.warm_saved_synthetic_file = run.synthetic_file

            run.used_warm_worker = true
            run.warm_ctx = warm_ctx
            run.current_step = warm_step
            run.build_pdf = warm_step.pdf_path
            run.log_path = warm_step.log_path
            run.line_offset = body_offset
            run.source_override = body_source_override
            run.synthetic_file = warm_step.body_path
            run.used_fmt = warm_step.used_fmt == true
            run.fmt_path = warm_step.used_fmt and warm_ctx.fmt_path or nil
            run.expected_synctex_ext = warm_step.expected_synctex_ext
            run.skipped_synctex = warm_step.skipped_synctex == true
            entry.engine_invocations = entry.engine_invocations + 1
            entry.state = "compiling"
            notify_state_change(entry)
            return
          end
        end
      end

      if run.req.mode == "partial" and run.partial_slice then
        local ok_partial = prepare_partial_input(run, use_fmt == true, skip_padding == true)
        if not ok_partial then
          ensure_unpadded_main_written()
          fallback_run_to_full(entry, run)
          run.used_fmt = false
          run.fmt_path = nil
          run.skip_padding = false
          entry.preamble_cached = false
        else
          run.used_fmt = use_fmt == true
          run.fmt_path = use_fmt and fmt_path or nil
          run.skip_padding = (use_fmt == true) and (skip_padding == true)
          if not use_fmt then
            entry.preamble_cached = false
          end
        end
        entry.state = "compiling"
        notify_state_change(entry)
        run_engine_pass()
        return
      end

      if use_fmt and not skip_padding then
        local padded_lines = preamble.build_shadow_main(main_lines, run.preamble_plan)
        local padded_path = shadow.write_entrypoint(ws, run.main_relpath, padded_lines)
        if not padded_path then
          ensure_unpadded_main_written()
          run.used_fmt = false
          run.fmt_path = nil
          run.skip_padding = false
          entry.preamble_cached = false
          entry.state = "compiling"
          notify_state_change(entry)
          run_engine_pass()
          return
        end
        run.padded_main_written = true
        run.skipped_main_sync_write = false
        run.tex_input = padded_path
        ws.shadowed_files[main_norm] = padded_path
      elseif use_fmt and skip_padding then
        local is_edit_draft = (run.req.trigger == "edit") and not run.req.sync_to_root
        local draft_prefix = ""
        if is_edit_draft and project.engine == "pdflatex" then
          if run.cfg.compiler and run.cfg.compiler.draft_uncompressed_pdf then
            draft_prefix = draft_prefix .. "\\pdfcompresslevel=0\\pdfobjcompresslevel=0"
          end
          if run.cfg.compiler and run.cfg.compiler.draft_nofiles and run.allow_draft_nofiles then
            draft_prefix = draft_prefix .. "\\nofiles"
          end
        end
        local draft_lines = (draft_prefix ~= "")
            and preamble.build_mylatexformat_draft_main(main_lines, run.preamble_plan, draft_prefix)
          or nil
        if draft_lines then
          local draft_path = shadow.write_entrypoint(ws, run.main_relpath, draft_lines)
          if draft_path then
            run.padded_main_written = true
            run.skipped_main_sync_write = false
            run.tex_input = draft_path
            ws.shadowed_files[main_norm] = draft_path
          else
            ensure_unpadded_main_written()
          end
        else
          ensure_unpadded_main_written()
        end
      else
        ensure_unpadded_main_written()
      end

      run.used_fmt = use_fmt == true
      run.fmt_path = use_fmt and fmt_path or nil
      entry.state = "compiling"
      notify_state_change(entry)
      run_engine_pass()
    end
    launch_engine_fn = launch_engine

    preamble.analyze_async(project, main_lines, run.cfg, function(plan)
      if run.cancelled then
        finish_run(entry, run, {
          ok = false,
          cancelled = true,
          exit_code = -1,
          pdf_updated = false,
        })
        return
      end

      run.preamble_plan = plan
      if not plan or not plan.supported or not plan.hash then
        entry.preamble_cached = false
        entry.preamble_poisoned = false
        entry.preamble_hash = nil
        launch_engine(false, nil, false)
        return
      end

      if preamble.is_poisoned(project.project_hash, plan.hash) then
        entry.preamble_cached = false
        entry.preamble_poisoned = true
        entry.preamble_hash = plan.hash
        launch_engine(false, nil, false)
        return
      end

      local expected_fmt = preamble.resolve_active_fmt_path(ws, project, plan, run.cfg)
      vim.uv.fs_stat(expected_fmt, function(st_err, st)
        vim.schedule(function()
          if run.cancelled then
            finish_run(entry, run, {
              ok = false,
              cancelled = true,
              exit_code = -1,
              pdf_updated = false,
            })
            return
          end

          local has_cached = (not st_err) and st ~= nil and st.type == "file" and st.size > 0
          if run.req.fast_initial and not has_cached and not run.req.rebuild_preamble then
            entry.preamble_cached = false
            entry.preamble_poisoned = false
            entry.preamble_hash = plan.hash
            launch_engine(false, nil, false)
            return
          end
          if not has_cached then
            entry.state = "dumping_preamble"
            entry.preamble_cached = false
            entry.preamble_poisoned = false
            entry.preamble_hash = plan.hash
            notify_state_change(entry)
          end

          local fmt_handle = nil
          fmt_handle = preamble.ensure_format(project, ws, plan, run.cfg, function(fmt_res)
            if fmt_handle and run.current_step == fmt_handle then
              run.current_step = nil
            end

            if run.cancelled or (fmt_res and fmt_res.cancelled) then
              finish_run(entry, run, {
                ok = false,
                cancelled = true,
                exit_code = -1,
                pdf_updated = false,
              })
              return
            end

            if not fmt_res or not fmt_res.ok or not fmt_res.fmt_path then
              if not preamble.is_poisoned(project.project_hash, plan.hash) then
                preamble.mark_poisoned(
                  project.project_hash,
                  plan.hash,
                  (fmt_res and fmt_res.err) or "preamble format dump failed"
                )
              end
              entry.preamble_cached = false
              entry.preamble_poisoned = true
              entry.preamble_hash = plan.hash
              launch_engine(false, nil, false)
              return
            end

            if not fmt_res.cached then
              entry.preamble_dumps = entry.preamble_dumps + 1
            end

            entry.preamble_cached = true
            entry.preamble_poisoned = false
            entry.preamble_hash = plan.hash
            launch_engine(true, fmt_res.fmt_path, fmt_res.skip_padding == true, fmt_res.effective_split_line)
          end)

          if fmt_handle and not fmt_handle.exited then
            run.current_step = fmt_handle
          end
        end)
      end)
    end)
  end

  if mem_main_dirty and mem_main_lines then
    process_main_lines(mem_main_lines, nil)
  else
    read_file_async(run.tex_input, function(tex_content)
      if type(tex_content) ~= "string" then
        process_main_lines(nil, nil)
      else
        process_main_lines(split_tex_lines(tex_content), tex_content)
      end
    end)
  end
end

---Pop and start the coalesced pending request on `entry`.
---@param entry table
start_pending_run = function(entry)
  if entry.active_run or not entry.pending_req then
    return
  end
  local req = entry.pending_req
  local callbacks = entry.pending_callbacks
  entry.pending_req = nil
  entry.pending_callbacks = {}
  entry.debounce_started_at = nil
  start_run(entry, req, callbacks)
end

---Determine whether an incoming request should preempt the active draft run.
---@param entry table
---@param cfg NuxifierConfig
---@return boolean
local function should_cancel_active_draft(entry, cfg)
  local active = entry.active_run
  if not active or active.cancelled or active.finishing or active.req.trigger ~= "edit" then
    return false
  end
  if entry.pending_req and entry.pending_req.trigger ~= "edit" then
    return true
  end
  local mode = cfg.compiler and cfg.compiler.cancel_on_edit
  if mode == true then
    return true
  end
  if mode == "adaptive" then
    local elapsed_ms = (vim.uv.hrtime() - active.t0) / 1e6
    local est_ms = entry.ema_build_ms or 250
    local ratio = (cfg.compiler and cfg.compiler.cancel_age_ratio) or 0.25
    return elapsed_ms < (est_ms * ratio)
  end
  return false
end

---Cancel the active run if it is a stale draft build (`trigger == "edit"`).
---@param entry table
---@param immediate_kill boolean | nil
local function cancel_stale_draft_if_active(entry, immediate_kill)
  local active = entry.active_run
  if active and not active.cancelled and not active.finishing and active.req.trigger == "edit" then
    active.cancelled = true
    if active.current_step and not active.current_step.exited then
      if immediate_kill and entry.dying_steps then
        entry.dying_steps[active.current_step] = true
      end
      active.current_step.kill(immediate_kill == true)
    end
  end
end

---Ensure VimLeavePre cleans up any active child process groups on Neovim exit.
local function register_vim_leave_cleanup()
  if cleanup_augroup_registered then
    return
  end
  cleanup_augroup_registered = true
  local group = vim.api.nvim_create_augroup("nuxifier_compiler_cleanup", { clear = true })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      M.shutdown()
    end,
  })
end

---Register a listener notified whenever a project's compiler state transitions.
---@param listener (fun(project: NuxifierProject, snapshot: table)) | nil
function M.set_state_listener(listener)
  state_listener = listener
end

warm_worker.set_state_listener(function(project_hash)
  local entry = states[project_hash]
  if entry then
    notify_state_change(entry)
  end
end)

---Schedule a debounced single-flight build for a project, coalescing rapid triggers.
---@param project NuxifierProject
---@param req NuxifierBuildRequest
---@param on_done fun(result: NuxifierBuildResult) | nil
function M.schedule(project, req, on_done)
  register_vim_leave_cleanup()
  local entry = ensure_entry(project)
  local cfg = config.get()

  local now_ms = vim.uv.hrtime() / 1e6
  if not entry.debounce_started_at then
    entry.debounce_started_at = now_ms
  end

  entry.pending_req = coalesce_requests(entry.pending_req, req)
  if type(on_done) == "function" then
    table.insert(entry.pending_callbacks, on_done)
  end

  if entry.timer then
    close_handle(entry.timer)
    entry.timer = nil
  end

  local timer = vim.uv.new_timer()
  entry.timer = timer

  if entry.active_run then
    if should_cancel_active_draft(entry, cfg) then
      local fast_kill = (cfg.compiler and cfg.compiler.double_buffer_build == true)
        and (entry.pending_req.trigger == "edit")
      cancel_stale_draft_if_active(entry, fast_kill)
    end
  else
    entry.state = "debouncing"
    entry.last_mode = entry.pending_req.mode
    notify_state_change(entry)
  end

  local base_delay = math.max(0, cfg.debounce_ms or 0)
  if type(req) == "table" and type(req.delay_ms) == "number" and req.delay_ms >= 0 then
    base_delay = math.min(base_delay, req.delay_ms)
  end
  local delay_ms = base_delay
  local max_debounce = cfg.max_debounce_ms or 0
  if max_debounce > 0 then
    local cap_ms = math.max(base_delay, max_debounce)
    local elapsed = math.max(0, now_ms - entry.debounce_started_at)
    delay_ms = math.min(base_delay, math.max(0, math.floor(cap_ms - elapsed)))
  end

  timer:start(delay_ms, 0, function()
    close_handle(timer)
    vim.schedule(function()
      if entry.timer ~= timer then
        return
      end
      entry.timer = nil
      if not entry.active_run and entry.pending_req then
        start_pending_run(entry)
      end
    end)
  end)
end

---Start a build immediately without debounce (cancelling stale draft runs when configured or non-edit).
---@param project NuxifierProject
---@param req NuxifierBuildRequest
---@param on_done fun(result: NuxifierBuildResult) | nil
function M.run_now(project, req, on_done)
  register_vim_leave_cleanup()
  local entry = ensure_entry(project)
  local cfg = config.get()

  if entry.timer then
    close_handle(entry.timer)
    entry.timer = nil
  end
  entry.debounce_started_at = nil

  entry.pending_req = coalesce_requests(entry.pending_req, req)
  if type(on_done) == "function" then
    table.insert(entry.pending_callbacks, on_done)
  end

  if entry.active_run then
    if should_cancel_active_draft(entry, cfg) then
      local fast_kill = (cfg.compiler and cfg.compiler.double_buffer_build == true)
        and (entry.pending_req.trigger == "edit")
      cancel_stale_draft_if_active(entry, fast_kill)
    end
    return
  end

  start_pending_run(entry)
end

---Terminate any running compiler process group and clear pending timers for a project.
---@param project_hash string
---@return boolean cancelled
function M.cancel(project_hash)
  warm_worker.stop(project_hash)
  local entry = states[project_hash]
  if not entry then
    return false
  end

  local did_cancel = false

  if entry.timer then
    close_handle(entry.timer)
    entry.timer = nil
    did_cancel = true
  end
  entry.debounce_started_at = nil

  local pending_req = entry.pending_req
  local pending_cbs = entry.pending_callbacks
  if pending_req then
    entry.pending_req = nil
    entry.pending_callbacks = {}
    did_cancel = true
  end

  local active = entry.active_run
  if active and not active.cancelled then
    active.cancelled = true
    did_cancel = true
    if active.current_step and not active.current_step.exited then
      active.current_step.kill()
    end
  end

  if not active and did_cancel then
    entry.state = "idle"
    notify_state_change(entry)
  end

  if pending_req and #pending_cbs > 0 then
    local cancelled_res = make_result(entry.project, pending_req, {
      ok = false,
      used_fmt = false,
      pdf_updated = false,
      live_pdf = nil,
      live_synctex = nil,
      log_path = nil,
      duration_ms = 0,
      exit_code = -1,
      cancelled = true,
    })
    for _, cb in ipairs(pending_cbs) do
      pcall(cb, cancelled_res)
    end
  end

  return did_cancel
end

---Cancel all active builds across all projects.
function M.cancel_all()
  local hashes = {}
  for hash in pairs(states) do
    table.insert(hashes, hash)
  end
  for _, hash in ipairs(hashes) do
    M.cancel(hash)
  end
end

---Synchronously terminate all active compiler process groups (intended for VimLeavePre before exit cleanup).
function M.shutdown()
  warm_worker.shutdown()
  local pids = {}
  for _, entry in pairs(states) do
    local step = entry.active_run and entry.active_run.current_step or nil
    if step and not step.exited and type(step.pid) == "number" and step.pid > 1 then
      table.insert(pids, step.pid)
    end
  end

  M.cancel_all()

  if #pids == 0 then
    return
  end

  local function any_alive()
    for _, pid in ipairs(pids) do
      if vim.uv.kill(-pid, 0) == 0 or vim.uv.kill(pid, 0) == 0 then
        return true
      end
    end
    return false
  end

  if not any_alive() then
    return
  end

  local cfg = config.get()
  local grace_ms = math.min(200, math.max(0, (cfg.compiler and cfg.compiler.cancel_grace_ms) or 150))
  if grace_ms > 0 then
    vim.wait(grace_ms, function()
      return not any_alive()
    end, 10)
  end

  if any_alive() then
    for _, pid in ipairs(pids) do
      local ok_kill, _, kerr = vim.uv.kill(-pid, "sigkill")
      if not ok_kill and kerr == "ESRCH" then
        pcall(vim.uv.kill, pid, "sigkill")
      end
    end
    vim.wait(60, function()
      return not any_alive()
    end, 10)
  end
end

---Return internal queue state for a project (used by status() and tests).
---@param project_hash string
---@return table | nil
function M.get_state(project_hash)
  local entry = states[project_hash]
  if not entry then
    return nil
  end
  return snapshot_entry(entry)
end

---Return snapshots for all tracked projects (used by init.status()).
---@return table<string, table>
function M.list_states()
  local result = {}
  for hash, entry in pairs(states) do
    result[hash] = snapshot_entry(entry)
  end
  return result
end

---Reset all compiler queue state and cancel active jobs (intended for tests).
function M.reset()
  M.cancel_all()
  warm_worker.reset()
  states = {}
  preamble.reset()
  partial.reset()
  parser.clear_diagnostics()
  if type(state_listener) == "function" then
    pcall(state_listener, nil, nil)
  end
end

return M
