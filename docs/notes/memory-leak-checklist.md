# Memory Leak Remediation Checklist

Source audit: [memory-leak-audit.md](memory-leak-audit.md)

## Phase 0: Baseline Allocator Wiring (Current)

- [x] Replace `mem.panic_allocator()` fallback and `app_context().allocator` (`perm`) with `runtime.default_allocator()` (`mem.Tracking_Allocator` in `ODIN_DEBUG` builds), keeping `permanent()` backed by `perm` for explicit permanent allocations (`src/main.odin`).
- [x] Switch `runtime.heap_allocator()` call sites (`console.grid_stream_init`, `buffer.terminal.render`, `buffer.terminal.styles` in `src/terminal_ui.odin`) to `context.allocator`.

---

## 1. Allocator Separation (Migrating Mutable Subsystems Off `perm`)

Keep `permanent()` (`perm`) strictly for true process-lifetime immutable data (such as logging sinks/paths and lifecycle fatal errors); migrate mutable/short-lived subsystems to free-capable allocators (`context.allocator` or dedicated per-subsystem/per-buffer arenas/heaps with real destruction):

- [ ] **Document & Transaction Subsystems (`src/core/txn/txn.odin`, `src/editor.odin`, `src/core/edit/runner.odin`):**
  - [ ] Fix allocator forwarding in `txn.doc_init` (`src/core/txn/txn.odin`) so `chunk.init(&doc.store, ...)` receives the caller's `allocator` instead of falling back to `context.allocator` (unblocking isolated `edit.Runner` worker arenas).
  - [ ] Migrate `Editor_Buffer` documents (`buffer.doc`), reloads (`editor_reload_buffer`), and edit/indent operations (`editing.perform_with_options`, `editing.indent`) off `permanent()` onto a free-capable allocator so `txn.doc_destroy`, `ops_destroy`, `entry.children`, `doc.log`, and `chunk.destroy` reclaim memory.
  - [ ] Migrate `edit.Runner` worker thread allocation (`src/core/edit/runner.odin`) off `permanent()` so `thread.destroy` reclaims the thread handle.
- [ ] **Terminal & Background Job Services (`src/terminal_ui.odin`, `src/editor.odin`, `src/job_ui.odin`):**
  - [ ] Migrate terminal `buffer.doc`, `txn.doc_apply`, PTY state, and `job_name` off `permanent()` onto a free-capable allocator.
  - [ ] Migrate `job_service_init`, `filter_registry_init`, `output_init`, `job_command`, `job_working_dir`, and `state.pending_error` off `permanent()`.
- [ ] **Text Rendering, Glyph Cache & Font Fallback (`src/glyph_cache.odin`, `src/text/glyphcache/`, `src/fonts.odin`, `src/text/fonts/`):**
  - [ ] Migrate `glyphcache.init` (`src/glyph_cache.odin`) off `permanent()` so `evict_lru` (`delete(page.pixels)`, `delete(page.keys)`) and `rasterized_destroy` (`native_color_bitmap`) actually free evicted 1-4 MiB pages.
  - [ ] Migrate `fonts.init` (`src/fonts.odin`) off `permanent()` and bound/cache fallback misses past `MAX_FALLBACK_MISSES` (`64`) in `src/text/fonts/native_linux.odin` so unmatched codepoints do not re-trigger `ensure_fallback` and leak candidate strings/errors every frame.
- [ ] **Clipboard & IME (`src/clipboard_linux.odin`, `src/platform/x11clipboard/`, `src/main.odin`, `src/ime_linux.odin`, `src/core/ime/`, `src/platform/x11ime/`):**
  - [ ] Migrate `x11clipboard.init` and `services.clipboard.poll` off `permanent()` so read/owned/INCR transfer buffers (`read.buf`, `owned[].data`, `incr[].data`) are freed.
  - [ ] Migrate `ime.init(&state.preedit, ...)` and `x11ime` (`lookup_commit` `.BufferOverflow` path) off `permanent()` so preedit updates free old text.

---

## 2. Live-Buffer Growth & Internal Reclamation

Prevent unbounded internal growth in long-lived buffers (`.Terminal`, `.Job_Output`, edited files) even when backed by a free-capable allocator:

- [ ] **Rope node recycling (`src/core/rope/tree.odin`):** Call `pool.put` to recycle unreachable rope nodes during edits and history collapse instead of only freeing the pool in `tree_destroy`.
- [ ] **Chunk reclamation/compaction (`src/core/chunk/chunk.odin`):** Replace or supplement strictly append-only `chunks: [dynamic]chunk_header` with refcounting/compaction or bounded rolling/ring storage for streaming buffers.
- [ ] **History collapse compaction (`src/core/txn/txn.odin`, `src/terminal_ui.odin`):** Reclaim unreachable rope nodes and orphaned text chunks when `txn.doc_collapse_history` prunes undo history.

---

## 3. Targeted Resource, Temp Allocator, `defer`, Job Slot, and FD Leaks

- [ ] **X11 IME callback context (`src/platform/x11ime/x11ime.odin`):** Stop resetting `context = runtime.default_context()` in `preedit_start`, `preedit_draw`, `preedit_caret`, and `preedit_done` (which leaks `input.describe` allocations into `runtime.default_temp_allocator`); install a managed context/scratch allocator or free explicitly.
- [ ] **Event-loop scratch reset (`src/main.odin`):** Reset `&temp` (or bound scratch usage) at the end of `event()` as well as `frame()`, so event-triggered `context.temp_allocator` allocations do not linger until the next `frame()`.
- [ ] **`defer`-in-loop in `text_hit_test` (`src/text_hit_native.odin`):** Move per-line cleanup (`shaping.tab_expansion_destroy`, `shaping.destroy`, `delete(rows)`) into a per-iteration helper or explicit end-of-iteration cleanup instead of `defer` inside the `for line_offset in 0 ..< line_count` loop.
- [ ] **Wedged job slots on stdout overflow (`src/job_ui.odin`, `src/core/process/regex.odin`, `src/core/process/selection.odin`):** Drain/release remaining `pump` records when stdout overflows and transitions to `.Failed` so `pump_drained` becomes `true` and the job slot is releasable.
- [ ] **Error cleanup in `editor_open_terminal` (`src/terminal_ui.odin`):** Call `editor_destroy_buffer(buffer)` if `editor_open_buffer_in_column` fails after allocating/initializing `buffer`.
- [ ] **PTY FD inheritance (`src/core/process/pty_linux.odin`):** Set `.CLOEXEC` in `pty_open` and call `child_close_others` in `child_exec_pty` so master PTY descriptors do not leak into subsequent child processes.
- [ ] **X11 clipboard teardown & INCR bounds (`src/platform/x11clipboard/x11clipboard.odin`):** Call `xlib.DestroyWindow` during teardown and add a timeout/eviction bound for stalled `incr` transfer slots.
