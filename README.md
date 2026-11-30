# nuxifier.nvim

`nuxifier.nvim` is a pure-Lua Neovim plugin for fast pseudo-live LaTeX compilation on Linux. It combines RAM-backed shadow builds in `/dev/shm`, automatic `pdflatex` preamble precompilation (`.fmt`), optional partial-document fast compilation, atomic PDF swaps, SyncTeX forward and inverse search with Zathura, and async `vim.diagnostic` reporting.

## Status

Phase 1 scaffolding is complete. Core architecture and implementation slices live in [DESIGN.md](DESIGN.md) and [TASKS.md](TASKS.md).

## Requirements

- Linux with `/dev/shm` (falls back to `stdpath("cache")` if unavailable)
- Neovim 0.10 or newer
- TeX Live (`pdflatex`, `pdftex`, optional `lualatex`, `xelatex`, `biber`, `bibtex`, `synctex`)
- Zathura plus `gdbus` or `dbus-send` for D-Bus and SyncTeX integration

## Installation (`lazy.nvim`)

```lua
{
  dir = "/path/to/nuxifier",
  name = "nuxifier.nvim",
  ft = { "tex", "plaintex" },
  cmd = {
    "NuxifierStart",
    "NuxifierStop",
    "NuxifierToggle",
    "NuxifierFullBuild",
    "NuxifierRebuildPreamble",
    "NuxifierTogglePartial",
    "NuxifierForwardSync",
    "NuxifierOutline",
    "NuxifierLog",
  },
  opts = {
    -- Optional overrides, see lua/nuxifier/config.lua for all defaults.
  },
}
```

## Health Check and Tests

Run `:checkhealth nuxifier` inside Neovim to verify the local toolchain, `/dev/shm` free space, and viewer availability.

Run the headless test suite from the repository root:

```bash
./scripts/test.sh
```
