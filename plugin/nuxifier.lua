if vim.g.loaded_nuxifier == 1 then
  return
end
vim.g.loaded_nuxifier = 1

if vim.fn.has("nvim-0.10") ~= 1 then
  vim.notify("nuxifier.nvim requires Neovim 0.10 or newer", vim.log.levels.ERROR)
  return
end

if vim.fn.has("win32") == 1 then
  vim.notify("nuxifier.nvim targets Linux and does not support Windows", vim.log.levels.ERROR)
  return
elseif vim.fn.has("linux") ~= 1 then
  vim.notify(
    "nuxifier.nvim targets Linux (features using /dev/shm, /proc, and Linux ioctl may not work on this OS)",
    vim.log.levels.WARN
  )
end

local commands = {
  NuxifierStart = {
    fn = "start",
    desc = "Start live LaTeX compilation for the current buffer",
  },
  NuxifierStop = {
    fn = "stop",
    desc = "Stop live LaTeX compilation for the current buffer",
  },
  NuxifierToggle = {
    fn = "toggle",
    desc = "Toggle live LaTeX compilation for the current buffer",
  },
  NuxifierFullBuild = {
    fn = "full_build",
    desc = "Run a full LaTeX build for the current project",
  },
  NuxifierRebuildPreamble = {
    fn = "rebuild_preamble",
    desc = "Invalidate and rebuild the precompiled preamble format",
  },
  NuxifierTogglePartial = {
    fn = "toggle_partial",
    desc = "Toggle partial-document fast compilation",
  },
  NuxifierForwardSync = {
    fn = "forward_sync",
    desc = "Jump PDF viewer to the current cursor line via SyncTeX",
  },
  NuxifierOutline = {
    fn = "outline",
    desc = "Show sections, frames, and labels for the current project",
  },
  NuxifierLog = {
    fn = "open_log",
    desc = "Open the latest TeX build log and diagnostics",
  },
  NuxifierMathPreviewStart = {
    fn = "math_preview_start",
    desc = "Enable live inline math formula previews",
  },
  NuxifierMathPreviewStop = {
    fn = "math_preview_stop",
    desc = "Disable live inline math formula previews",
  },
  NuxifierMathPreviewToggle = {
    fn = "math_preview_toggle",
    desc = "Toggle live inline math formula previews",
  },
  NuxifierDraftPreviewToggle = {
    fn = "toggle_draft_preview",
    desc = "Toggle persistent latex -ipc terminal draft paragraph preview",
  },
}

for name, spec in pairs(commands) do
  vim.api.nvim_create_user_command(name, function()
    require("nuxifier")[spec.fn]()
  end, { desc = spec.desc })
end

-- Lazy filetype bootstrap: attaches automatic math_preview directly when enabled, and loads
-- full auto_start or shortcuts once setup() has configured them.
local bootstrap_group = vim.api.nvim_create_augroup("nuxifier_bootstrap", { clear = true })
vim.api.nvim_create_autocmd("FileType", {
  group = bootstrap_group,
  pattern = { "tex", "plaintex", "latex" },
  desc = "Nuxifier lazy auto-start, math preview, and optional shortcuts bootstrap",
  callback = function(ev)
    if not vim.api.nvim_buf_is_valid(ev.buf) or vim.bo[ev.buf].buftype ~= "" then
      return
    end
    local ok_cfg, cfg_mod = pcall(require, "nuxifier.config")
    if not ok_cfg then
      return
    end
    local cfg = cfg_mod.get()
    if cfg.math_preview and cfg.math_preview.enabled then
      require("nuxifier.math").maybe_auto_attach(ev.buf)
    end
    if not cfg_mod.is_configured() then
      return
    end
    local buf_name = vim.api.nvim_buf_get_name(ev.buf)
    if cfg.auto_start and buf_name ~= "" then
      require("nuxifier").start(ev.buf)
    elseif cfg.shortcuts.enabled then
      require("nuxifier.shortcuts").attach(ev.buf, cfg)
    end
  end,
})

-- Install automatic Insert-mode math preview hooks directly when enabled by default.
local ok_init_cfg, init_cfg_mod = pcall(require, "nuxifier.config")
if ok_init_cfg then
  local init_cfg = init_cfg_mod.get()
  if init_cfg.math_preview and init_cfg.math_preview.enabled then
    require("nuxifier.math").maybe_auto_attach()
  end
end
