# nuxifier.nvim Design Document

`nuxifier.nvim` is a pure-Lua Neovim plugin (0.10+) for fast pseudo-live LaTeX compilation on Linux. It keeps source directories clean by running builds inside `/dev/shm`, accelerates `pdflatex` via safe `.fmt` preamble precompilation, preserves the last valid PDF across syntax errors via atomic swaps, and integrates with Zathura via SyncTeX and D-Bus.

## 1. Local Environment Audit and Baseline Benchmark

Audit collected on the target host (`Debian GNU/Linux 12 bookworm`, kernel `6.1.0-57-amd64`, `x86_64`):

| Component | Path | Version / Status |
| --- | --- | --- |
| Neovim | `/opt/nvim-linux-x86_64/bin/nvim` | `v0.11.3` (LuaJIT `2.1.1741730670`, `vim.system`, `vim.uv`, `vim.fs`, `vim.health` present) |
| `pdflatex` | `/usr/bin/pdflatex` | `pdfTeX 3.141592653-2.6-1.40.24` (`TeX Live 2022/Debian`, `kpathsea 6.3.4`) |
| `pdftex` | `/usr/bin/pdftex` | `pdfTeX 3.141592653-2.6-1.40.24` (`TeX Live 2022/Debian`) |
| `lualatex` | `/usr/bin/lualatex` | `LuaHBTeX 1.15.0` (`TeX Live 2022/Debian`) |
| `xelatex` | `/usr/bin/xelatex` | `XeTeX 3.141592653-2.6-0.999994` (`TeX Live 2022/Debian`) |
| `biber` | `/usr/bin/biber` | `2.18` |
| `bibtex` | `/usr/bin/bibtex` | `0.99d` (`TeX Live 2022/Debian`) |
| `synctex` | `/usr/bin/synctex` | CLI `1.5` (client `1.21`) |
| `zathura` | `/usr/bin/zathura` | `0.5.2` (`girara 0.3.7`, runtime `0.4.0`, `pdf-poppler 0.3.1`, supports `--fork`, `-x`, `--synctex-forward`, `--synctex-pid`) |
| `gdbus` | `/usr/bin/gdbus` | `libglib2.0-bin 2.74.6-2+deb12u9` |
| `dbus-send` | `/usr/bin/dbus-send` | `dbus-bin 1.14.10-1~deb12u1` |
| `/dev/shm` | `/dev/shm` | `tmpfs`, `16G` total, `11M` used, `16G` (`15878 MiB`) free, mode `drwxrwxrwt` |
| `mylatexformat.ltx` | `/usr/share/texlive/texmf-dist/tex/latex/mylatexformat/mylatexformat.ltx` | Installed (`2011/02/12 v3.4`) |

### Baseline Compile Times (`tests/fixtures/sample_project/main.tex`)

Fixture contents: `article`, `fontenc`, `inputenc`, `geometry`, `amsmath`, `amssymb`, `amsthm`, local preamble `\input{macros}`, `tikz` (with diagram), `biblatex` (`backend=biber`, `refs.bib`), and body subfile `\input{sections/analysis}`.

Empirical measurements in `/dev/shm`:

- Cold single-pass `pdflatex` (`n = 5`): median `521.1 ms` (min `516.3 ms`, max `524.5 ms`).
- Warm single-pass `pdflatex` with `.aux` and `.bbl` present (`n = 5`): median `539.5 ms` (min `535.0 ms`, max `545.8 ms`).
- Full bibliography pipeline (`pdflatex -> biber -> pdflatex -> pdflatex`): `2033.1 ms` total (`p1 = 507.2 ms`, `biber = 462.9 ms`, `p2 = 531.4 ms`, `p3 = 531.6 ms`), final PDF `212221` bytes, `0` unresolved references or citations.
- Empirical `.fmt` split sanity check on this fixture (single runs):
  - Prefix split before `tikz`: dump `337.4 ms`, run `518.3 ms` (minimal gain because `tikz` and `biblatex` dominate load time).
  - Prefix split after `tikz`, before `biblatex`: dump `419.1 ms`, run `454.0 ms`.
  - Full preamble dump before `\begin{document}` with matching `-jobname=main`: dump `609.4 ms`, single-pass run `272.4 ms`, post-`biber` pass `296.8 ms` (~45% to 48% faster than plain `pdflatex`).

## 2. Module Boundaries and Data Flow

```text
Neovim Events (TextChanged, optional TextChangedI via compile_in_insert, BufWritePost, :Nuxifier*)
        |
        v
  [init.lua] <---> [config.lua]          [shortcuts.lua] (opt-in buffer keymaps)
        |                                [health.lua]    (:checkhealth nuxifier)
        +---> [root.lua] (root dir, main.tex, engine, project_hash)
        |
        +---> [shadow.lua] (/dev/shm workspace, dirty buffer sync, TEXINPUTS/BIBINPUTS)
        |          |
        |          +---> [preamble.lua] (prefix split, SHA-256 deps, pdftex -ini .fmt)
        |          +---> [partial.lua]  (enclosing frame/section slice + line offset)
        |
        +---> [compiler.lua] (single-flight queue, vim.system, pgid kill, atomic PDF swap)
                   |
                   +---> [parser.lua]  (async .log parse -> vim.diagnostic, outline, log view)
                   +---> [synctex.lua] (shadow <-> real path & line translation)
                                |
                                v
                   [viewer/init.lua] -> [viewer/zathura.lua] (D-Bus, SyncTeX, reload)
```

| Module | Responsibility |
| --- | --- |
| `plugin/nuxifier.lua` | Guard load, enforce Neovim 0.10+, lazily register the 9 `:Nuxifier*` commands. |
| `lua/nuxifier/config.lua` | Default config table, deep merge, strict schema validation, test reset helper. |
| `lua/nuxifier/init.lua` | Public API, autocmd lifecycle per project, command dispatch, `status()` snapshot. |
| `lua/nuxifier/root.lua` | Detect project root, main `.tex` entrypoint, magic comments, engine, and project hash. |
| `lua/nuxifier/shadow.lua` | Manage `/dev/shm` (or cache fallback) workspace, flush unsaved buffers, build TeX env vars. |
| `lua/nuxifier/preamble.lua` | Analyze preamble split boundary, hash recursive local deps, dump `.fmt`, track poisoned hashes. |
| `lua/nuxifier/compiler.lua` | Single-flight debounced job queue, process-group kill, `biber`/`bibtex` reruns, atomic PDF swap. |
| `lua/nuxifier/partial.lua` | Extract cursor-enclosing `frame`/`subsection`/`section`/`chapter`, build partial doc + line offset. |
| `lua/nuxifier/parser.lua` | Async TeX/Biber log parsing, path translation, `vim.diagnostic` publishing, outline extraction. |
| `lua/nuxifier/synctex.lua` | Forward and inverse search coordinate translation between `/dev/shm` and project files. |
| `lua/nuxifier/viewer/init.lua` | Pluggable PDF viewer registry (`zathura` now, `sioyek` and `mupdf` later). |
| `lua/nuxifier/viewer/zathura.lua` | Zathura backend using `gdbus`/`dbus-send` and `--synctex-forward` / `-x`. |
| `lua/nuxifier/shortcuts.lua` | Optional Texifier-style buffer-local keymaps with VimTeX conflict checks. |
| `lua/nuxifier/template.lua` | Populate empty `main.tex` buffers in empty folders from a configured starter `.tex` template. |
| `lua/nuxifier/health.lua` | `:checkhealth nuxifier` diagnostics for Neovim, TeX Live, Zathura, D-Bus, and `/dev/shm`. |
| `lua/nuxifier/math/init.lua` | Automatic Insert-mode live formula preview lifecycle, 50 ms debouncer, and toggle API. |
| `lua/nuxifier/math/scanner.lua` | Pure-Lua detector for closed and unclosed `$`, `$$`, `\(`, `\[`, and outer math environments. |
| `lua/nuxifier/math/sanitize.lua` | Stack-based repair of unfinished braces, scripts, `\left` tokens, and macro slots with gray boxes. |
| `lua/nuxifier/math/renderer.lua` | Persistent `latex -ipc` + `dvipng --follow` worker pair, `pdf_oneshot` fallback, and LRU cache. |
| `lua/nuxifier/math/terminal.lua` | Protocol detector, `TIOCGWINSZ` sizing, Kitty/iTerm2/Sixel/`tmux` encoders, and X11 client. |
| `lua/nuxifier/math/x11_worker.lua` | Isolated `nvim -l` LuaJIT FFI (`libX11` + `libcairo`) child-window overlay for Alacritty on X11. |
| `lua/nuxifier/math/ui.lua` | Non-focusable floating window anchor, theme highlight color sync, and scroll tracking. |

## 3. Preamble Precompilation Strategy (`pdflatex`)

### Storage Location and Fallback
- Primary cache path: `/dev/shm/nuxifier-nvim/<project_hash>/fmt/<preamble_hash>/<jobname>.fmt`.
- Fallback path when `/dev/shm` is absent, not writable, or has less than `shadow.min_shm_free_mb` (default `256 MiB`) free: `vim.fn.stdpath("cache") .. "/nuxifier/<project_hash>/fmt/<preamble_hash>/<jobname>.fmt"`.
- Passing `-jobname=<jobname>` during `pdftex -ini` matches the real document `\jobname`, which reduces `.bcf`/`.aux` mismatches.

### Recursive Dependency Hashing
`preamble.collect_dependencies(root_dir, preamble_lines)` walks the preamble lines (from line 1 up to the split point) and recursively follows:
- `\input{...}`, `\include{...}`, `\InputIfFileExists{...}` (resolving `.tex` suffix automatically if omitted).
- `\usepackage{...}`, `\RequirePackage{...}`, `\documentclass{...}` only when a matching local `.sty` or `.cls` file exists inside `root_dir` or `shadow/src`.

Visited paths are tracked in a set to break cycles. `preamble.compute_hash` hashes (via `vim.fn.sha256`):
1. Resolved engine binary path and first line of `pdflatex --version` (invalidates `.fmt` after TeX Live upgrades).
2. Exact dumped preamble lines (preserving order).
3. Sorted list of `(relative_path, file_content)` pairs for every local dependency (reading from dirty Neovim buffers when open, else from disk).

### Prefix Splitting, Hazardous Packages, and Line-Number Preservation
Certain TeX classes and packages fail or drop PDF resources across `\dump`:
- `beamer` and `standalone` invoke PDF driver/page setup (`\pdfxform`, `\pdfcatalog`) during class load.
- `tikz`, `pgfplots`, `tcolorbox`, and `forest` may write PDF resource dictionaries (`\pdfpageresources`, opacity/shading objects) during initialization.
- `biblatex` relies on `\AtEndPreamble` hooks, `.bcf` state, and open write handles (`\openout` handles do not survive `\dump`).
- `cleveref` and `hyperref` install order-sensitive `\AtBeginDocument` hooks and PDF catalog metadata.
- `minted` requires external shell execution during setup.

Strategy in `preamble.mode = "auto"` (default):
1. Class check: if `\documentclass` matches `preamble.unsafe_classes` (default `beamer`, `standalone`), mark `supported = false` and skip dumping.
2. Explicit marker: if the user writes `preamble.marker` (default `% !nuxifier-endofdump`) before `\begin{document}`, set `split_line` to the line immediately after the marker. This lets users opt into dumping `tikz` or `biblatex` when their document does not use features that break `\dump`.
3. Automatic prefix split: scan lines before `\begin{document}` in order without reordering packages (reordering breaks package load invariants). Place `split_line` immediately before the first line referencing any package in `preamble.unsafe_packages`, `\addbibresource` / `\bibliography`, or a local `\input` / `.sty` / `.cls` dependency that transitively loads an unsafe package or bibliography directive.
4. Minimum gain check: if fewer than `preamble.min_safe_lines` non-comment lines precede `split_line`, skip dumping.
5. Dump command: write `dumped_lines` followed by `\dump` into a staging subdirectory under `fmt/<hash>/` and run asynchronously:
   ```text
   pdftex -ini -interaction=nonstopmode -halt-on-error -jobname=<jobname> "&pdflatex" dump_preamble.tex
   ```
   with shadow `TEXINPUTS` set. Passing `-halt-on-error` and atomically renaming `<jobname>.fmt` into `fmt/<hash>/<jobname>.fmt` only on exit code `0` prevents failed `initex` runs (which can still emit a broken `.fmt` under `-interaction=nonstopmode` alone) or cancelled dumps from leaving a poisoned cache file behind.
6. Line-number preservation: `preamble.build_shadow_main` writes `src/<main_relpath>` with lines `1 .. split_line - 1` replaced by `%` comment lines, keeping lines `split_line .. N` untouched. Every line in the tail preamble and document body retains its exact 1-to-1 line number for SyncTeX and TeX log diagnostics.
7. Optional `mylatexformat` mode: when `preamble.mode = "mylatexformat"` and `kpsewhich mylatexformat.ltx` succeeds, dump using `pdftex -ini -jobname=<jobname> "&pdflatex" mylatexformat.ltx <shadow_main>`. The native prefix-split wrapper remains default because it needs no external TeX macro package, preserves exact line numbers, and isolates hazardous packages cleanly.

### Safe Fallback and Poisoning
- If `pdftex -ini` exits non-zero, times out (`preamble.dump_timeout_ms`), or produces no `.fmt` file, mark `(project_hash, preamble_hash)` as poisoned in memory for the current session and compile immediately with plain `pdflatex`.
- If the first build using a newly created `.fmt` fails while `used_fmt = true`, immediately retry once without `-fmt`. If the plain build succeeds, poison `(project_hash, preamble_hash)` so later edits skip the broken format automatically.
- Any edit to the preamble produces a new `preamble_hash`, clearing the old poison entry naturally. `:NuxifierRebuildPreamble` clears the poison table, removes cached `.fmt` files for the project, and triggers a fresh dump and build.

## 4. Engine Detection and `lualatex` / `xelatex` Fallback

Engine resolution order in `root.detect_engine`:
1. Explicit user override in `config.compiler.engine` (when not `"auto"`).
2. Leading TeX magic comment within the first 20 lines of `main.tex`: `% !TEX program = pdflatex | lualatex | xelatex` (case-insensitive, also accepts `% !TEX TS-program = ...`).
3. Package heuristic across preamble lines:
   - `luacode`, `luatexbase`, `luatextra` -> `lualatex`.
   - `fontspec`, `unicode-math`, `polyglossia` -> `lualatex` if `lualatex` is executable, else `xelatex`.
   - `xetex`, `xeCJK` -> `xelatex`.
4. Default fallback: `pdflatex`.

When the resolved engine is `lualatex` or `xelatex`:
- `preamble.analyze` returns `supported = false` (`reason = "engine does not support pdftex -ini .fmt dumping"`).
- No `pdftex -ini` dump is attempted because `LuaHBTeX` and `XeTeX` formats are engine-specific, slow to dump, and frequently break font caches.
- All other speedups remain active: `/dev/shm` RAM-backed shadow builds, `TEXINPUTS`/`BIBINPUTS` zero-copy asset resolution, partial-document fast path, single-flight cancellation, and atomic PDF staging.

## 5. Shadow Workspace Layout in `/dev/shm`

```text
/dev/shm/nuxifier-nvim/<project_hash>/
  src/                        # Dirty buffer mirrors + synthetic entrypoints
    main.tex                  # Stripped/padded main.tex or unsaved snapshot
    partial_main.tex          # Optional synthetic partial-build wrapper
    sections/analysis.tex     # Mirrored unsaved subfile (only written if modified)
  build/                      # Passed via -output-directory=<build_dir>
    main.aux, main.log, main.bcf, main.bbl, main.pdf, main.synctex.gz
    sections/                 # Empty mirrored subdirs for \include targets
  fmt/
    <preamble_hash>/
      dump_preamble.tex
      <jobname>.fmt
      <jobname>.log
  live/                       # Stable viewer target, updated only via atomic rename
    <jobname>.pdf
    <jobname>.synctex.gz
```

### Zero-Copy Asset Resolution via kpathsea
`shadow.build_env(ws)` constructs:
- `TEXINPUTS=<src_dir>//:<root_dir>//:`
- `BIBINPUTS=<src_dir>//:<root_dir>//:`
- `BSTINPUTS=<src_dir>//:<root_dir>//:`

Putting `<src_dir>//` before `<root_dir>//` lets unsaved Neovim buffers shadow their on-disk counterparts (including `\input` subfiles, local `.sty`, and `.bib` edits), while untouched figures, PDFs, datasets, and bibliography files resolve directly from `<root_dir>//` without copying project folders. The trailing `:` appends standard TeX Live search paths (and is preserved even when `TEXINPUTS`, `BIBINPUTS`, or `BSTINPUTS` is already set in the parent environment without an empty kpathsea path segment).

### Unsaved Buffer Sync and `\include` Safety
- Before every compile, `shadow.sync_buffers(ws)` scans loaded Neovim buffers under `root_dir`.
- Only buffers with `vim.bo[buf].modified == true` (plus synthetic entrypoints) are written to `src/<relpath>`. Unmodified files whose previous shadow copy exists are removed from `src/` so stale copies never mask later disk edits.
- For any `\include{dir/chapter}` found in the project, `shadow.ensure_include_dirs` creates `build/dir/` so pdfTeX can open `build/dir/chapter.aux` under `-output-directory`.

## 6. Single-Flight Job Queue and Process-Group Cleanup

Each `project_hash` owns one state record in `compiler.lua`:

```text
  idle --(edit trigger)--> debouncing --(timer or max_debounce_ms)--> compiling
   ^                          |                                          |
   |                          +-- (new edit resets up to max_debounce)   +-- (new edit sets pending_req;
   |                                                                     |    lets draft finish unless
   +----------------------(build done, no pending)-----------------------+    cancel_on_edit == true)
                                                                         |
                                                            (pending_req != nil -> start next build)
```

- At most one active build pipeline runs per project at any moment.
- Coalescing rules when a request arrives during `debouncing` or `compiling`:
  - `mode`: `"full"` overrides `"partial"`.
  - `rebuild_preamble`: logical OR (`true` is sticky until executed).
  - `sync_to_root`: logical OR (`true` is sticky until executed).
  - `trigger`: `"manual"` > `"save"` > `"edit"`.
- Process-group isolation and cleanup:
  - Launch subprocesses with `vim.system(cmd, { cwd = ..., env = ..., text = true, detach = true })` (on Linux, `libuv` `UV_PROCESS_DETACHED` calls `setsid()`, placing the child in its own process group `pgid == pid`).
  - Cancellation calls `vim.uv.kill(-pid, "sigterm")`, starts a `compiler.cancel_grace_ms` (default `150 ms`) timer, and sends `vim.uv.kill(-pid, "sigkill")` if the process has not exited.
  - A persistent `VimLeavePre` autocmd calls `compiler.shutdown()` (synchronously escalating `SIGTERM` to `SIGKILL` when active child PIDs exist) before cleaning up tracked shadow workspaces when `shadow.cleanup_on_exit = true`, so orphaned `pdflatex` or `biber` processes and partial directory deletions never outlive Neovim.
- Multi-pass bibliography and cross-reference pipeline (full builds only):
  1. Run engine pass 1.
  2. If `compiler.bib_tool ~= "none"` and `.bcf` (for `biber`) or `\bibdata` in `.aux` (for `bibtex`) changed hash compared to the previous bibliography run, execute `biber --output-directory <build_dir> <jobname>` with `cwd = <build_dir>` and `BIBINPUTS`/`BSTINPUTS` from `shadow.build_env(ws)` (passing `--input-directory <root_dir>` causes Biber 2.18 to look for `<jobname>.bcf` in `<root_dir>` instead of `<build_dir>`, whereas `cwd = <build_dir>` with `BIBINPUTS` resolves shadowed `.bib` files in `<src_dir>` before `<root_dir>`), or `bibtex` with `cwd = <build_dir>` and `BIBINPUTS`/`BSTINPUTS` set.
  3. Inspect the log for rerun cues (`Rerun to get cross-references right`, `Please rerun LaTeX`, `Rerun to get citations correct`). Rerun up to `compiler.max_reruns` times.
  4. Live draft edits (`trigger == "edit"`) run a single fast pass unless `mode == "full"` and bibliography state is stale on first build.

## 7. Optional Partial-Document Fast Path

Controlled by `config.partial.enabled` and `:NuxifierTogglePartial`.

### Unit Detection (`partial.find_enclosing_unit`)
Given the active buffer lines and 1-indexed `cursor_line`:
- If `granularity == "auto"`, choose the smallest enclosing unit in priority order:
  1. Beamer `\begin{frame} ... \end{frame}` (when the cursor lies inside a frame environment).
  2. `\subsection` through the next `\subsection`, `\section`, `\chapter`, or `\end{document}`.
  3. `\section` through the next `\section`, `\chapter`, or `\end{document}`.
  4. `\chapter` through the next `\chapter` or `\end{document}`.
- If the cursor is in the preamble or outside any structural unit, return `nil` and fall back automatically to a full build.

### Wrapper Construction and `.aux` Preservation
`partial.build_document(preamble_lines, slice, opts)` produces `src/partial_main.tex`:
- If `preamble_lines` uses a precompiled `.fmt`, emit `%` padding lines plus tail preamble lines. Otherwise emit the full preamble lines.
- When `opts.use_nofiles` is true (default), emit `\nofiles` before `\begin{document}` so the partial build does not overwrite `main.aux`.
- When `opts.import_main_aux` is true and `build/<jobname>.aux` exists, emit `\AtBeginDocument{\makeatletter\InputIfFileExists{"\detokenize{<build_dir>/<jobname>.aux}"}{}{}\makeatother}` (quoting `\detokenize{...}` so underscores and spaces in shadow paths never trigger TeX math-mode errors) so `\ref`, `\eqref`, and BibTeX `\cite` keep resolving from the last full build. When `biblatex` is loaded (`\blx@bblfile` defined), also redirect `\blx@bblfile` to read `build/<jobname>.bbl` read-only so `biblatex` citations resolve under `-jobname=partial` without touching `main.bbl`.
- Emit `\begin{document}`, the extracted `slice.lines`, and `\end{document}`.
- Record `line_offset = partial_slice_start_line - slice.start_line` so any line `L` inside the slice maps back via `real_line = L - line_offset`, and record `source_override = slice.source_file`.
- Compile with `-jobname=partial` so auxiliary files never collide with full builds.

### Pairing with Full Builds
- Typing triggers fast partial builds (`trigger = "edit"`).
- `BufWritePost` (when `partial.full_build_on_save = true`) and `:NuxifierFullBuild` trigger a full background build (`mode = "full"`, `sync_to_root = compiler.sync_pdf_to_root`), updating `main.aux`, `.bbl`, and the final full PDF.

## 8. Atomic PDF Staging and Swap

The PDF viewer always watches `live/<jobname>.pdf`, never `build/<jobname>.pdf`.

1. Every compile writes to `build/<jobname>.pdf` (or `build/partial.pdf`) and `build/<jobname>.synctex.gz`.
2. Validation gate before promotion:
   - File exists and `size > 0`.
   - First 5 bytes match `%PDF-` and last 64 bytes contain `%%EOF`.
   - Compile exit code is `0` (or non-fatal with valid output PDF only if explicitly allowed, default requires exit code `0`).
   - If validation fails, `live/<jobname>.pdf` is untouched, so syntax errors mid-edit never blank or corrupt the preview.
3. Same-filesystem atomic swap (`live/` and `build/` both sit inside `/dev/shm` or the same cache dir):
   - Copy `build/<out>.pdf` to `live/.<jobname>.pdf.tmp.<seq>` (avoid hardlinking because `pdflatex` opens `build/<out>.pdf` with truncation on the same inode on later runs, which would corrupt `live/<jobname>.pdf` in place).
   - Compare staged PDF bytes against any existing `live/<jobname>.pdf` (with `SOURCE_DATE_EPOCH=0` and `FORCE_SOURCE_DATE=1` set in `shadow.build_env`). When bytes are identical, unlink `tmp_pdf` without replacing `live/<jobname>.pdf` so file-watching viewers do not reload redundantly, while still swapping `live/<jobname>.synctex.gz`.
   - Otherwise call `vim.uv.fs_rename(tmp_pdf, live_pdf)` (atomic POSIX `rename(2)`).
   - Repeat for `live/<jobname>.synctex.gz` so PDF and SyncTeX stay paired.
4. Optional sync to project root (`compiler.sync_pdf_to_root = true` on full build / save):
   - Copy `live/<jobname>.pdf` to `<root_dir>/.<jobname>.pdf.nuxifier.tmp.<seq>` and atomically `vim.uv.fs_rename` over `<root_dir>/<jobname>.pdf` (cross-filesystem safe between `tmpfs` and ext4).

## 9. SyncTeX Path Translation and Viewer Adapter

Rewriting compressed `.synctex.gz` after every compile adds unnecessary latency. Instead, `synctex.lua` translates coordinates in memory at query time.

### Forward Search (`Neovim -> Viewer`)
1. Input: `(real_file, line, col)` from the current buffer and cursor.
2. If the latest live preview is a partial build and `real_file == build_meta.source_override`, map `file = build_meta.synthetic_file` and `line = line + build_meta.line_offset` (if `line` lies inside the slice, else fall back to running a full build or warning).
3. Otherwise (full build): if `ws.shadowed_files[real_file]` exists, map `file = ws.shadowed_files[real_file]`, else keep `file = real_file`.
4. Call `viewer.forward_sync(live_pdf, mapped_file, mapped_line, col)`.

### Inverse Search (`Viewer -> Neovim`)
1. When Zathura opens `live_pdf`, pass:
   ```text
   -x "nvim --server <v:servername> --remote-lua \"require('nuxifier.synctex').inverse_search([[%{input}]], %{line}, %{column})\""
   ```
2. On callback, `synctex.to_real_location` reverses the mapping:
   - If `file == build_meta.synthetic_file`, map `file = build_meta.source_override` and `line = math.max(1, line - build_meta.line_offset)`.
   - Else if `file` starts with `ws.src_dir .. "/"`, replace prefix `ws.src_dir` with `ws.root_dir`.
3. Resolve existing window/buffer in Neovim (preferring an open window showing that file), jump to `(line, col)`, and center view (`zz`).

### Viewer Adapter Interface (`lua/nuxifier/viewer/`)
`viewer/init.lua` defines a narrow backend contract (`is_available`, `open`, `is_running`, `reload`, `forward_sync`, `close`).
- `viewer/zathura.lua` is the primary adapter:
  - Uses `gdbus` (preferred) or `dbus-send` to query `org.pwmt.zathura.PID-*` on the session bus and match `filename == live_pdf` so duplicate Zathura windows are not spawned.
  - Launches with `zathura --fork -x <editor_cmd> <live_pdf>` when not running.
  - Forward sync invokes `zathura --synctex-forward "<line>:<col>:<tex_file>" <live_pdf>` (or D-Bus `SynctexView` method).
  - Reload is normally automatic on atomic file swap, with explicit D-Bus reload fallback if needed.
- Future backends (`sioyek`, `mupdf`) implement the same 6 functions and register via `viewer.register(name, adapter)`.

## 10. Async TeX Log Parsing, Diagnostics, Outline, and `status()`

### Log Parsing and Diagnostics (`parser.lua`)
- After each build finishes, `parser.parse_log_async` reads `build/<jobname>.log` using `vim.uv.fs_open` / `fs_read` / `fs_close` asynchronously and schedules Lua parsing on the main loop (`vim.schedule`).
- Parser rules:
  - Maintain a TeX file stack by tracking balanced `(<path>` entries and `)` closes to resolve warnings lacking explicit filenames.
  - Parse `-file-line-error` entries matching `^(.+):(%d+):%s*(.+)$` as `vim.diagnostic.severity.ERROR`.
  - Parse `LaTeX Warning:`, `Package <name> Warning:`, and `Class <name> Warning:` (extracting `on input line (%d+)` when present) as `WARN` when `diagnostics.show_warnings = true`.
  - Parse `Overfull/Underfull \[hv]box` warnings only when `diagnostics.show_hbox_warnings = true`.
  - Parse `biber` (`WARN -`, `ERROR -`) and `bibtex` messages from their stderr/log output.
- Translate every reported file path through `synctex.to_real_location` so diagnostics always attach to real project buffers, never shadow paths in `/dev/shm`.
- Publish into a dedicated namespace `vim.api.nvim_create_namespace("nuxifier_diagnostics")`, clearing stale entries per buffer on clean builds.

### `:NuxifierLog` and `:NuxifierOutline`
- `:NuxifierLog` opens parsed errors and warnings in the quickfix list (or a read-only scratch buffer showing the filtered build log).
- `:NuxifierOutline` scans `main.tex` and local `\input` / `\include` files for `\chapter`, `\section`, `\subsection`, `\subsubsection`, `\begin{frame}{...}`, and `\label{...}`, presenting entries via `vim.ui.select` (or quickfix list fallback) for quick navigation.

### Statusline API (`require("nuxifier").status(bufnr?)`)
Returns a deep copy of `NuxifierStatus`:
```lua
{
  state = "idle" | "debouncing" | "dumping_preamble" | "compiling" | "error",
  active = false,
  mode = "full" | "partial",
  engine = "pdflatex" | "lualatex" | "xelatex" | nil,
  root = "/abs/path/to/project" | nil,
  preamble_cached = false,
  preamble_poisoned = false,
  last_duration_ms = 296.8 | nil,
  errors = 0,
  warnings = 0,
  partial_enabled = false,
}
```

## 11. Public Commands, Optional Keymaps, and VimTeX Coexistence

### Public Commands
All 9 commands are registered lazily in `plugin/nuxifier.lua`:
- `:NuxifierStart` - start live compilation and autocmds for the current TeX project.
- `:NuxifierStop` - stop live compilation and cancel active processes for the current project.
- `:NuxifierToggle` - toggle live compilation on or off.
- `:NuxifierFullBuild` - run a full build (including bibliography reruns and root PDF sync).
- `:NuxifierRebuildPreamble` - clear cached and poisoned `.fmt` state and rebuild the preamble format.
- `:NuxifierTogglePartial` - toggle partial-document fast compilation for the project.
- `:NuxifierForwardSync` - forward-sync the PDF viewer to the current cursor line.
- `:NuxifierOutline` - open the project outline picker.
- `:NuxifierLog` - open parsed diagnostics and the latest build log.

### Optional Texifier-Style Keymaps and VimTeX Coexistence
- `shortcuts.enabled` defaults to `false` so loading `nuxifier.nvim` alongside VimTeX never alters existing `<localleader>l*` mappings.
- When `shortcuts.enabled = true`, buffer-local mappings bind under `shortcuts.prefix` (default `<localleader>n`, e.g., `<localleader>nt` toggle, `<localleader>nb` full build, `<localleader>np` rebuild preamble, `<localleader>ns` toggle partial, `<localleader>nv` forward sync, `<localleader>no` outline, `<localleader>nl` log), plus optional insert-mode Texifier math helpers (`shortcuts.insert_math = true`, e.g., `\frac`, bold/italic wrap, environment close).
- Before binding any LHS, `shortcuts.attach` checks `vim.g.loaded_vimtex` and `vim.fn.maparg(lhs, mode, false, true)`. If a mapping already exists and `coexistence.respect_vimtex = true` with `coexistence.override_vimtex_keymaps = false`, `nuxifier` skips that LHS and logs a debug note rather than overwriting it.
