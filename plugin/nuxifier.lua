if vim.g.loaded_nuxifier == 1 then
  return
end
vim.g.loaded_nuxifier = 1

if vim.fn.has("nvim-0.10") ~= 1 then
  vim.notify("nuxifier.nvim requires Neovim 0.10 or newer", vim.log.levels.ERROR)
  return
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
}

for name, spec in pairs(commands) do
  vim.api.nvim_create_user_command(name, function()
    require("nuxifier")[spec.fn]()
  end, { desc = spec.desc })
end

-- Lazy filetype bootstrap: does not load the full plugin until setup() has configured
-- auto_start or optional shortcuts.
local bootstrap_group = vim.api.nvim_create_augroup("nuxifier_bootstrap", { clear = true })
vim.api.nvim_create_autocmd("FileType", {
  group = bootstrap_group,
  pattern = { "tex", "plaintex", "latex" },
  desc = "Nuxifier lazy auto-start and optional shortcuts bootstrap",
  callback = function(ev)
    local ok_cfg, cfg_mod = pcall(require, "nuxifier.config")
    if not ok_cfg or not cfg_mod.is_configured() then
      return
    end
    if not vim.api.nvim_buf_is_valid(ev.buf) or vim.bo[ev.buf].buftype ~= "" then
      return
    end
    local cfg = cfg_mod.get()
    local buf_name = vim.api.nvim_buf_get_name(ev.buf)
    if cfg.auto_start and buf_name ~= "" then
      require("nuxifier").start(ev.buf)
    elseif cfg.shortcuts.enabled then
      require("nuxifier.shortcuts").attach(ev.buf, cfg)
    end
  end,
})
