# nuxifier.nvim

`nuxifier.nvim` is a source-available, pure-Lua Neovim (`0.10+`) plugin for fast pseudo-live LaTeX compilation and inline math preview on Linux. It keeps Git repositories clean by running builds inside `/dev/shm`, accelerates `pdflatex` with safe `.fmt` preamble precompilation, provides an optional partial-document fast path for large files, preserves the last valid PDF across syntax errors via atomic `rename(2)` swaps, renders live Insert-mode math previews directly inside the terminal, and integrates with Zathura (or custom viewers) over SyncTeX and D-Bus.

> **Default load behavior**: Live document compilation is opt-in per project via `:NuxifierStart` (or `auto_start = true`). Live Insert-mode math preview (`math_preview.enabled = true`) attaches global hooks when the plugin loads, and `math_preview.disable_cmp_in_math = true` patches `nvim-cmp`'s filetype predicate for `tex`/`plaintex`/`latex` to silence completion popups inside math spans. Both can be disabled in `setup()`.

## Capabilities

- **RAM-backed shadow workspace (`/dev/shm`)**: Mirrors only modified Neovim buffers into `/dev/shm/nuxifier-nvim-<uid>/<project_hash>/src` (per-UID, mode `0700`) and deletes shadow copies once buffers are saved so disk edits are never masked. Untouched figures, `.bib`, `.sty`, and `.cls` assets resolve zero-copy from the project root via `TEXINPUTS`, `BIBINPUTS`, and `BSTINPUTS` (`<src_dir>//:<root_dir>//:` while preserving existing kpathsea paths and trailing `:`). Subdirectories for `\include{dir/file}` are mirrored under `build/`. Falls back automatically to `vim.fn.stdpath("cache") .. "/nuxifier"` if `/dev/shm` is unavailable or below `shadow.min_shm_free_mb`.
- **Deterministic root and engine detection**:
  - **Project root**: Follows `% !TEX root` chains up to depth 10 (relative or absolute), else uses the current buffer if it contains `\documentclass`, else scans upward prioritizing files that `\input`/`\include`/`\subfile`/`\InputIfFileExists` the current buffer, then filename order (`main.tex`, `root.tex`, `master.tex`, `<dirname>.tex`, `paper.tex`, `thesis.tex`, `index.tex`). Upward scans stop at `.git`, `.latexmkrc`, `latexmkrc`, `$HOME`, `/tmp`, or `/`.
  - **TeX engine**: Resolves `compiler.engine` override -> `% !TEX program` / `% !TEX TS-program` (first 20 lines) -> preamble package heuristics (`luacode`, `luatexbase`, `luatextra` -> `lualatex`; `xetex`, `xeCJK` -> `xelatex`; `fontspec`, `unicode-math`, `polyglossia` -> `lualatex` if executable, else `xelatex`) -> `pdflatex`.
- **Safe `pdflatex` preamble precompilation (`.fmt`)**: Defaults to `preamble.mode = "smart"`, which uses `mylatexformat.ltx` (via a generated `dump_mlf.tex`) to precompile the full preamble (including `tikz`, `biblatex`, `hyperref`, and `cleveref`) for both full and partial builds, automatically falling back to optimistic and conservative native prefix-split `\dump` when needed. Hashes engine binary/version plus recursive local `\input`/`\include`/`.sty`/`.cls` dependencies (including dirty buffers, cycle-safe) with SHA-256, preserves 1-to-1 line numbers via `%` padding, and poisons broken hashes per session with automatic fallback to plain `pdflatex`.
- **Prewarmed standby TeX worker pool**: Keeps a pair of alternating TeX workers (`warm_a`/`warm_b`) paused at `\read-1` with preamble, read-only `main.aux`/`main.bbl`, fonts, and `\immediate\pdfxform0` (`pdftex.map`) already loaded, dispatching edit drafts in ~25–115 ms (including Beamer and non-`.fmt` engines like `lualatex`/`xelatex`).
- **Single-flight debounced queue, double-buffered slots, and bibliography pipeline**: Watches `.tex`, `.ltx`, `.sty`, `.cls`, `.bib`, `.tikz`, and `.pgf` buffers under the project root. Uses word-boundary smart debouncing (`debounce_boundary_ms = 15`, `debounce_ms = 100`, capped by `max_debounce_ms = 250`), adaptive preemption (`cancel_on_edit = "adaptive"`) with double-buffered build slots (`build_a`/`build_b`), zero-copy `/dev/shm` PDF swaps, uncompressed draft PDFs and SyncTeX (`-synctex=-1`), safe `\nofiles` gating when labels/cites are unchanged, decoupled async log parsing, and multi-pass `biber`/`bibtex` + cross-reference reruns on full builds.
- **Viewport, paragraph, and structural partial fast path**: Supports `viewport`, `paragraph`, `frame`, `subsection`, `section`, and `chapter` granularities with balanced environment/math-block extraction, `-jobname=partial`, `\nofiles`, and read-only `main.aux`/`main.bbl` import. With `partial.auto_in_insert = true`, Insert-mode drafts automatically compile only the visible viewport and trigger a background full refresh after typing pauses (`full_build_idle_ms`) or on `InsertLeave` / `:w`.
- **Persistent `latex -ipc` terminal draft preview**: Renders the active paragraph via a persistent `latex -ipc` + `dvipng --follow` daemon in a terminal floating window (Kitty, iTerm2, Sixel, or X11 overlay) in a few milliseconds while typing outside math spans, automatically yielding to `math_preview` inside math spans and to the warm PDF worker on TikZ/PDF-graphic blocks.
- **Built-in Zathura and Sioyek PDF viewer adapters**: Ships first-class SyncTeX adapters for both Zathura (D-Bus) and Sioyek (MuPDF + OpenGL GPU rendering via `--reuse-window`, `--nofocus`, `--inverse-search`, and `--forward-search-file`), plus a registry for custom viewers.
- **Non-destructive atomic PDF swaps and Git-clean trees**: Validates `%PDF-` header and `%%EOF` trailer before atomically renaming into `live/<jobname>.pdf` and `live/<jobname>.synctex.gz`. Sets `SOURCE_DATE_EPOCH=0` (when unset, without setting `FORCE_SOURCE_DATE=1`) so `\today` keeps the real local date while PDF metadata stays deterministic, allowing byte-identical rebuilds (such as comment-only edits) to skip replacing `live/<jobname>.pdf` while still updating `.synctex.gz`. Auxiliary files never touch the Git worktree; on full builds, `compiler.sync_pdf_to_root = true` atomically copies only `<jobname>.pdf` back to `<root_dir>/<jobname>.pdf` (add `*.pdf` to `.gitignore` if you do not commit PDFs).
- **Async diagnostics, log view, and outline**: Reads logs asynchronously via `vim.uv` with TeX file-stack tracking, parses `-file-line-error`, LaTeX/package/class warnings, Biber/BibTeX diagnostics, and optional hbox warnings into the `nuxifier_diagnostics` `vim.diagnostic` namespace with shadow-to-real path and partial line-offset translation. `:NuxifierLog` opens diagnostics in quickfix (or a `nuxifierlog` scratch buffer when clean); `:NuxifierOutline` lists chapters, sections, subsections, subsubsections, Beamer frames, and `\label`s across the project via `vim.ui.select` (or quickfix fallback).
- **Live Insert-mode math formula preview**: Pure-Lua scanner (no Tree-sitter needed) renders closed and unclosed math spans inline while typing, repairing unfinished syntax with gray placeholder boxes via persistent `latex -ipc` + `dvipng --follow` daemons (with `pdf_oneshot` fallback for `lualatex`, `xelatex`, and `tikzcd`).
- **Empty-folder starter templates**: Optionally populates a new empty `main.tex` (in memory, without writing to disk) when opened in an empty folder, jumps to `% !nuxifier-cursor` (or the body), and triggers a fast initial build.

## Requirements

- **OS**: Linux (`/dev/shm`, `/proc`, and Linux `TIOCGWINSZ` ioctl; Windows is unsupported)
- **Editor**: Neovim `0.10` or newer (LuaJIT build)
- **TeX Live (core compilation)**: `pdflatex`, `pdftex` (for `.fmt` precompilation), optional `lualatex`, `xelatex`, `biber`, `bibtex`, `synctex`, `kpsewhich`
- **PDF viewer**:
  - **Zathura (default)**: `zathura` with `zathura-pdf-mupdf` (recommended for 3–6x faster live redraws) or `zathura-pdf-poppler`, plus `gdbus` (`libglib2.0-bin`) or `dbus-send` (`dbus-bin`) for D-Bus window detection and SyncTeX
  - **Sioyek (built-in)**: `sioyek` (`viewer.name = "sioyek"`) for GPU-accelerated MuPDF rendering with native SyncTeX forward and inverse search
- **Live math preview (optional, enabled by default)**:
  - `latex` (DVI mode with `-ipc`) and `dvipng` (`--follow`) for fast `<10 ms` `dvi_ipc` rasterization
  - `pdftocairo` (`poppler-utils`) for `pdf_oneshot` fallback (`lualatex`, `xelatex`, `tikzcd`)
  - Terminal graphics support:
    - **Kitty, Ghostty, WezTerm, Konsole**: native Kitty Graphics Protocol (no extra libraries)
    - **iTerm2, Rio**: iTerm2 `OSC 1337`
    - **Alacritty, `xterm`, `st`, `urxvt` on X11**: `libX11` and `libcairo` shared libraries (loaded via LuaJIT FFI; optional `libXext` for click-through input shape)
    - **`foot`, `mlterm`, `contour`**: `chafa` (Sixel)
    - **`tmux`**: add `set -g allow-passthrough on` to `~/.tmux.conf` for non-X11 graphics protocols

## Installation (`lazy.nvim`)

```lua
{
  "flyingpalli/nuxifier",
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
    "NuxifierDraftPreviewToggle",
  },
  opts = {
    -- Optional overrides; defaults are listed below.
  },
}
```

## Configuration

Calling `require("nuxifier").setup(opts)` deep-merges `opts` into the defaults below and validates every field:

```lua
require("nuxifier").setup({
  auto_start = false,        -- Automatically start live compilation on FileType tex/plaintex/latex
  compile_in_insert = true,  -- Trigger debounced builds on TextChangedI while typing in Insert mode
  smart_debounce = true,     -- Use debounce_boundary_ms at spaces, punctuation, and closing delimiters
  debounce_boundary_ms = 15, -- Short debounce (ms) at word and TeX group boundaries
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
    cancel_on_edit = "adaptive", -- true | false | "adaptive" (preempt only young drafts < cancel_age_ratio * EMA)
    cancel_age_ratio = 0.25, -- Age fraction threshold used when cancel_on_edit = "adaptive"
    double_buffer_build = true, -- Alternate build_a/build_b slots so preempted builds never block the next run
    draft_uncompressed_pdf = true, -- Set \pdfcompresslevel=0\pdfobjcompresslevel=0 on edit drafts
    draft_synctex = "uncompressed", -- "uncompressed" (-synctex=-1) | "off" (-synctex=0 in Insert) | "compressed"
    draft_nofiles = true,    -- Inject \nofiles on full edit drafts when \label/\cite/headings are unchanged
    max_reruns = 3,          -- Maximum cross-reference / bibliography reruns on full builds
    bib_tool = "auto",       -- "auto" | "biber" | "bibtex" | "none"
    sync_pdf_to_root = true, -- Atomically copy validated PDF back to <root_dir>/<jobname>.pdf on full builds
  },

  preamble = {
    enabled = true,
    mode = "smart",          -- "smart" | "auto" | "mylatexformat" | "off"
    optimistic_dump = true,  -- Keep tikz/hyperref/tcolorbox in native fallback dumps if mylatexformat is unavailable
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
    shm_dir = "/dev/shm/nuxifier-nvim-<uid>", -- Scoped per UID automatically via vim.uv.getuid()
    fallback_dir = nil,                       -- Defaults to vim.fn.stdpath("cache") .. "/nuxifier"
    min_shm_free_mb = 256,
    cleanup_on_exit = false,                  -- Remove project shadow dir (including cached .fmt) on VimLeavePre
  },

  partial = {
    enabled = false,
    auto_in_insert = true,            -- Auto-slice visible viewport during Insert mode after initial full build
    insert_granularity = "viewport",  -- Granularity used by auto_in_insert
    viewport_margin_lines = 25,       -- Extra context lines above/below visible window for viewport slicing
    full_build_idle_ms = 800,         -- Background full-build refresh delay (ms) after Insert typing pauses
    granularity = "auto",             -- "auto" | "viewport" | "paragraph" | "frame" | "subsection" | "section" | "chapter"
    full_build_on_save = true,
    import_main_aux = true,
  },

  warm_worker = {
    enabled = true,                           -- Keep prewarmed TeX standby workers paused at \read-1
    preload_fonts = true,                     -- Preload text/math fonts during warmup
    preload_pdfxform = true,                  -- Run \immediate\pdfxform0 (pdflatex) / \saveboxresource0 (lualatex) to preload font map
    engines = { "pdflatex", "lualatex", "xelatex" },
    boot_timeout_ms = 15000,
    idle_ttl_ms = 300000,                     -- Reap idle standby workers after 5 minutes
  },

  draft_ipc = {
    enabled = true,          -- Persistent latex -ipc + dvipng --follow terminal paragraph preview in Insert mode
    dpi = 160,
    max_pages = 450,         -- Recycle persistent DVI daemon after this many pages
    max_width_cols = 80,
    max_height_rows = 24,
    position = "below",      -- "above" | "below"
    border = "rounded",      -- "none" | "single" | "rounded" | "solid" | "double"
    protocol = "auto",       -- "auto" | "x11" | "kitty" | "kitty_unicode" | "iterm2" | "sixel" | "none"
    debounce_ms = 25,
  },

  viewer = {
    name = "zathura",        -- "zathura" | "sioyek" | "none" | custom name registered via nuxifier.viewer.register
    auto_open = true,
    focus_on_open = false,   -- Forwarded to viewer adapters as opts.focus (Sioyek honors --nofocus; Zathura follows WM)
    zathura = {
      extra_args = {},
      dbus_tool = "auto",    -- "auto" | "gdbus" | "dbus-send"
    },
    sioyek = {
      extra_args = {},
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
    parse_in_insert = false,  -- Skip log parsing on clean Insert-mode edit drafts when update_in_insert is false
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
      -- All 20 built-in keys can be overridden here or set to false to disable; see Shortcuts section.
    },
  },

  coexistence = {
    respect_vimtex = true,
    override_vimtex_keymaps = false,
  },

  template = {
    enabled = false,          -- Populate an empty main.tex in an empty folder from a starter template
    path = nil,               -- Path to starter .tex file (e.g. "~/texmf/templates/article.tex")
    filename = "main.tex",    -- Target basename eligible for starter template population
    require_empty_dir = true, -- Require the parent directory to contain no other files
  },

  math_preview = {
    enabled = true,                      -- Attach live formula preview hooks automatically on TeX buffers
    show_in_insert = true,               -- Show live preview while typing inside math mode
    show_in_normal = false,              -- Hide preview outside Insert mode by default
    debounce_ms = 50,                    -- Short debounce (ms) for live formula updates
    protocol = "auto",                   -- "auto" | "x11" | "kitty" | "kitty_unicode" | "iterm2" | "sixel" | "none"
    backend = "auto",                    -- "auto" | "dvi_ipc" | "pdf_oneshot"
    dpi = 220,                           -- Rasterization DPI for dvipng and pdftocairo
    max_width_cols = 72,                 -- Maximum preview width in terminal columns
    max_height_rows = 14,                -- Maximum preview height in terminal rows
    position = "above",                  -- "above" | "below" (auto-flips near window edges or completion popup)
    border = "rounded",                  -- "none" | "single" | "rounded" | "solid" | "double"
    placeholder = "box",                 -- "box" | "empty" (gray box for unfinished macro and script slots)
    keep_last_on_error = true,           -- Preserve previous valid formula image across transient errors
    defer_full_build_on_unclosed = true, -- Suppress full compile_in_insert while a math span is unclosed
    disable_cmp_in_math = true,          -- Disable nvim-cmp suggestions inside LaTeX math spans
    x11_padding = "auto",                -- "auto" (reads alacritty.toml padding + Xft.dpi) or { pad_x, pad_y } px
  },
})
```

### Preamble Precompilation (`% !nuxifier-endofdump`)

In `preamble.mode = "auto"`, `nuxifier.nvim` splits the preamble immediately before the first line loading any package in `preamble.unsafe_packages`, `\addbibresource` / `\bibliography`, or a local `\input` / `.sty` / `.cls` file that transitively loads one. That prevents PDF catalog resources and `\openout` handles (such as `biblatex`'s `.bcf`) from breaking across `\dump`.

If your document loads packages like `tikz` without preamble-time PDF objects, you can dump more of your preamble by placing `% !nuxifier-endofdump` explicitly above `\begin{document}` (or above `biblatex` / `hyperref`). If you have `mylatexformat.ltx` installed, `preamble.mode = "mylatexformat"` is also supported.

## Live Math Formula Preview

- **Supported spans (no Tree-sitter required)**: Closed and unclosed `$...$`, `$$...$$`, `\(...\)`, `\[...\]`, plus 18 outer environments: `equation`/`equation*`, `align`/`align*`, `gather`/`gather*`, `multline`/`multline*`, `flalign`/`flalign*`, `alignat`/`alignat*`, `displaymath`, `empheq`, `dmath`/`dmath*`, `tikzcd`, and `math`. Escaped `\$`, comments, `\verb`, and verbatim blocks (`verbatim`, `lstlisting`, `minted`, `comment`, `luacode`) are ignored.
- **Custom macros and unfinished syntax**: Extracts custom macros and mandatory argument arities (`\newcommand`, `\renewcommand`, `\providecommand`, `\DeclareRobustCommand`, `\DeclarePairedDelimiter`, `\DeclarePairedDelimiterX`) from the project preamble and recursively inlined local `\input` files (reading unsaved dirty buffers). Unclosed braces, subscripts/superscripts, `\left` delimiters, inner matrix/array environments, and trailing macro slots are repaired on the fly with gray placeholder boxes.
- **Backends and caching**: Uses a persistent `latex -ipc` + `dvipng --follow` worker pair (`dvi_ipc`) with a 64-entry in-memory LRU PNG cache, automatically stripping DVI-unsafe layout/bibliography packages from the isolated math preamble. Automatically switches to `pdf_oneshot` (`pdftocairo`) for `lualatex`, `xelatex`, and `tikzcd`. Works on unsaved scratch `.tex` buffers as well.
- **Theme and completion integration**: Reads foreground/background colors from `NormalFloat` (falling back to `Normal`) and refreshes on `ColorScheme`. When `math_preview.disable_cmp_in_math = true` (default), `nuxifier.nvim` installs a filetype `enabled` predicate into `nvim-cmp` (only if `cmp` is already loaded) so completion popups stay out of the way inside math spans while prose completions remain untouched. Set `disable_cmp_in_math = false` if you rely on `nvim-cmp` snippets or math completions inside `$...$`.
- **Terminal, X11, Wayland, and `tmux` behavior**:

| Terminal / Session | Resolved `protocol = "auto"` | Notes |
| --- | --- | --- |
| Kitty, Ghostty, WezTerm, Konsole | `kitty` | Uses `q=2` chunked uploads; `kitty_unicode` can be selected explicitly. |
| iTerm2, Rio | `iterm2` | Uses `OSC 1337` inline image escape sequences. |
| `foot`, `mlterm`, `contour` | `sixel` | Requires `chafa` in `PATH`. |
| Alacritty, `xterm`, `st`, `urxvt` on X11 | `x11` | Isolated `nvim -l` FFI child-window overlay (`libX11` + `libcairo`). Reads `alacritty.toml` `window.padding` / `dynamic_padding`, `WINIT_X11_SCALE_FACTOR`, and `Xft.dpi`. |
| Alacritty / non-graphics terminals on Wayland | `none` | No X11 child-window parent exists on Wayland; switch to a Kitty- or Sixel-capable terminal to display previews. |
| Inside `tmux` | Outer terminal protocol | Reads outer env and pane offsets from `tmux`; set `set -g allow-passthrough on` for non-X11 protocols. |

## Starter Templates

When `template.enabled = true` and `template.path` points to a `.tex` file, opening a new empty `main.tex` (or `template.filename`) in an empty directory (ignoring Vim swapfiles) loads the template into the buffer in memory (`modified = true`, without touching disk). If live mode starts, `nuxifier.nvim` runs a fast initial build immediately.

Place `% !nuxifier-cursor` on any line in your starter template to position the cursor there automatically. Otherwise, the cursor lands right after the last heading in `\begin{document} ... \end{document}` (or inside the document body).

## Commands

| Command | Lua API | Description |
| --- | --- | --- |
| `:NuxifierStart` | `require("nuxifier").start(bufnr?)` | Start live compilation and attach project autocmds. |
| `:NuxifierStop` | `require("nuxifier").stop(bufnr?)` | Stop live compilation and cancel active jobs for the project. |
| `:NuxifierToggle` | `require("nuxifier").toggle(bufnr?)` | Toggle live compilation on or off. |
| `:NuxifierFullBuild` | `require("nuxifier").full_build(bufnr?, cb?)` | Run a full multi-pass build (including `biber`/`bibtex` and root PDF sync). |
| `:NuxifierRebuildPreamble` | `require("nuxifier").rebuild_preamble(bufnr?, cb?)` | Clear cached/poisoned `.fmt` state, restart math workers, and rebuild the preamble format. |
| `:NuxifierTogglePartial` | `require("nuxifier").toggle_partial(bufnr?)` | Toggle partial-document fast compilation for the project. |
| `:NuxifierForwardSync` | `require("nuxifier").forward_sync(bufnr?)` | Jump PDF viewer to the current cursor position via SyncTeX. |
| `:NuxifierOutline` | `require("nuxifier").outline(bufnr?)` | Open picker (or quickfix fallback) of chapters, sections, frames, and labels. |
| `:NuxifierLog` | `require("nuxifier").open_log(bufnr?)` | Open parsed diagnostics in quickfix, or open the latest build log buffer. |
| `:NuxifierMathPreviewStart` | `require("nuxifier").math_preview_start(bufnr?)` | Enable live inline math formula previews. |
| `:NuxifierMathPreviewStop` | `require("nuxifier").math_preview_stop()` | Disable live inline math formula previews and stop math workers. |
| `:NuxifierMathPreviewToggle` | `require("nuxifier").math_preview_toggle(bufnr?)` | Toggle live inline math formula previews on or off. |
| `:NuxifierDraftPreviewToggle` | `require("nuxifier").toggle_draft_preview()` | Toggle persistent `latex -ipc` terminal draft paragraph preview on or off. |

## Optional Shortcuts and VimTeX Coexistence

`nuxifier.nvim` is designed to coexist cleanly with [VimTeX](https://github.com/lervag/vimtex) (for syntax highlighting, text objects, `imaps`, and omni-completion) while replacing `latexmk` with `/dev/shm` shadow compilation:

1. `shortcuts.enabled` defaults to `false`, so `nuxifier.nvim` binds zero keymaps unless explicitly enabled.
2. When `shortcuts.enabled = true`, buffer-local mappings attach under `shortcuts.prefix` (default `<localleader>n`). Every key below can be remapped under `shortcuts.mappings` or disabled individually by setting it to `false`. Any override starting with `<leader>`, `<localleader>`, `<C-`, `<M-`, `<A-`, or `<F` bypasses `shortcuts.prefix`.
   - **Normal mode (prefixed)**: `toggle` (`t`), `full_build` (`b`), `rebuild_preamble` (`p`), `toggle_partial` (`s`), `toggle_math_preview` (`m`), `forward_sync` (`v`), `outline` (`o`), `log` (`l`), `close_env` (`e`, inserts `\end{env}` below cursor for innermost unclosed `\begin{env}`).
   - **Visual mode (prefixed)**: `wrap_bold` (`fb` -> `\textbf{...}`), `wrap_italic` (`fi` -> `\textit{...}`), `wrap_emph` (`fe` -> `\emph{...}`), `wrap_math` (`fm` -> `$...$`).
   - **Insert mode (`shortcuts.insert_math = true`, unprefixed)**: `insert_frac` (`<M-f>` -> `\frac{}{}`), `insert_bold` (`<M-b>` -> `\textbf{}`), `insert_italic` (`<M-i>` -> `\textit{}`), `insert_emph` (`<M-e>` -> `\emph{}`), `insert_inline_math` (`<M-m>` -> `$$`), `insert_display_math` (`<M-d>` -> `\[\]`), `insert_close_env` (`<M-]>` -> `\end{env}`).
3. When `coexistence.respect_vimtex = true` and `coexistence.override_vimtex_keymaps = false` (defaults), `nuxifier.nvim` checks `maparg()` before binding and skips any colliding VimTeX or user mapping. Detaching removes only mappings owned by `nuxifier.nvim`.
4. To use VimTeX editing features alongside `nuxifier.nvim` compilation, disable VimTeX's compiler and viewer hooks in your VimTeX config:
   ```lua
   vim.g.vimtex_compiler_enabled = 0
   vim.g.vimtex_view_enabled = 0
   ```

## Zathura, SyncTeX, and Custom Viewers

- **Automatic viewer launch and inverse search**: In interactive Neovim `0.10+`, `vim.v.servername` points to Neovim's active RPC socket automatically. When `viewer.auto_open = true` and `synctex.inverse_search = true`, `nuxifier.nvim` launches Zathura with:
  ```text
  zathura --fork -x "nvim --server '<v:servername>' --remote-lua \"require('nuxifier.synctex').inverse_search([====[%{input}]====], %{line}, %{column})\"" <live_pdf>
  ```
  In Zathura, `Ctrl + LeftClick` jumps back to the exact real project file and line in Neovim (automatically translating `/dev/shm` shadow paths and partial-build line offsets, and avoiding special windows like quickfix).
- **Forward search**: Run `:NuxifierForwardSync` (or `<localleader>nv` when shortcuts are enabled), or set `synctex.auto_forward_on_build = true`.
- **Optional `~/.config/zathura/zathurarc`**: Ensure Zathura uses a SyncTeX-capable backend such as `zathura-pdf-poppler` or `zathura-pdf-mupdf`. No manual `synctex-editor-command` entry in `zathurarc` is required when Zathura is launched by `nuxifier.nvim`. On dark Zathura UI themes with white PDF pages (`recolor false`), adding `set default-bg "#FFFFFF"`, `set render-loading false`, and `set render-loading-bg "#FFFFFF"` after your theme `include` avoids dark flashes during reloads. Window focus on launch is controlled by your Linux window manager.
- **Built-in Sioyek adapter**: Set `viewer = { name = "sioyek" }` to use Sioyek's GPU-accelerated MuPDF renderer with `--reuse-window`, `--nofocus`, native SyncTeX forward search (`--forward-search-file` / `--forward-search-line`), and automatic `--inverse-search` placeholder mapping (`%1`/`%2`).
- **Custom viewer adapters**: Register any custom viewer (for example MuPDF or Okular) before calling `require("nuxifier").setup({ viewer = { name = "myviewer" } })`:
  ```lua
  require("nuxifier.viewer").register("myviewer", {
    name = "myviewer",
    is_available = function() return vim.fn.executable("myviewer") == 1, nil end,
    open = function(pdf_path, opts) ... end,         -- opts: { focus, editor_cmd, extra_args }
    is_running = function(pdf_path, on_result) on_result(false) end,
    reload = function(pdf_path) return true, nil end,
    forward_sync = function(pdf_path, tex_file, line, col) ... end,
    close = function(pdf_path) return true, nil end,
  })
  ```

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
  warm_worker_ready = false, -- Whether a prewarmed standby TeX worker is ready to dispatch
  draft_ipc_active = true,   -- Whether terminal draft IPC preview is enabled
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

Run `:checkhealth nuxifier` inside Neovim to verify OS, Neovim APIs, TeX Live binaries, math preview tools and graphics protocol, `/dev/shm` free space, D-Bus tools, display session, `tmux` passthrough, and configuration validity.

Run the full headless test suite from the repository root:

```bash
./scripts/test.sh
```

Run a single spec file by substring filter:

```bash
./scripts/test.sh phase3_audit
```

## License

`nuxifier.nvim` is licensed under the **PolyForm Noncommercial License 1.0.0** (`PolyForm-Noncommercial-1.0.0`); see [LICENSE](LICENSE) and [NOTICE](NOTICE) for full terms.

- **Permitted**: Private, personal, hobby, academic, and other noncommercial use, modification, and noncommercial distribution (subject to the notice requirements in `LICENSE`).
- **Prohibited without approval**: Any commercial use requires prior written permission or a separate commercial license from the author.

Required Notice: Copyright 2026 Paskal Thomas <paskal.thomas@t-online.de>

For commercial licensing inquiries, contact Paskal Thomas at <paskal.thomas@t-online.de>.
