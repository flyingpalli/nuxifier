# nuxifier.nvim Implementation Tasks (Phase 2)

Phase 2 is split into 7 self-contained vertical slices. Finish each slice and pass its automated tests before starting the next slice. Run the full suite with `./scripts/test.sh` or a single spec with `./scripts/test.sh <pattern>`.

---

## Slice 1: Project Root Detection, Engine Detection, and Shadow Workspace [COMPLETED]

- **Status**: Complete (all acceptance criteria and automated tests in `tests/root_shadow_spec.lua` passing).
- **Suggested thinking level**: High (straightforward filesystem, kpathsea env, and buffer-mirror logic with clear edge cases).
- **Files to create or modify**:
  - [x] Modify `lua/nuxifier/root.lua`
  - [x] Modify `lua/nuxifier/shadow.lua`
  - [x] Create `tests/root_shadow_spec.lua`
- **Acceptance criteria**:
  - [x] `root.parse_magic_comments` extracts `% !TEX root = ...` and `% !TEX program = ...` (including `TS-program`) from the first 20 lines.
  - [x] `root.detect` resolves `main_tex` from `% !TEX root` on a subfile (e.g., `sections/analysis.tex` -> `main.tex`), from `\documentclass` in the current file, or by scanning upward for a root `.tex` file, returning a deterministic `project_hash`.
  - [x] `root.detect_engine` honors config override -> magic comment -> package heuristic (`fontspec`, `luacode`, `unicode-math`, `polyglossia`) -> `pdflatex` default.
  - [x] `shadow.resolve_base_dir` selects `/dev/shm/nuxifier-nvim` when writable with free space >= `shadow.min_shm_free_mb`, and falls back to `shadow.fallback_dir` when `prefer_shm = false` or `/dev/shm` fails checks.
  - [x] `shadow.ensure` creates `src/`, `build/`, `fmt/`, and `live/` directories cleanly.
  - [x] `shadow.sync_buffers` flushes modified Neovim buffers under `root_dir` into `src/<relpath>`, removes stale shadow files once a buffer is no longer modified, and leaves untouched assets on disk.
  - [x] `shadow.build_env` returns `TEXINPUTS`, `BIBINPUTS`, and `BSTINPUTS` with `<src_dir>//:<root_dir>//:` ordering.
  - [x] `shadow.ensure_include_dirs` creates matching empty subdirectories under `build/`.
- **Required automated tests (`tests/root_shadow_spec.lua`)**:
  - [x] Magic comment parsing and relative `% !TEX root` resolution from a nested subfile.
  - [x] Engine detection across config override, magic comment, `fontspec`/`luacode` heuristics, and default fallback.
  - [x] `/dev/shm` selection and cache-directory fallback (mocking low threshold / `prefer_shm = false`).
  - [x] Unsaved buffer shadowing into `src/` and stale-shadow removal after buffer save/reset.
  - [x] `pdflatex` smoke compile using `shadow.build_env` where an unsaved shadow copy of `sections/analysis.tex` overrides the on-disk file while `refs.bib` resolves from `root_dir`.

---

## Slice 2: Single-Flight Compiler Queue, Bibliography Pipeline, and Atomic PDF Swap [COMPLETED]

- **Status**: Complete (all acceptance criteria and automated tests in `tests/compiler_spec.lua` passing).
- **Suggested thinking level**: Extra High (concurrency, libuv timers, detached process-group termination, and atomic file replacement).
- **Files to create or modify**:
  - [x] Modify `lua/nuxifier/compiler.lua`
  - [x] Modify `lua/nuxifier/init.lua` (wire `status()` updates and `full_build()`)
  - [x] Create `tests/compiler_spec.lua`
- **Acceptance criteria**:
  - [x] `compiler.schedule` debounces rapid triggers by `config.debounce_ms` and enforces at most one active build pipeline per `project_hash`.
  - [x] Requests arriving during an active build coalesce into one pending request (`full` > `partial`, `rebuild_preamble` and `sync_to_root` sticky).
  - [x] Stale draft builds (`trigger == "edit"`) terminate cleanly via detached process-group `SIGTERM` followed by `SIGKILL` after `cancel_grace_ms`. `compiler.cancel_all()` leaves zero lingering child processes.
  - [x] Full builds detect `.bcf` / `.aux` bibliography changes, run `biber` or `bibtex` automatically, and rerun `pdflatex` up to `compiler.max_reruns` times when rerun warnings appear.
  - [x] `compiler.stage_and_swap_pdf` validates `%PDF-` header and `%%EOF` trailer before atomically renaming into `live/<jobname>.pdf` and `live/<jobname>.synctex.gz`.
  - [x] Syntax errors leave the previous `live/<jobname>.pdf` byte-for-byte intact.
  - [x] Optional `sync_to_root` copies and atomically renames the validated PDF back to `<root_dir>/<jobname>.pdf` on full builds.
  - [x] `require("nuxifier").status()` reflects live state transitions (`idle`, `debouncing`, `compiling`, `error`) and `last_duration_ms`.
- **Required automated tests (`tests/compiler_spec.lua`)**:
  - [x] Full pipeline compile of `tests/fixtures/sample_project/main.tex` produces a valid `live/main.pdf` with resolved citations and references.
  - [x] Non-destructive failure test: inject a LaTeX syntax error into a shadowed buffer, rebuild, verify build reports `ok = false` while `live/main.pdf` preserves the previous valid PDF bytes.
  - [x] Single-flight coalescing test: fire 5 rapid `compiler.schedule` calls within 50 ms and assert at most 1–2 compiler invocations execute and the final PDF matches the latest buffer edit.
  - [x] Process cancellation test: start a build, call `compiler.cancel(project_hash)`, verify callback receives `cancelled = true` and child process is no longer alive.

---

## Slice 3: Preamble Precompilation (`.fmt` Dumping, Hashing, Quarantine, and Fallback) [COMPLETED]

- **Status**: Complete (all acceptance criteria and automated tests in `tests/preamble_spec.lua` passing).
- **Suggested thinking level**: Extra High (subtle TeX `initex` semantics, recursive `\input`/`.sty` dependency hashing, `%` padding invariants, and self-healing poison fallback).
- **Files to create or modify**:
  - [x] Modify `lua/nuxifier/preamble.lua`
  - [x] Modify `lua/nuxifier/compiler.lua` (integrate `.fmt` dump step and auto-retry poison fallback)
  - [x] Modify `lua/nuxifier/init.lua` (wire `rebuild_preamble()`)
  - [x] Create `tests/preamble_spec.lua`
- **Acceptance criteria**:
  - [x] `preamble.analyze` skips dumping for `lualatex`, `xelatex`, and classes in `preamble.unsafe_classes` (including `beamer`).
  - [x] `preamble.analyze` honors explicit `preamble.marker` (`% !nuxifier-endofdump`) and otherwise splits immediately before the first line matching `preamble.unsafe_packages` or `\addbibresource` / `\bibliography`, without reordering packages.
  - [x] `preamble.collect_dependencies` recursively resolves local `\input` / `\include` / `.sty` / `.cls` files (handling cyclic `\input` safely) and `compute_hash` changes whenever any local dependency or preamble line changes.
  - [x] `preamble.build_shadow_main` replaces lines `1 .. split_line - 1` with `%` lines so total line count and body line numbers remain identical to the original buffer.
  - [x] `preamble.ensure_format` runs `pdftex -ini -interaction=nonstopmode -jobname=<jobname> "&pdflatex" dump_preamble.tex` asynchronously and reuses cached `.fmt` files across identical hashes.
  - [x] Dump failure or first-use format compile failure poisons `(project_hash, preamble_hash)` and immediately succeeds via plain `pdflatex` fallback.
  - [x] `:NuxifierRebuildPreamble` clears poison state, removes old `.fmt`, and rebuilds cleanly.
- **Required automated tests (`tests/preamble_spec.lua`)**:
  - [x] Prefix-split line calculation and 1-to-1 line-number preservation check on `sample_project/main.tex` (both default quarantine mode and `% !nuxifier-endofdump` override).
  - [x] Recursive dependency hash invalidation when editing `macros.tex` (in memory via dirty buffer or temp copy) and cycle guard on mutually recursive `\input` stubs.
  - [x] Engine/class skip tests (`lualatex`, `xelatex`, `beamer`).
  - [x] Real `pdftex -ini` dump + cached `.fmt` compile on `sample_project/main.tex` (plus benchmark assertion logging cold vs `.fmt` compile time).
  - [x] Failure and poison fallback test: force a failing dump (invalid macro in preamble or corrupted `.fmt`) and assert automatic plain fallback + poison flag + `:NuxifierRebuildPreamble` recovery.

---

## Slice 4: Async TeX Log Parser, Diagnostics, `:NuxifierLog`, and `:NuxifierOutline` [COMPLETED]

- **Status**: Complete (all acceptance criteria and automated tests in `tests/parser_spec.lua` passing).
- **Suggested thinking level**: High (stateful TeX log grammar with file-stack tracking, async libuv file reading, and `vim.diagnostic` mapping).
- **Files to create or modify**:
  - [x] Modify `lua/nuxifier/parser.lua`
  - [x] Modify `lua/nuxifier/compiler.lua` (invoke async log parsing on build completion)
  - [x] Modify `lua/nuxifier/init.lua` (wire `open_log()`, `outline()`, and status error/warning counts)
  - [x] Create `tests/parser_spec.lua`
- **Acceptance criteria**:
  - [x] `parser.parse_log_text` extracts `-file-line-error` entries as `ERROR`, LaTeX/package/class warnings as `WARN`, Biber/BibTeX errors and warnings, and optional overfull/underfull hbox messages gated by `diagnostics.show_hbox_warnings`.
  - [x] File paths inside `ws.src_dir` translate back to real paths under `ws.root_dir`, and partial line offsets translate back to real line numbers.
  - [x] `parser.parse_log_async` reads logs asynchronously via `vim.uv` without blocking the editor loop.
  - [x] `parser.publish_diagnostics` attaches diagnostics to loaded real buffers in the `nuxifier_diagnostics` namespace and clears stale diagnostics after a clean build.
  - [x] `parser.extract_outline` walks `main.tex` and local `\input` / `\include` subfiles to return ordered `\chapter`, `\section`, `\subsection`, `\subsubsection`, Beamer `frame`, and `\label` entries with real file paths and 1-indexed line numbers.
  - [x] `:NuxifierLog` and `:NuxifierOutline` work cleanly in both interactive and headless test environments.
- **Required automated tests (`tests/parser_spec.lua`)**:
  - [x] Unit tests on captured TeX and Biber log fixtures covering multi-file errors, wrapped lines, file-stack `( ... )` warnings, and hbox filtering.
  - [x] Shadow-path-to-real-path translation and `vim.diagnostic.get()` verification on a real buffer loaded from `sample_project`.
  - [x] Real failing compile -> diagnostic published -> fix error -> rebuild -> diagnostics cleared to 0.
  - [x] Outline extraction test on `sample_project/main.tex` verifying sections from both `main.tex` and `sections/analysis.tex`.

---

## Slice 5: Partial-Document Fast Path [COMPLETED]

- **Status**: Complete (all acceptance criteria and automated tests in `tests/partial_spec.lua` passing).
- **Suggested thinking level**: Extra High (robust LaTeX block/environment boundary detection, `.aux` preservation without corruption, and exact line-offset math).
- **Files to create or modify**:
  - [x] Modify `lua/nuxifier/partial.lua`
  - [x] Modify `lua/nuxifier/compiler.lua` (integrate partial compilation and fallback when cursor is outside units)
  - [x] Modify `lua/nuxifier/init.lua` (wire `toggle_partial()`)
  - [x] Create `tests/partial_spec.lua`
- **Acceptance criteria**:
  - [x] `partial.find_enclosing_unit` detects Beamer `\begin{frame}...\end{frame}`, `\subsection`, `\section`, and `\chapter` around `cursor_line`, honoring `partial.granularity` and ignoring commented lines (`% ...`).
  - [x] Cursor inside preamble or outside any unit returns `nil`, triggering clean fallback to a full build.
  - [x] `partial.build_document` wraps the slice with `\nofiles` and optional read-only `main.aux` import, works with both plain and `.fmt`-padded preambles, and returns exact `line_offset`.
  - [x] Partial builds compile with `-jobname=partial` so `build/<jobname>.aux` is never overwritten.
  - [x] Diagnostics and SyncTeX coordinates from partial builds translate back to the exact real line in the active buffer (including when editing a subfile like `sections/analysis.tex`).
- **Required automated tests (`tests/partial_spec.lua`)**:
  - [x] Unit tests for `frame`, `subsection`, `section`, `chapter`, nested boundaries, commented headers, and preamble-cursor `nil` fallback.
  - [x] Line-offset round-trip assertion (`partial_line - line_offset == real_line`) across both plain and `.fmt`-padded wrappers.
  - [x] Real `pdflatex` compile of a partial slice extracted from `sample_project/sections/analysis.tex`, verifying valid PDF output, unchanged `main.aux`, and resolved `\ref`/`\cite` imported from `main.aux`.

---

## Slice 6: SyncTeX Translation and Zathura Viewer Adapter [COMPLETED]

- **Status**: Complete (all acceptance criteria and automated tests in `tests/synctex_viewer_spec.lua` passing).
- **Suggested thinking level**: High (D-Bus CLI invocation, SyncTeX coordinate mapping, and clean adapter abstraction).
- **Files to create or modify**:
  - [x] Modify `lua/nuxifier/synctex.lua`
  - [x] Modify `lua/nuxifier/viewer/init.lua`
  - [x] Modify `lua/nuxifier/viewer/zathura.lua`
  - [x] Modify `lua/nuxifier/init.lua` (wire `forward_sync()` and viewer auto-open on first successful build)
  - [x] Create `tests/synctex_viewer_spec.lua`
- **Acceptance criteria**:
  - [x] `synctex.to_shadow_location` and `synctex.to_real_location` accurately map full-build shadowed files, unshadowed project files, and partial-build synthetic files with line offsets.
  - [x] `synctex.editor_command` generates a shell-safe `nvim --server <servername> --remote-lua ...` command string (and returns `nil` cleanly if no servername is active).
  - [x] `synctex.inverse_search` translates incoming shadow paths to real paths and moves the cursor in the matching buffer/window.
  - [x] `viewer.get` returns the configured adapter (`zathura`, or a no-op adapter for `none`) and supports custom backends via `viewer.register`.
  - [x] `viewer.zathura` detects `gdbus` / `dbus-send`, builds exact launch/D-Bus/`--synctex-forward` command vectors, and degrades gracefully when no display/D-Bus session is active (e.g., headless CI).
- **Required automated tests (`tests/synctex_viewer_spec.lua`)**:
  - [x] Round-trip path and line-offset translation tests for full shadowed, full unshadowed, and partial builds.
  - [x] `editor_command` quoting test with spaces in servername paths.
  - [x] `inverse_search` buffer navigation test in headless Neovim (verifying cursor jumps to the translated real file and line).
  - [x] Viewer registry test (custom adapter registration + `none` mode) and Zathura command-construction unit tests (with mocked `vim.system` runner so tests run cleanly without X11/Wayland).

---

## Slice 7: Autocmd Lifecycle, Public Commands, Texifier Shortcuts, and VimTeX Coexistence [COMPLETED]

- **Status**: Complete (all acceptance criteria and automated tests in `tests/lifecycle_shortcuts_spec.lua`, plus full Phase 1 and Phase 2 regression suite, passing).
- **Suggested thinking level**: High (Neovim autocmd plumbing, buffer-local keymap conflict detection, and end-to-end integration tests).
- **Files to create or modify**:
  - [x] Modify `lua/nuxifier/shortcuts.lua`
  - [x] Modify `lua/nuxifier/init.lua` (complete `start`, `stop`, `toggle`, autocmd group, `VimLeavePre` hook)
  - [x] Modify `plugin/nuxifier.lua` (if any lazy filetype bootstrap for `auto_start = true` is needed)
  - [x] Create `tests/lifecycle_shortcuts_spec.lua`
- **Acceptance criteria**:
  - [x] `:NuxifierStart`, `:NuxifierStop`, and `:NuxifierToggle` attach and detach project-scoped autocmds (`TextChanged`, `TextChangedI` when configured, `BufWritePost`, `BufUnload`, `VimLeavePre`) without leaking autocmds across repeated toggles.
  - [x] Editing a live-enabled buffer schedules debounced builds, saving triggers a full build when `partial.full_build_on_save = true`, and `:NuxifierStop` cancels active builds and clears timers.
  - [x] `shortcuts.attach` binds nothing when `shortcuts.enabled = false`.
  - [x] When `shortcuts.enabled = true`, buffer-local mappings attach cleanly and never overwrite existing VimTeX or user mappings when `coexistence.respect_vimtex = true` and `coexistence.override_vimtex_keymaps = false`.
  - [x] Setting `coexistence.override_vimtex_keymaps = true` explicitly permits replacing colliding buffer-local mappings.
  - [x] `shortcuts.detach` removes only mappings created by `nuxifier.nvim`.
- **Required automated tests (`tests/lifecycle_shortcuts_spec.lua`)**:
  - [x] Start -> edit buffer -> wait for debounced build -> verify `live/main.pdf` updated and `status().state == "idle"` -> stop -> verify autocmds removed.
  - [x] VimTeX coexistence test: set `vim.g.loaded_vimtex = 1` and define a mock buffer-local `<localleader>nt` mapping, attach shortcuts with `override_vimtex_keymaps = false`, assert existing mapping is preserved, then re-test with `override_vimtex_keymaps = true` and assert override works.
  - [x] Full regression run of `./scripts/test.sh` passing all Phase 1 and Phase 2 spec files with zero errors.
