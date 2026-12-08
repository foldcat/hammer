// Hammer application entry (package main).
//
// This file is the application layer (SPECS.md §3.2): it implements the
// platform service interfaces (src/platform) with Sokol and drives the
// editor core (src/core/lifecycle, src/core/logging, src/core/errs) from
// the Sokol callbacks. The core never imports Sokol.
//
// Test hooks (all ignored unless set):
//   HAMMER_AUTOQUIT_FRAMES=<n>  request quit after n frames (headless smoke test)
//   HAMMER_TEST_PANIC=1         panic during frame 2 (panic-reporting smoke test)
//   HAMMER_RENDER_PROBE=1       log rendered pixel colors at frame 5 (render validation)
//   HAMMER_TEST_DPI_SCALES=...  comma-separated per-frame scales (at most 8)
//   HAMMER_TEST_IGNORE_JOB=<path>  start the purpose-built ignore helper for Stop integration
//   HAMMER_TEST_FLOOD_JOB=<path>  start the purpose-built flood helper for output integration
//   HAMMER_TEST_PIPE_JOB=<path>   start the purpose-built selection pipe helper for replacement integration
//   HAMMER_TEST_PIPE_DELAY=1      delay test-helper output for stale-target conflict integration
//   HAMMER_LOG=<path>           log file path; empty string disables file logging
package main

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:mem"
import mem_virtual "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"

import sapp "sokol:app"
import sg "sokol:gfx"
import sglue "sokol:glue"
import slog "sokol:log"

import "core/errs"
import "core/lifecycle"
import "core/logging"
import "platform"

import generated "config/generated"
import coords "core/coords"
import config "core/config"
import "core/dpi"
import input "core/input"
import "core/ime"
import fonts "text/fonts"

MAX_TEST_DPI_SCALES :: 8

State :: struct {
	pass_action:     sg.Pass_Action,
	frame_count:     i64,
	autoquit_frames: i64, // 0 = disabled
	test_panic:      bool,
	// probe_frame is the frame at which the render probe fires
	// (HAMMER_RENDER_PROBE); 0 = disabled.
	probe_frame:     i64,
	// dpi is the editor-owned, always-valid scale and font-size state.
	// Input normalization and rendering trust this validated cache.
	dpi:             dpi.State,
	preedit:         ime.State,
	test_dpi_scales: [MAX_TEST_DPI_SCALES]f32,
	test_dpi_count:  int,
}

state: State

// cfg is the configuration compiled into the binary (M01.02): the
// generated package staged by make.odin from the trusted user config.
// It is static data owned by the generated package; never freed.
cfg: config.Resolved

// app is the single lifecycle owner for the process (AGENTS.md §13:
// one mutation owner). All transitions go through the lifecycle procs.
app: lifecycle.App

// services is the Sokol-backed implementation of the platform service
// interfaces; the core consumes only these proc pointers.
services: platform.Services

// Allocation layout (AGENTS.md §10.5, SPECS.md §17.4):
//
//   - `default_app_allocator` returns the regular general-purpose allocator
//     (`runtime.default_allocator()`), wrapped in `mem.Tracking_Allocator`
//     when `ODIN_DEBUG` is enabled, and is installed as `context.allocator`
//     in `app_context()`.
//   - `perm` is the permanent arena for explicit `permanent()` allocations
//     that live for the whole program and are released in one shot at the
//     end of main. Before `init_arenas` succeeds, `permanent()` falls back
//     to `default_app_allocator()`.
//   - `temp` is the frame-scratch arena, installed as
//     `context.temp_allocator`; it is reset at the end of every frame.
//     Nothing may borrow from it across frames.
perm: mem_virtual.Arena
perm_ready := false

temp: mem_virtual.Arena

when ODIN_DEBUG {
	track: mem.Tracking_Allocator
	track_ready := false
}

// default_app_allocator returns the general-purpose allocator used for
// context.allocator: a tracking allocator in debug builds and
// runtime.default_allocator() in release builds.
default_app_allocator :: proc() -> mem.Allocator {
	when ODIN_DEBUG {
		if track_ready {
			return mem.tracking_allocator(&track)
		}
	}
	return runtime.default_allocator()
}

// permanent returns the allocator for program-lifetime data.
permanent :: proc() -> mem.Allocator {
	if !perm_ready {
		return default_app_allocator()
	}
	return mem_virtual.arena_allocator(&perm)
}

// init_arenas reserves the permanent and frame-scratch arenas.
init_arenas :: proc() -> bool {
	if err := mem_virtual.arena_init_growing(&perm); err != nil {
		os.write_string(os.stderr, "hammer: fatal: cannot create the permanent arena\n")
		return false
	}
	perm_ready = true
	if err := mem_virtual.arena_init_growing(&temp); err != nil {
		mem_virtual.arena_destroy(&perm)
		perm_ready = false
		os.write_string(os.stderr, "hammer: fatal: cannot create the frame-scratch arena\n")
		return false
	}
	return true
}

// app_context returns the context used by main and all Sokol callbacks:
// default per-thread state, the regular/tracking default allocator, the
// frame-scratch arena as the temp allocator, the editor logger, and the
// panic reporter.
app_context :: proc() -> runtime.Context {
	ctx := runtime.default_context()
	ctx.allocator = default_app_allocator()
	ctx.temp_allocator = mem_virtual.arena_allocator(&temp)
	logging.install(&ctx)
	return ctx
}

// request_quit records the quit in the lifecycle, logs it, and asks the
// backend to quit. `err` (required for fatal reasons) transfers
// ownership to the lifecycle on success only.
request_quit :: proc(reason: lifecycle.Quit_Reason, source: string, err := errs.Error{}) {
	lifecycle.app_request_quit(&app, reason, err)
	log.infof("lifecycle: quit requested (reason=%v, source=%s)", reason, source)
	sapp.request_quit()
}

init :: proc "c" () {
	context = app_context()

	sg.setup({environment = sglue.environment(), logger = {func = slog.func}})
	if !sg.isvalid() {
		request_quit(.Init_Failed, "init", errs.new(.Internal, "sokol gfx setup failed"))
		return
	}

	// The window clear color is the configured body background: the
	// body rectangle (M01.06) paints the same color, and the clear
	// covers the border padding around the tag/body rectangles, so
	// config edits visibly change the rendered output after a
	// rebuild (M01 acceptance).
	c := cfg.Theme.Body_Bg
	state.pass_action.colors[0] = {
		load_action = .CLEAR,
		clear_value = sg.Color{c[0], c[1], c[2], c[3]},
	}

	if len(os.args) > 2 {
		request_quit(.Init_Failed, "command-line", errs.new(.Invalid_Input, "usage: hammer [filename]"))
		return
	}
	startup_path := ""
	if len(os.args) == 2 {
		startup_path = os.args[1]
	}
	if err := editor_init(startup_path); !errs.ok(err) {
		request_quit(.Init_Failed, "editor-init", err)
		return
	}
	init_product_clipboard()

	// M01.06: the basic column/tag/body rectangle renderer.
	render_setup()

	// First real consumption of the platform window service: physical
	// framebuffer metrics converted to logical layout units through
	// core/coords (M01.03). A garbage scale degrades to 1.0 instead of
	// crashing (M01 acceptance).
	_, _, scale := window_metrics("window")
	init_fonts()
	init_glyph_cache(scale)
	if preedit_err := ime.init(&state.preedit, {allocator = permanent()}); !errs.ok(preedit_err) {
		request_quit(.Init_Failed, "ime-init", preedit_err)
		return
	}
	init_product_ime()

	// The font point size through the §9.6 chain: points → logical px
	// (×96/72) → physical px (× scale). M05 turns this into the
	// rendering font size; logging it now pins the wiring end to end.
	font_px, ferr := coords.points_to_physical_px(cfg.Font_Size_Points, scale)
	if errs.ok(ferr) {
		log.infof(
			"font: %vpt = %v logical px = %v physical px",
			cfg.Font_Size_Points,
			coords.points_to_logical_px(cfg.Font_Size_Points),
			font_px,
		)
	} else {
		log.warnf("font: %v (using points → logical px only)", errs.describe(ferr))
		errs.destroy(&ferr)
	}
	desc := config.describe(cfg, context.temp_allocator)
	log.info(desc)
}

frame :: proc "c" () {
	context = app_context()

	// Reclaim the frame scratch arena at the end of every frame. All
	// frame-local allocations (log-line formatting, config.describe,
	// env reads) land in `temp` via context.temp_allocator and must
	// never be held across this reset (AGENTS.md §10.5).
	defer mem_virtual.arena_free_all(&temp)

	state.frame_count += 1
	sync_dpi_changes()
	editor_poll_edit()
	editor_poll_jobs()
	editor_poll_job_quit()
	editor_poll_clipboard()
	editor_poll_scrollbar()
	editor_poll_terminals()

	if app.phase == .Initializing {
		lifecycle.app_enter_running(&app)
		log.info("lifecycle: running")
	}

	if app.phase == .Running {
		if state.test_panic && state.frame_count >= 2 {
			// Exercises the panic-reporting path end to end: the
			// message must land in the log file and the process must
			// exit nonzero.
			panic("hammer test panic (HAMMER_TEST_PANIC)")
		}
		if state.autoquit_frames > 0 && state.frame_count >= state.autoquit_frames {
			request_quit(.Autoquit, "autoquit")
		}
	}

	sg.begin_pass({action = state.pass_action, swapchain = sglue.swapchain()})
	render_frame()
	sg.end_pass()
	sg.commit()
}

sync_dpi_changes :: proc() {
	window_metrics("window dpi changed", log.Level.Info, false)
}

event :: proc "c" (ev: ^sapp.Event) {
	context = app_context()

	#partial switch ev.type {
	case .KEY_DOWN, .KEY_UP, .CHAR, .MOUSE_DOWN, .MOUSE_UP, .MOUSE_MOVE, .MOUSE_SCROLL:
		// Normalize backend facts, then resolve and execute editor actions.
		// M07 adds the Acme pointer chord layer.
		e, ok := normalize_sapp_event(ev)
		if !ok {
			return
		}
		editor_consume_input(e)
		if kd, is_down := e.(input.Key_Down); is_down && !kd.repeat && kd.key == .Escape {
			// A live terminal forwards Escape to the child (so it reaches
			// vim/htop/less). Elsewhere it only cancels an in-progress edit.
			if !editor_active_terminal() {
				editor_cancel_edit()
			}
		}
	case .QUIT_REQUESTED:
		editor_request_close(.Quit, .OS_Close)
		if !lifecycle.app_is_quitting(&app) {
			sapp.cancel_quit()
		}
	case .UNFOCUSED, .ICONIFIED, .SUSPENDED:
		editor_cancel_pointer_gesture()
	case .RESIZED:
		// Resize must survive any scale value the backend reports
		// (M01 acceptance): the conversion validates and falls back.
		window_metrics("window resized", log.Level.Debug)
	}
}

cleanup :: proc "c" () {
	context = app_context()

	cleanup_product_ime()
	ime.destroy(&state.preedit)
	text_render_destroy()
	glyph_cache_destroy()
	fonts.destroy(&font_set)
	editor_destroy()
	cleanup_product_clipboard()
	sg.shutdown()
	lifecycle.app_enter_shutdown(&app)
	log.infof(
		"lifecycle: shutdown (phase=%v, quit_reason=%v, frames=%v)",
		app.phase,
		app.quit_reason,
		state.frame_count,
	)
}

// finalize_lifecycle normalizes the phase after sapp.run returns. The
// cleanup callback normally moved the app to .Shutdown; if the backend
// returned without it, drive the remaining transitions here so the exit
// path is uniform and the fatal error is reported either way.
finalize_lifecycle :: proc() {
	#partial switch app.phase {
	case .Initializing, .Running:
		log.warnf("backend returned while lifecycle phase was %v; recording quit", app.phase)
		lifecycle.app_request_quit(&app, .User_Request)
		lifecycle.app_enter_shutdown(&app)
	case .Quitting:
		lifecycle.app_enter_shutdown(&app)
	case .Shutdown, .Exited:
	}
	if !errs.ok(app.fatal_error) {
		log.errorf("fatal: %v", errs.describe(app.fatal_error))
	}
	lifecycle.app_enter_exited(&app)
	log.infof("lifecycle: exited (quit_reason=%v)", app.quit_reason)
}

// setup_logging initializes the logging subsystem. The log path is
// HAMMER_LOG when set (empty = console only), otherwise the per-user
// state directory. A file that cannot be opened is not fatal: init
// leaves console logging active and reports the failure.
setup_logging :: proc() -> errs.Error {
	options := logging.Options {
		ident = "hammer",
	}
	if path, found := os.lookup_env("HAMMER_LOG", context.temp_allocator); found {
		options.file_path = path // "" disables file logging
	} else {
		options.file_path = default_log_path()
	}
	if options.file_path != "" {
		// init does not create directories; best effort, failure is
		// reported by init itself.
		os.make_directory_all(parent_dir(options.file_path))
	}
	return logging.init(options, permanent())
}

// default_log_path returns the per-user log file path (frame-scratch
// allocation; borrowed until the next frame reset — logging.init clones
// it into the permanent arena before then). Falls back to ""
// (console only) when no writable base can be determined.
default_log_path :: proc() -> string {
	if xdg, found := os.lookup_env("XDG_STATE_HOME", context.temp_allocator); found && xdg != "" {
		return fmt.tprintf("%s/hammer/log/hammer.log", xdg)
	}
	if home, found := os.lookup_env("HOME", context.temp_allocator); found && home != "" {
		return fmt.tprintf("%s/.local/state/hammer/log/hammer.log", home)
	}
	return ""
}

// parent_dir returns the directory part of `path` (borrowed slice into
// `path`, valid until `path`'s backing storage changes).
parent_dir :: proc(path: string) -> string {
	last := 0
	for r, i in path {
		if r == '/' || r == '\\' {
			last = i + 1
		}
	}
	return path[:last]
}

// setup_services wires the Sokol-backed implementations into the
// platform service table.
setup_services :: proc() {
	services = platform.Services {
		window = platform.Window_Service {
			framebuffer_size = sokol_framebuffer_size,
			dpi_scale = sokol_dpi_scale,
		},
		ime = {notify = handle_product_ime},
	}
}

handle_product_ime :: proc(user: rawptr, event: platform.IME_Event) {
	if event.kind == .Error {
		log.errorf("ime: %s", event.err.message)
		return
	}
	switch event.kind {
	case .Preedit:
		if !ime.snapshot(&state.preedit).active {
			if err := ime.begin(&state.preedit); !errs.ok(err) {
				log.errorf("ime: %s", err.message)
				errs.destroy(&err)
				return
			}
		}
		err := ime.update(&state.preedit, event.text, event.caret)
		if !errs.ok(err) {
			log.errorf("ime: %s", err.message)
			errs.destroy(&err)
			return
		}
		snapshot := ime.snapshot(&state.preedit)
		log_input_event(input.Preedit{text = snapshot.text, caret = snapshot.caret})
	case .Preedit_Caret:
		err := ime.set_caret(&state.preedit, event.caret)
		if !errs.ok(err) {
			log.errorf("ime: %s", err.message)
			errs.destroy(&err)
			return
		}
		snapshot := ime.snapshot(&state.preedit)
		log_input_event(input.Preedit{text = snapshot.text, caret = snapshot.caret})
	case .Preedit_Done:
		ime.done(&state.preedit)
		log_input_event(input.Preedit{})
	case .Commit:
		editor_consume_input(input.Commit_Text{text = string(event.text), modifiers = event.modifiers})
	case .Error:
	}
}

sokol_framebuffer_size :: proc(user: rawptr) -> (width, height: i32) {
	return i32(sapp.width()), i32(sapp.height())
}

sokol_dpi_scale :: proc(user: rawptr) -> f32 {
	if state.test_dpi_count > 0 {
		index := min(int(state.frame_count), state.test_dpi_count - 1)
		return state.test_dpi_scales[index]
	}
	return platform_dpi_scale()
}

// window_metrics fetches physical metrics and refreshes the validated DPI
// state. Invalid updates retain the last valid scale (initially 1.0). A nonzero
// zoom_points applies a requested runtime font size without changing the config.
window_metrics :: proc(
	what: string,
	level := log.Level.Info,
	log_always := true,
	zoom_points := f32(0),
) -> (
	physical: coords.Physical_Size,
	logical: coords.Logical_Size,
	scale: f32,
) {
	previous_scale := state.dpi.scale
	previous_points := state.dpi.points
	previous_glyph_size := state.dpi.glyph_pixel_size
	requested_points := previous_points
	if zoom_points != 0 {
		requested_points = zoom_points
	}
	width, height := services.window.framebuffer_size(services.user)
	scale = services.window.dpi_scale(services.user)
	physical = coords.Physical_Size{f32(width), f32(height)}
	converted, err := coords.to_logical_size(physical, scale)
	if !errs.ok(err) {
		if log_always {
			log.logf(log.Level.Error, "window: %v (retaining the last valid scale)", errs.describe(err))
		}
		errs.destroy(&err)
		scale = previous_scale
		logical = coords.Logical_Size{physical.width / scale, physical.height / scale}
	} else {
		logical = converted
	}
	_, dpi_err := dpi.update(&state.dpi, requested_points, scale)
	if !errs.ok(dpi_err) {
		if log_always {
			log.errorf("dpi: %v (retaining the last valid state)", errs.describe(dpi_err))
		}
		errs.destroy(&dpi_err)
		scale = previous_scale
		logical = coords.Logical_Size{physical.width / scale, physical.height / scale}
	}
	if scale != previous_scale {
		log.infof(
			"dpi: scale %.4f -> %.4f, font %.4f physical px, generation=%d",
			previous_scale,
			scale,
			state.dpi.physical_pixel_size,
			state.dpi.generation,
		)
	}
	if state.dpi.points != previous_points {
		log.infof(
			"zoom: font %.1fpt -> %.1fpt, glyph %d physical px, generation=%d",
			previous_points,
			state.dpi.points,
			state.dpi.glyph_pixel_size,
			state.dpi.generation,
		)
	}
	if state.dpi.glyph_pixel_size != previous_glyph_size {
		invalidate_glyph_cache(scale)
	}
	if log_always || scale != previous_scale {
		log.logf(
			level,
			"%s: %vx%v px, %vx%v logical, dpi_scale=%.4f, backend=%v",
			what,
			width,
			height,
			logical.width,
			logical.height,
			scale,
			sg.query_backend(),
		)
	}
	return
}

apply_text_zoom :: proc(action: dpi.Zoom_Action) {
	next, changed := dpi.next_zoom_points(state.dpi.points, cfg.Font_Size_Points, action)
	if !changed {
		return
	}
	window_metrics("text zoom", log.Level.Info, true, next)
}

// ---- Input normalization (M01.04) --------------------------------------
//
// The application layer owns every backend-specific mapping; the core
// input package carries only editor semantics (M01 acceptance: no
// dependency-specific code leaks into the core).

// sokol_key_map translates sokol_app keycodes into editor keys. Gaps
// and unknown keycodes read as input.Key.Invalid; WORLD_1/WORLD_2 are
// layout-dependent non-US keys and stay unmapped on purpose.
sokol_key_map := [int(sapp.Keycode.MENU) + 1]input.Key {
	int(sapp.Keycode.SPACE) = .Space,
	int(sapp.Keycode.APOSTROPHE) = .Apostrophe,
	int(sapp.Keycode.COMMA) = .Comma,
	int(sapp.Keycode.MINUS) = .Minus,
	int(sapp.Keycode.PERIOD) = .Period,
	int(sapp.Keycode.SLASH) = .Slash,
	int(sapp.Keycode._0) = .D0,
	int(sapp.Keycode._1) = .D1,
	int(sapp.Keycode._2) = .D2,
	int(sapp.Keycode._3) = .D3,
	int(sapp.Keycode._4) = .D4,
	int(sapp.Keycode._5) = .D5,
	int(sapp.Keycode._6) = .D6,
	int(sapp.Keycode._7) = .D7,
	int(sapp.Keycode._8) = .D8,
	int(sapp.Keycode._9) = .D9,
	int(sapp.Keycode.SEMICOLON) = .Semicolon,
	int(sapp.Keycode.EQUAL) = .Equal,
	int(sapp.Keycode.A) = .A,
	int(sapp.Keycode.B) = .B,
	int(sapp.Keycode.C) = .C,
	int(sapp.Keycode.D) = .D,
	int(sapp.Keycode.E) = .E,
	int(sapp.Keycode.F) = .F,
	int(sapp.Keycode.G) = .G,
	int(sapp.Keycode.H) = .H,
	int(sapp.Keycode.I) = .I,
	int(sapp.Keycode.J) = .J,
	int(sapp.Keycode.K) = .K,
	int(sapp.Keycode.L) = .L,
	int(sapp.Keycode.M) = .M,
	int(sapp.Keycode.N) = .N,
	int(sapp.Keycode.O) = .O,
	int(sapp.Keycode.P) = .P,
	int(sapp.Keycode.Q) = .Q,
	int(sapp.Keycode.R) = .R,
	int(sapp.Keycode.S) = .S,
	int(sapp.Keycode.T) = .T,
	int(sapp.Keycode.U) = .U,
	int(sapp.Keycode.V) = .V,
	int(sapp.Keycode.W) = .W,
	int(sapp.Keycode.X) = .X,
	int(sapp.Keycode.Y) = .Y,
	int(sapp.Keycode.Z) = .Z,
	int(sapp.Keycode.LEFT_BRACKET) = .Left_Bracket,
	int(sapp.Keycode.BACKSLASH) = .Backslash,
	int(sapp.Keycode.RIGHT_BRACKET) = .Right_Bracket,
	int(sapp.Keycode.GRAVE_ACCENT) = .Grave_Accent,
	int(sapp.Keycode.ESCAPE) = .Escape,
	int(sapp.Keycode.ENTER) = .Enter,
	int(sapp.Keycode.TAB) = .Tab,
	int(sapp.Keycode.BACKSPACE) = .Backspace,
	int(sapp.Keycode.INSERT) = .Insert,
	int(sapp.Keycode.DELETE) = .Delete,
	int(sapp.Keycode.RIGHT) = .Right,
	int(sapp.Keycode.LEFT) = .Left,
	int(sapp.Keycode.DOWN) = .Down,
	int(sapp.Keycode.UP) = .Up,
	int(sapp.Keycode.PAGE_UP) = .Page_Up,
	int(sapp.Keycode.PAGE_DOWN) = .Page_Down,
	int(sapp.Keycode.HOME) = .Home,
	int(sapp.Keycode.END) = .End,
	int(sapp.Keycode.CAPS_LOCK) = .Caps_Lock,
	int(sapp.Keycode.SCROLL_LOCK) = .Scroll_Lock,
	int(sapp.Keycode.NUM_LOCK) = .Num_Lock,
	int(sapp.Keycode.PRINT_SCREEN) = .Print_Screen,
	int(sapp.Keycode.PAUSE) = .Pause,
	int(sapp.Keycode.F1) = .F1,
	int(sapp.Keycode.F2) = .F2,
	int(sapp.Keycode.F3) = .F3,
	int(sapp.Keycode.F4) = .F4,
	int(sapp.Keycode.F5) = .F5,
	int(sapp.Keycode.F6) = .F6,
	int(sapp.Keycode.F7) = .F7,
	int(sapp.Keycode.F8) = .F8,
	int(sapp.Keycode.F9) = .F9,
	int(sapp.Keycode.F10) = .F10,
	int(sapp.Keycode.F11) = .F11,
	int(sapp.Keycode.F12) = .F12,
	int(sapp.Keycode.F13) = .F13,
	int(sapp.Keycode.F14) = .F14,
	int(sapp.Keycode.F15) = .F15,
	int(sapp.Keycode.F16) = .F16,
	int(sapp.Keycode.F17) = .F17,
	int(sapp.Keycode.F18) = .F18,
	int(sapp.Keycode.F19) = .F19,
	int(sapp.Keycode.F20) = .F20,
	int(sapp.Keycode.F21) = .F21,
	int(sapp.Keycode.F22) = .F22,
	int(sapp.Keycode.F23) = .F23,
	int(sapp.Keycode.F24) = .F24,
	int(sapp.Keycode.F25) = .F25,
	int(sapp.Keycode.KP_0) = .KP_0,
	int(sapp.Keycode.KP_1) = .KP_1,
	int(sapp.Keycode.KP_2) = .KP_2,
	int(sapp.Keycode.KP_3) = .KP_3,
	int(sapp.Keycode.KP_4) = .KP_4,
	int(sapp.Keycode.KP_5) = .KP_5,
	int(sapp.Keycode.KP_6) = .KP_6,
	int(sapp.Keycode.KP_7) = .KP_7,
	int(sapp.Keycode.KP_8) = .KP_8,
	int(sapp.Keycode.KP_9) = .KP_9,
	int(sapp.Keycode.KP_DECIMAL) = .KP_Decimal,
	int(sapp.Keycode.KP_DIVIDE) = .KP_Divide,
	int(sapp.Keycode.KP_MULTIPLY) = .KP_Multiply,
	int(sapp.Keycode.KP_SUBTRACT) = .KP_Subtract,
	int(sapp.Keycode.KP_ADD) = .KP_Add,
	int(sapp.Keycode.KP_ENTER) = .KP_Enter,
	int(sapp.Keycode.KP_EQUAL) = .KP_Equal,
	int(sapp.Keycode.LEFT_SHIFT) = .Left_Shift,
	int(sapp.Keycode.LEFT_CONTROL) = .Left_Control,
	int(sapp.Keycode.LEFT_ALT) = .Left_Alt,
	int(sapp.Keycode.LEFT_SUPER) = .Left_Super,
	int(sapp.Keycode.RIGHT_SHIFT) = .Right_Shift,
	int(sapp.Keycode.RIGHT_CONTROL) = .Right_Control,
	int(sapp.Keycode.RIGHT_ALT) = .Right_Alt,
	int(sapp.Keycode.RIGHT_SUPER) = .Right_Super,
	int(sapp.Keycode.MENU) = .Menu,
}

// sokol_modifiers translates the backend modifier mask (modifier keys
// only; mouse-button bits are ignored here).
sokol_modifiers :: proc(mask: u32) -> input.Modifiers {
	mods: input.Modifiers
	if mask & sapp.MODIFIER_SHIFT != 0 {
		mods += {.Shift}
	}
	if mask & sapp.MODIFIER_CTRL != 0 {
		mods += {.Ctrl}
	}
	if mask & sapp.MODIFIER_ALT != 0 {
		mods += {.Alt}
	}
	if mask & sapp.MODIFIER_SUPER != 0 {
		mods += {.Super}
	}
	return mods
}

// sokol_buttons extracts the held-button set from the backend
// modifier mask (sokol_app reports held mouse buttons there).
sokol_buttons :: proc(mask: u32) -> input.Mouse_Buttons {
	buttons: input.Mouse_Buttons
	if mask & sapp.MODIFIER_LMB != 0 {
		buttons += {.Left}
	}
	if mask & sapp.MODIFIER_RMB != 0 {
		buttons += {.Right}
	}
	if mask & sapp.MODIFIER_MMB != 0 {
		buttons += {.Middle}
	}
	return buttons
}

// sokol_button_to_input maps a backend mouse button; unrecognized
// values return ok=false and the event is dropped by the caller (the
// editor Mouse_Button type has no Invalid member — see core/input).
sokol_button_to_input :: proc(b: sapp.Mousebutton) -> (input.Mouse_Button, bool) {
	#partial switch b {
	case .LEFT:
		return .Left, true
	case .MIDDLE:
		return .Middle, true
	case .RIGHT:
		return .Right, true
	case:
	}
	return {}, false
}

// normalize_sapp_event translates one backend event into an editor
// input event (M01.04). ok=false means the event has no editor
// equivalent (non-input events, unrecognized buttons, invalid text).
// Pointer coordinates are converted from framebuffer pixels to
// logical units with core/coords, using the validated scale cached by
// window_metrics — DPI is applied exactly once, at this boundary.
normalize_sapp_event :: proc(ev: ^sapp.Event) -> (input.Event, bool) {
	scale := state.dpi.scale
	#partial switch ev.type {
	case .KEY_DOWN:
		return input.Key_Down {
			key = sokol_key_map[int(ev.key_code)],
			repeat = ev.key_repeat,
			modifiers = sokol_modifiers(ev.modifiers),
		}, true
	case .KEY_UP:
		return input.Key_Up {
			key = sokol_key_map[int(ev.key_code)],
			modifiers = sokol_modifiers(ev.modifiers),
		}, true
	case .CHAR:
		text, terr := input.normalize_text(ev.char_code)
		if !errs.ok(terr) {
			log.warnf("input: %v (event dropped)", errs.describe(terr))
			errs.destroy(&terr)
			return {}, false
		}
		return input.Text{text = text, modifiers = sokol_modifiers(ev.modifiers)}, true
	case .MOUSE_DOWN, .MOUSE_UP:
		button, b_ok := sokol_button_to_input(ev.mouse_button)
		if !b_ok {
			return {}, false
		}
		pos, perr := coords.to_logical_point(
			coords.Physical_Point{ev.mouse_x, ev.mouse_y},
			scale,
		)
		if !errs.ok(perr) {
			// state.dpi.scale is validated at the boundary; this is a
			// defensive path only.
			errs.destroy(&perr)
			return {}, false
		}
		mods := sokol_modifiers(ev.modifiers)
		if ev.type == .MOUSE_DOWN {
			return input.Pointer_Down{button = button, pos = pos, modifiers = mods}, true
		}
		return input.Pointer_Up{button = button, pos = pos, modifiers = mods}, true
	case .MOUSE_MOVE:
		pos, perr := coords.to_logical_point(
			coords.Physical_Point{ev.mouse_x, ev.mouse_y},
			scale,
		)
		if !errs.ok(perr) {
			errs.destroy(&perr)
			return {}, false
		}
		return input.Pointer_Move {
			pos = pos,
			buttons = sokol_buttons(ev.modifiers),
			modifiers = sokol_modifiers(ev.modifiers),
		}, true
	case .MOUSE_SCROLL:
		pos, perr := coords.to_logical_point(
			coords.Physical_Point{ev.mouse_x, ev.mouse_y},
			scale,
		)
		if !errs.ok(perr) {
			errs.destroy(&perr)
			return {}, false
		}
		return input.Scroll {
			pos = pos,
			dx = ev.scroll_x,
			dy = -ev.scroll_y, // Sokol is up-positive; normalized Scroll is down-positive.
			modifiers = sokol_modifiers(ev.modifiers),
		}, true
	}
	return {}, false
}

// log_input_event logs a normalized event for diagnostics. Pointer
// moves are the high-frequency event and are not logged, keeping the
// log bounded; the headless input smoke greps the remaining lines.
log_input_event :: proc(e: input.Event) {
	#partial switch _ in e {
	case input.Pointer_Move:
		return
	case:
	}
	log.debugf("input: %s", input.describe(e))
}

// Test hook used by the headless smoke test; unset in normal use.
autoquit_frames_from_env :: proc() -> i64 {
	value, found := os.lookup_env("HAMMER_AUTOQUIT_FRAMES", context.temp_allocator)
	if !found {
		return 0
	}
	frames, ok := strconv.parse_i64(value)
	if !ok || frames <= 0 {
		return 0
	}
	return min(frames, 100_000)
}

test_dpi_scales_from_env :: proc() -> int {
	value, found := os.lookup_env("HAMMER_TEST_DPI_SCALES", context.temp_allocator)
	if !found || value == "" {
		return 0
	}
	if len(value) > 128 {
		log.warn("dpi test sequence is too long; ignoring it")
		return 0
	}
	parts := strings.split(value, ",", context.temp_allocator)
	if len(parts) == 0 || len(parts) > MAX_TEST_DPI_SCALES {
		log.warnf("dpi test sequence accepts 1..%d values; ignoring it", MAX_TEST_DPI_SCALES)
		return 0
	}
	for part, index in parts {
		scale, ok := strconv.parse_f32(strings.trim_space(part))
		_, err := coords.points_to_physical_px(12, scale)
		valid := errs.ok(err)
		errs.destroy(&err)
		if !ok || !valid {
			log.warnf("dpi test sequence contains invalid scale %q; ignoring it", part)
			return 0
		}
		state.test_dpi_scales[index] = scale
	}
	return len(parts)
}

// probe_frame_from_env reads HAMMER_RENDER_PROBE: the frame at which
// the render probe fires. A bare non-empty value means frame 5; a
// number selects the frame (useful to probe after a resize).
probe_frame_from_env :: proc() -> i64 {
	value, found := os.lookup_env("HAMMER_RENDER_PROBE", context.temp_allocator)
	if !found || value == "" || value == "0" || value == "false" {
		return 0
	}
	frames, ok := strconv.parse_i64(value)
	if !ok || frames <= 0 {
		return 5
	}
	return min(frames, 100_000)
}

// env_flag reports whether a boolean test hook is set ("1", "true",
// anything non-empty except "0"/"false").
env_flag :: proc(name: string) -> bool {
	value, found := os.lookup_env(name, context.temp_allocator)
	if !found {
		return false
	}
	return value != "" && value != "0" && value != "false"
}

when ODIN_DEBUG {
	// report_leaks prints exit-time allocation statistics to stderr. It runs
	// after logging shutdown and arena teardown using runtime.default_context().
	report_leaks :: proc(t: ^mem.Tracking_Allocator) {
		if len(t.allocation_map) > 0 {
			fmt.eprintf("=== %v allocations not freed: ===\n", len(t.allocation_map))
			for _, entry in t.allocation_map {
				fmt.eprintf("- %v bytes @ %v\n", entry.size, entry.location)
			}
		}
		if len(t.bad_free_array) > 0 {
			fmt.eprintf("=== %v incorrect frees: ===\n", len(t.bad_free_array))
			for entry in t.bad_free_array {
				fmt.eprintf("- %p @ %v\n", entry.memory, entry.location)
			}
		}
	}
}

main :: proc() {
	when ODIN_DEBUG {
		mem.tracking_allocator_init(&track, runtime.default_allocator(), runtime.default_allocator())
		track_ready = true
		defer {
			context = runtime.default_context()
			track_ready = false
			mem.tracking_allocator_destroy(&track)
		}
		defer {
			context = runtime.default_context()
			report_leaks(&track)
		}
	}
	if !init_arenas() {
		os.exit(1)
	}
	// Defers execute in reverse declaration order (LIFO): app_destroy,
	// logging.shutdown (the last log call precedes it), then a single
	// free_all of the permanent arena (releasing every program-lifetime
	// allocation at once), then the arena reservations themselves —
	// every arena is free_all'ed and destroyed (AGENTS.md §10.5).
	defer mem_virtual.arena_destroy(&temp)
	defer mem_virtual.arena_free_all(&temp)
	defer mem_virtual.arena_destroy(&perm)
	defer mem_virtual.arena_free_all(&perm)
	defer logging.shutdown()
	defer lifecycle.app_destroy(&app)

	context = app_context()

	if init_err := setup_logging(); !errs.ok(init_err) {
		// Console logging is already live; the file sink is off.
		log.warnf("logging: %v (continuing console-only)", errs.describe(init_err))
		errs.destroy(&init_err)
	}

	state.autoquit_frames = autoquit_frames_from_env()
	state.test_panic = env_flag("HAMMER_TEST_PANIC")
	state.probe_frame = probe_frame_from_env()
	state.test_dpi_count = test_dpi_scales_from_env()
	cfg = generated.resolved
	state.dpi.scale = 1.0 // replaced by window_metrics before any input event
	state.dpi.points = cfg.Font_Size_Points

	log.infof("hammer starting (pid=%d, os=%v, arch=%v)", os.get_pid(), ODIN_OS, ODIN_ARCH)

	setup_services()
	lifecycle.app_enter_initializing(&app)

	sapp.run(
		{
			init_cb = init,
			frame_cb = frame,
			cleanup_cb = cleanup,
			event_cb = event,
			width = 800,
			height = 600,
			window_title = "Hammer",
			icon = {sokol_default = true},
			logger = {func = slog.func},
		},
	)

	finalize_lifecycle()
}
