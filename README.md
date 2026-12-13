# nuxifier.nvim

`nuxifier.nvim` is a pure-Lua Neovim plugin (0.10+) for fast pseudo-live LaTeX compilation on Linux. It keeps project directories clean by running builds inside `/dev/shm`, accelerates `pdflatex` via safe `.fmt` preamble precompilation, offers an optional partial-document fast path for large files, preserves the last valid PDF across syntax errors via atomic swaps, and integrates with Zathura via SyncTeX and D-Bus.

## Features

- **RAM-backed shadow workspace**: Mirrors only modified Neovim buffers into `/dev/shm/nuxifier-nvim/<project_hash>/src` and resolves untouched assets directly from the project root via `TEXINPUTS`, `BIBINPUTS`, and `BSTINPUTS`. Falls back automatically to `vim.fn.stdpath("cache") .. "/nuxifier"` if `/dev/shm` is unavailable or low on space.
- **Safe `pdflatex` preamble precompilation (`.fmt`)**: Automatically dumps the safe prefix of the preamble via `pdftex -ini`, tracks recursive local `\input`, `.sty`, and `.cls` dependencies via SHA-256, preserves 1-to-1 line numbers with `%` padding, and falls back to plain `pdflatex` if a format dump or first-use compile fails.
- **Engine auto-detection**: Supports `pdflatex`, `lualatex`, and `xelatex` via config override, `% !TEX program` / `% !TEX TS-program` magic comments, and package heuristics (`fontspec`, `unicode-math`, `polyglossia`, `luacode`, `xeCJK`).
- **Single-flight debounced queue**: Coalesces rapid edits, cancels stale draft builds via detached process-group `SIGTERM` -> `SIGKILL`, runs `biber` or `bibtex` automatically when bibliography inputs change, and performs cross-reference reruns on full builds.
- **Partial-document fast path**: Optionally compiles only the cursor-enclosing Beamer `frame`, `\subsection`, `\section`, or `\chapter` with `-jobname=partial`, `\nofiles`, and read-only `main.aux` / `main.bbl` import so `\ref`, `\eqref`, and `\cite` keep resolving without overwriting `main.aux`.
- **Non-destructive atomic PDF swaps**: Validates `%PDF-` header and `%%EOF` trailer before atomically renaming into `live/<jobname>.pdf` and `live/<jobname>.synctex.gz`. Syntax errors mid-edit never blank or corrupt the open viewer window.
- **Async diagnostics, log view, and outline**: Parses `-file-line-error`, LaTeX/package/class warnings, and Biber/BibTeX diagnostics asynchronously into `vim.diagnostic` with shadow-to-real path and partial line-offset translation.
- **Live Insert-mode math formula preview**: Automatically previews closed and unclosed math spans (`$...`, `$$...`, `\(...`, `\[...`, `align`, `equation`, `gather`, `multline`) right above the formula while typing in Insert mode, rendering unfinished slots with gray placeholder boxes via a persistent `latex -ipc` and `dvipng --follow` worker pair (`pdf_oneshot` fallback for `lualatex` and `xelatex`) and displaying inline via an X11 Cairo child-window overlay (Alacritty and X11 terminals) or Kitty, iTerm2, and Sixel terminal graphics protocols.

## Requirements

- Linux with `/dev/shm` (falls back to `stdpath("cache")` when unavailable or below `shadow.min_shm_free_mb`)
- Neovim `0.10` or newer
- TeX Live (`pdflatex`, `pdftex` for `.fmt` dumping, optional `lualatex`, `xelatex`, `biber`, `bibtex`, `synctex`, `kpsewhich`)
- Zathura plus `gdbus` (`libglib2.0-bin`) or `dbus-send` (`dbus-bin`) for D-Bus window detection and SyncTeX integration

## Installation (`lazy.nvim`)

```lua
{
  dir = "/path/to/nuxifier", -- or "your-user/nuxifier.nvim"
  name = "nuxifier.nvim",
  ft = { "tex", "plaintex", "latex" },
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
    "NuxifierMathPreviewStart",
    "NuxifierMathPreviewStop",
    "NuxifierMathPreviewToggle",
  },
  opts = {
    -- Optional overrides; all defaults are shown below.
  },
}
```

## Configuration

Calling `require("nuxifier").setup(opts)` merges `opts` into the defaults below and validates all fields:

```lua
require("nuxifier").setup({
  auto_start = false,        -- Automatically start live compilation on FileType tex/plaintex/latex
  compile_in_insert = false, -- Trigger debounced builds on TextChangedI while typing in Insert mode
  debounce_ms = 100,         -- Debounce delay (ms) before starting an edit-triggered build
  max_debounce_ms = 250,     -- Maximum total debounce wait (ms) during continuous typing (0 disables cap)
  log_level = "warn",        -- "debug" | "info" | "warn" | "error"

  compiler = {
    engine = "auto",         -- "auto" | "pdflatex" | "lualatex" | "xelatex"
    extra_args = {
      "-synctex=1",
      "-interaction=nonstopmode",
      "-file-line-error",
      "-halt-on-error",
    },
    shell_escape = false,    -- Pass -shell-escape to TeX engine and pdftex -ini
    timeout_ms = 30000,      -- Per-step subprocess timeout (ms)
    cancel_grace_ms = 150,   -- Grace period (ms) between SIGTERM and SIGKILL on process groups
    cancel_on_edit = false,  -- Preempt active draft builds on new edits (false lets drafts finish live)
    max_reruns = 3,          -- Maximum cross-reference / bibliography reruns on full builds
    bib_tool = "auto",       -- "auto" | "biber" | "bibtex" | "none"
    sync_pdf_to_root = true, -- Atomically copy validated PDF back to <root_dir>/<jobname>.pdf on full builds
  },

  preamble = {
    enabled = true,
    mode = "auto",           -- "auto" | "mylatexformat" | "off"
    unsafe_classes = { "beamer", "standalone" },
    unsafe_packages = {
      "biblatex",
      "tikz",
      "pgfplots",
      "cleveref",
      "hyperref",
      "minted",
      "tcolorbox",
      "forest",
    },
    marker = "% !nuxifier-endofdump",
    min_safe_lines = 1,
    dump_timeout_ms = 20000,
  },

  shadow = {
    prefer_shm = true,
    shm_dir = "/dev/shm/nuxifier-nvim",
    fallback_dir = nil,      -- Defaults to vim.fn.stdpath("cache") .. "/nuxifier"
    min_shm_free_mb = 256,
    cleanup_on_exit = false, -- Remove project shadow directory (including cached .fmt) on VimLeavePre
  },

  partial = {
    enabled = false,
    granularity = "auto",    -- "auto" | "frame" | "subsection" | "section" | "chapter"
    full_build_on_save = true,
    import_main_aux = true,
  },

  viewer = {
    name = "zathura",        -- "zathura" | "none" (or custom adapter registered via nuxifier.viewer.register)
    auto_open = true,
    focus_on_open = false,
    zathura = {
      extra_args = {},
      dbus_tool = "auto",    -- "auto" | "gdbus" | "dbus-send"
    },
  },

  synctex = {
    enabled = true,
    auto_forward_on_build = false,
    inverse_search = true,
  },

  diagnostics = {
    enabled = true,
    show_warnings = true,
    show_hbox_warnings = false,
    update_in_insert = false, -- Controls vim.diagnostic rendering in Insert mode (independent of compile_in_insert)
  },

  shortcuts = {
    enabled = false,          -- Disabled by default so VimTeX and user mappings are untouched
    prefix = "<localleader>n",
    insert_math = false,      -- Optional Alt/Meta insert-mode math and formatting helpers
    mappings = {
      toggle = "t",
      full_build = "b",
      rebuild_preamble = "p",
      toggle_partial = "s",
      toggle_math_preview = "m",
      forward_sync = "v",
      outline = "o",
      log = "l",
    },
  },

  coexistence = {
    respect_vimtex = true,
    override_vimtex_keymaps = false,
  },

  template = {
    enabled = false,              -- Populate an empty main.tex in an empty folder from a starter template
    path = nil,                   -- Path to starter .tex file (e.g. "~/latex/script_template.tex")
    filename = "main.tex",        -- Target basename eligible for starter template population
    require_empty_dir = true,     -- Require the parent directory to contain no other files
  },

  math_preview = {
    enabled = true,                      -- Start Insert-mode formula preview automatically on TeX buffers
    show_in_insert = true,               -- Show live preview while typing inside math mode
    show_in_normal = false,              -- Hide preview outside Insert mode by default
    debounce_ms = 50,                    -- Short debounce (ms) for live formula updates
    protocol = "auto",                   -- "auto" | "x11" | "kitty" | "kitty_unicode" | "iterm2" | "sixel" | "none"
    backend = "auto",                    -- "auto" | "dvi_ipc" | "pdf_oneshot"
    dpi = 220,                           -- Rasterization DPI for dvipng and pdftocairo
    max_width_cols = 72,                 -- Maximum preview width in terminal columns
    max_height_rows = 14,                -- Maximum preview height in terminal rows
    position = "above",                  -- "above" | "below" (auto-flips near window edges)
    border = "rounded",                  -- "none" | "single" | "rounded" | "solid" | "double"
    placeholder = "box",                 -- "box" | "empty" (gray box for unfinished macro and script slots)
    keep_last_on_error = true,           -- Preserve previous valid formula image across transient errors
    defer_full_build_on_unclosed = true, -- Suppress full compile_in_insert while a math span is unclosed
    disable_cmp_in_math = true,          -- Disable nvim-cmp suggestions inside LaTeX math spans
    x11_padding = "auto",                -- "auto" (reads Alacritty padding + Xft.dpi) or { pad_x, pad_y } px
  },
})
```

### Preamble Precompilation Tip (`% !nuxifier-endofdump`)

By default (`preamble.mode = "auto"`), `nuxifier.nvim` automatically splits the preamble right before packages in `preamble.unsafe_packages` (such as `tikz`, `biblatex`, or `hyperref`) so PDF catalog resources and `.bcf` write handles never break across `\dump`. If your document loads heavy packages like `tikz` without preamble-time PDF objects, you can opt into dumping more of your preamble by placing `% !nuxifier-endofdump` explicitly above `\begin{document}` (or above `biblatex` / `hyperref`).

## Commands

| Command | Lua API | Description |
| --- | --- | --- |
| `:NuxifierStart` | `require("nuxifier").start(bufnr?)` | Start live compilation and attach project autocmds. |
| `:NuxifierStop` | `require("nuxifier").stop(bufnr?)` | Stop live compilation and cancel active jobs for the project. |
| `:NuxifierToggle` | `require("nuxifier").toggle(bufnr?)` | Toggle live compilation on or off. |
| `:NuxifierFullBuild` | `require("nuxifier").full_build(bufnr?, cb?)` | Run a full multi-pass build (including `biber`/`bibtex` and root PDF sync). |
| `:NuxifierRebuildPreamble` | `require("nuxifier").rebuild_preamble(bufnr?, cb?)` | Clear cached/poisoned `.fmt` state and rebuild the preamble format. |
| `:NuxifierTogglePartial` | `require("nuxifier").toggle_partial(bufnr?)` | Toggle partial-document fast compilation for the project. |
| `:NuxifierForwardSync` | `require("nuxifier").forward_sync(bufnr?)` | Jump Zathura to the current cursor position via SyncTeX. |
| `:NuxifierOutline` | `require("nuxifier").outline(bufnr?)` | Open picker (or quickfix fallback) of chapters, sections, frames, and labels. |
| `:NuxifierLog` | `require("nuxifier").open_log(bufnr?)` | Open parsed diagnostics in quickfix, or open the latest build log buffer. |
| `:NuxifierMathPreviewStart` | `require("nuxifier").math_preview_start(bufnr?)` | Enable live inline math formula previews. |
| `:NuxifierMathPreviewStop` | `require("nuxifier").math_preview_stop()` | Disable live inline math formula previews and stop math workers. |
| `:NuxifierMathPreviewToggle` | `require("nuxifier").math_preview_toggle(bufnr?)` | Toggle live inline math formula previews on or off. |

## Optional Shortcuts and VimTeX Coexistence

`nuxifier.nvim` is designed to coexist cleanly with [VimTeX](https://github.com/lervag/vimtex) (for syntax highlighting, text objects, `imaps`, and omni-completion) while replacing `latexmk` with `/dev/shm` shadow compilation:

1. `shortcuts.enabled` defaults to `false`, so `nuxifier.nvim` binds zero keymaps unless explicitly enabled.
2. When `shortcuts.enabled = true`, buffer-local mappings attach under `<localleader>n` (`nt` toggle, `nb` full build, `np` rebuild preamble, `ns` toggle partial, `nv` forward sync, `no` outline, `nl` log, `ne` close environment, and visual `nfb` / `nfi` / `nfe` / `nfm` formatting wraps). Setting `shortcuts.insert_math = true` adds insert-mode helpers (`<M-f>` `\frac{}{}`, `<M-b>` `\textbf{}`, `<M-i>` `\textit{}`, `<M-e>` `\emph{}`, `<M-m>` `$$`, `<M-d>` `\[\]`, `<M-]>` close environment).
3. When `coexistence.respect_vimtex = true` and `coexistence.override_vimtex_keymaps = false` (defaults), `nuxifier.nvim` checks `maparg()` before binding and skips any colliding VimTeX or user mapping.
4. To use VimTeX editing features alongside `nuxifier.nvim` compilation, disable VimTeX's compiler auto-hooks in your VimTeX config:
   ```lua
   vim.g.vimtex_compiler_enabled = 0
   vim.g.vimtex_view_enabled = 0
   ```

## Zathura and SyncTeX Setup

- **Automatic viewer launch and inverse search**: In interactive Neovim 0.10+, `vim.v.servername` points to Neovim's active RPC socket automatically. When `viewer.auto_open = true` and `synctex.inverse_search = true`, `nuxifier.nvim` launches Zathura with:
  ```text
  zathura --fork -x "nvim --server '<v:servername>' --remote-lua \"require('nuxifier.synctex').inverse_search([[%{input}]], %{line}, %{column})\"" <live_pdf>
  ```
  In Zathura, `Ctrl + LeftClick` jumps back to the exact real project file and line in Neovim (automatically translating `/dev/shm` shadow paths and partial-build line offsets).
- **Forward search**: Run `:NuxifierForwardSync` (or `<localleader>nv` when shortcuts are enabled), or set `synctex.auto_forward_on_build = true`.
- **Optional `~/.config/zathura/zathurarc`**: Ensure Zathura uses the `poppler` or `mupdf` backend with SyncTeX support (for example `zathura-pdf-poppler` on Debian / MX Linux). No manual `synctex-editor-command` entry in `zathurarc` is needed when Zathura is opened by `nuxifier.nvim`. If you use a dark Zathura UI theme with white PDF pages (`recolor false`), adding `set default-bg "#FFFFFF"`, `set render-loading false`, and `set render-loading-bg "#FFFFFF"` after your theme `include` avoids dark flashes during live reloads.

## Statusline API

`require("nuxifier").status(bufnr?)` returns a plain table snapshot safe for statusline components such as `lualine.nvim`:

```lua
{
  state = "idle",            -- "idle" | "debouncing" | "dumping_preamble" | "compiling" | "error"
  active = false,            -- Whether live autocmds are active for the project
  mode = "full",             -- "full" | "partial"
  engine = "pdflatex",       -- "pdflatex" | "lualatex" | "xelatex" | nil
  root = "/path/to/project", -- Project root directory or nil
  preamble_cached = false,   -- Whether an active .fmt cache is in use
  preamble_poisoned = false, -- Whether .fmt fell back to plain pdflatex for this preamble hash
  last_duration_ms = 296.8,  -- Duration of last completed build in milliseconds or nil
  errors = 0,
  warnings = 0,
  partial_enabled = false,
  math_preview_active = true,
}
```

Example `lualine.nvim` component:

```lua
local function nuxifier_status()
  local st = require("nuxifier").status()
  if not st.active and st.state == "idle" then
    return ""
  end
  local fmt_tag = st.preamble_cached and "[fmt]" or ""
  local mode_tag = st.mode == "partial" and "[part]" or ""
  return string.format("TeX:%s%s%s E:%d W:%d", st.state, mode_tag, fmt_tag, st.errors, st.warnings)
end
```

## Health Check and Tests

Run `:checkhealth nuxifier` inside Neovim to verify Neovim APIs, TeX Live binaries, `/dev/shm` free space, D-Bus tools, display session, and configuration validity.

Run the full headless test suite from the repository root:

```bash
./scripts/test.sh
```

Run a single spec file by substring filter:

```bash
./scripts/test.sh phase3_audit
```
