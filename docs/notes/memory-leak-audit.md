# Memory and Native Resource Leak Audit

Status: Diagnostic audit only (no code changes made).  
Scope: Shared core, editor UI, text/rendering, and Linux/X11 platform layers (`src/`). Windows-specific backends were not directly audited in this pass.

## Executive Summary

The primary driver of massive, unbounded memory growth in the editor is architectural: **`perm` (`mem_virtual.Arena`) is installed as `context.allocator` globally in `src/main.odin`**, and nearly every subsystem either explicitly passes `permanent()` or falls back to `context.allocator`.

Because virtual arenas (`mem_virtual.Arena`) do not support individual `free` or `delete` operations—only `arena_free_all`—every transient heap operation backed by `perm` becomes a no-op on `delete`/`free` and remains resident until process exit. Compounded with append-only chunk storage, non-recycling rope node pools, unpruned live-buffer synchronization, and several context/FD bugs, interactive sessions (especially those using terminals, jobs, scrolling/hit-testing, glyph eviction, or clipboard/IME) grow memory monotonically.

---

## 1. Root Cause: `permanent()` (`mem_virtual.Arena`) Used as General-Purpose Allocator

In `src/main.odin`:
- `perm` and `temp` are global `mem_virtual.Arena` instances.
- `app_context()` sets `ctx.allocator = permanent()` and `ctx.temp_allocator = mem_virtual.arena_allocator(&temp)`.
- `main()` only frees `&perm` at process exit (`defer mem_virtual.arena_free_all(&perm)` at `src/main.odin:884`).

Any subsystem using `permanent()` or defaulting `allocator := context.allocator` silently turns every `delete(...)`, `free(...)`, or container destructor into a no-op while subsequent allocations advance the arena cursor forever.

### 1.1 Document & Transaction Subsystems (`txn`, `edit`, `editor`)
- **Buffer lifecycle and edits:** Editor buffers (`Editor_Buffer`), transaction logs (`doc.log`), undo/redo operations (`ops_destroy`), child lists (`entry.children`), reloads (`editor_reload_buffer` in `src/editor.odin:1017-1054`), and keystroke/indent/edit helpers (`editing.perform_with_options` at `src/editor.odin:743`, `editing.indent` at `src/editor.odin:811`) are backed by `permanent()`.
  - `src/core/txn/txn.odin:234, 265`: `ops_destroy(entry.ops)`, `delete(entry.children)`, `delete(doc.log)`, and `chunk.destroy(&doc.store)` are no-ops when backed by `perm`.
- **Broken allocator forwarding in `txn.doc_init`:**
  - `src/core/txn/txn.odin:193` calls `chunk.init(&doc.store, {chunk_size = chunk_size})` without forwarding the caller's `allocator` parameter, so `doc.store` defaults to `context.allocator` (`permanent()`).
  - This defeats `edit.Runner`'s isolated worker arena at `src/core/edit/runner.odin:116` (`txn.doc_init_from_bytes(&runner.doc, source, {}, arena)`): the document's chunk store still allocates into `perm`.
- **`Edit` worker thread allocation:**
  - `src/core/edit/runner.odin:130-131` sets `context.allocator = allocator` (`permanent()`) around `thread.create(edit_worker)`. Subsequent `thread.destroy` calls (`runner.odin:194, 207`) are no-ops on `perm`.

### 1.2 Terminal & Background Job Output
- **Terminal buffer sync (`src/terminal_ui.odin`):**
  - While `grid_stream_init`/`render`/`styles` were moved to `runtime.heap_allocator()`, `buffer.doc` still uses `permanent()`.
  - `editor_terminal_sync_visible`, `editor_terminal_sync_append`, and `editor_terminal_sync_full` (`src/terminal_ui.odin:325-426`) call `txn.doc_apply(..., permanent())` and `txn.doc_collapse_history(doc)` on dirty frames, continuously appending new data into `perm`.
- **Job services and output buffers (`src/editor.odin`, `src/job_ui.odin`):**
  - `job_service_init(..., permanent())` (`src/editor.odin:281`), `filter_registry_init(..., permanent())` (`src/editor.odin:297`), and `output_init(..., permanent())` (`src/job_ui.odin:122, 191`) all use `perm`.
  - Job metadata (`buffer.job_name`, `job_command`, `job_working_dir`, `state.pending_error`) also remains in `perm` permanently.

### 1.3 Text Rendering, Glyph Cache, and Font Fallback
- **Glyph cache page evictions (`src/glyph_cache.odin`, `src/text/glyphcache/`):**
  - `src/glyph_cache.odin:22` initializes the cache with `glyphcache.init(..., permanent())`.
  - In `src/text/glyphcache/glyphcache.odin` (`evict_lru`, lines `307-370` region), `delete(page.pixels)` (1 or 4 MiB per page) and `delete(page.keys)` are no-ops on `perm`, while `new_page` allocates another 1–4 MiB page in `perm`.
  - `src/text/glyphcache/rasterize_linux.odin:113`: `native_color_bitmap` allocates `width * height * 4` bytes via `cache.allocator` (`perm`), and `rasterized_destroy` is a no-op.
- **Unbounded fallback probing past `MAX_FALLBACK_MISSES` (`src/fonts.odin`, `src/text/fonts/native_linux.odin`):**
  - `font_set` is initialized on `permanent()` (`src/fonts.odin:23`).
  - In `src/text/fonts/native_linux.odin:306-378`, once `MAX_FALLBACK_MISSES` (`64`) is reached, `record_fallback_miss` stops recording misses. Unmatched codepoints then re-trigger `ensure_fallback` on every frame or hit-test, leaking failed candidate strings and errors into `perm` repeatedly.

### 1.4 Clipboard & IME
- **X11 Clipboard (`src/clipboard_linux.odin`, `src/platform/x11clipboard/`):**
  - `src/clipboard_linux.odin:13` initializes `x11clipboard` with `permanent()`, and `src/editor.odin:625` calls `services.clipboard.poll(..., permanent())`.
  - Copied/owned buffers, read buffers, and incremental transfer buffers (`read.buf`, `owned[].data`, `incr[].data` in `src/platform/x11clipboard/x11clipboard.odin`, `owner.odin`, `reader.odin`) accumulate in `perm` across every clipboard read/write.
- **IME Preedit (`src/main.odin`, `src/core/ime/ime.odin`, `src/platform/x11ime/x11ime.odin`):**
  - `src/main.odin:189` initializes preedit with `ime.init(&state.preedit, {allocator = permanent()})`.
  - `src/core/ime/ime.odin:99, 106` allocates `replacement` and calls no-op `delete(state.text, state.allocator)` against `perm` on every preedit update.
  - `src/platform/x11ime/x11ime.odin`: `lookup_commit` on `.BufferOverflow` (>256 bytes) allocates and deletes `owned` in `perm`.

---

## 2. Live-Buffer Growth Independent of `perm`

Even if document allocators are switched to a free-capable heap allocator, live long-lived buffers (especially `.Terminal` and `.Job_Output`) will still leak memory internally because neither the rope pool nor the chunk store reclaims dead structures during editing or history collapse:

- **Non-recycling rope node pool (`src/core/rope/tree.odin`):**
  - Nodes are allocated via `pool.get(&tree.pool)` (`tree.odin:261-262, 510-522` region), but `pool.put` is never called during edits or history collapse; the pool is only freed as a whole in `tree_destroy` via `pool.destroy(&tree.pool)`.
- **Append-only chunk store (`src/core/chunk/chunk.odin`):**
  - `chunks: [dynamic]chunk_header` (`chunk.odin:109`) is strictly append-only. Hash table growth (`grow_table`) attempts `delete(t.hashes)` and `delete(t.ids)` (which are currently no-ops on `perm`).
  - Orphaned chunks produced when old terminal scrollback or edited text is replaced are never garbage-collected or compacted.
- **History collapse without compaction (`src/core/txn/txn.odin`, `src/terminal_ui.odin`):**
  - Calling `txn.doc_collapse_history(doc)` after `txn.doc_apply` (e.g., on every terminal dirty sync in `src/terminal_ui.odin`) removes undo history references, but leaves unreachable rope nodes in `tree.pool` and orphaned text chunks in `doc.store`.

---

## 3. Temporary Allocator, `defer`, Job Slot, and Native Resource Leaks

Several leaks are independent of `perm`:

1. **X11 IME callbacks leak into Odin's `runtime.default_temp_allocator` (`src/platform/x11ime/x11ime.odin`):**
   - `preedit_start`, `preedit_draw`, `preedit_caret`, and `preedit_done` reset `context = runtime.default_context()` (`x11ime.odin:194, 202, 238, 252` region).
   - Downstream `input.describe` calls allocate into `runtime.default_temp_allocator`, which is never cleared (unlike `main.odin`'s `temp` arena).
2. **`event()` does not reset `&temp` (`src/main.odin:259-290`):**
   - `frame()` resets `&temp` via `defer mem_virtual.arena_free_all(&temp)` (`line 221`), whereas `event()` installs `context = app_context()` without freeing `&temp`. Any `temp_allocator` usage triggered solely during event processing (when frames aren't clearing it or between frames) stays alive until the next `frame()`.
3. **`defer` inside loop in `text_hit_test` (`src/text_hit_native.odin:81, 88, 112`):**
   - `defer shaping.tab_expansion_destroy(&expansion)`, `defer shaping.destroy(&visible.text)`, and `defer delete(rows)` are placed inside `for line_offset in 0 ..< line_count` (up to `4096` lines). Cleanup stacks up for all lines until `text_hit_test` returns instead of running per iteration (and while backed by `perm`, the underlying `delete` calls are also no-ops).
4. **Wedged job slots on stdout overflow (`src/job_ui.odin`, `src/core/process/`):**
   - In `editor_job_poll_regex` (`src/job_ui.odin:340-377`) + `regex_search_consume` (`src/core/process/regex.odin:117-125`), and `editor_poll_selection_job` (`src/job_ui.odin:457-496`) + `selection_pipe_consume` (`src/core/process/selection.odin:180-188`), stdout overflow transitions status to `.Failed` without draining/releasing remaining `pump` records. `pump_drained` stays `false`, wedging the job slot.
5. **Missing failure cleanup when opening terminals (`src/terminal_ui.odin:94-101`):**
   - `editor_open_terminal` allocates/initializes `buffer` but omits `editor_destroy_buffer(buffer)` if `editor_open_buffer_in_column` fails.
6. **PTY FD inheritance and X11 window/INCR cleanup:**
   - `src/core/process/pty_linux.odin` (`pty_open` / `child_exec_pty`, lines `78, 98, 169-216`): `pty_open` omits `.CLOEXEC`, and `child_exec_pty` omits `child_close_others`, leaking master PTY file descriptors into subsequent child processes.
   - `src/platform/x11clipboard/x11clipboard.odin` (`lines 132-178, 206, 221-232, 294-297`): teardown does not call `xlib.DestroyWindow`, and `incr` transfer slots have no timeout if a peer stalls.

---

## 4. Suggested Discussion Topics for Remediation

When ready to discuss fixes, key architectural decisions include:
1. **Allocator separation:** Replace `perm` as the default `context.allocator` with a free-capable general allocator (or explicit per-subsystem/per-buffer heap/arena pairs with real `free`/`destroy` semantics), keeping `perm` strictly for true process-lifetime immutable data.
2. **Allocator plumbing fixes:** Forward `allocator` cleanly through `txn.doc_init` -> `chunk.init`, and audit X11 IME callbacks so `runtime.default_context()` / `default_temp_allocator` is never used.
3. **Rope & chunk reclamation:** Add `pool.put` node recycling in `core/rope` and chunk refcounting/compaction (or bounded ring/rolling storage) for live streaming buffers like `.Terminal` and `.Job_Output`.
4. **Targeted resource fixes:** Clamp/drain `pump` records on stdout overflow, add `.CLOEXEC` / `child_close_others` in `pty_linux.odin`, fix `defer`-in-loop in `text_hit_test`, fix `editor_open_terminal` error cleanup, bound `INCR` clipboard slots and destroy the X11 clipboard window, and cache misses or bound work cleanly past `MAX_FALLBACK_MISSES`.
