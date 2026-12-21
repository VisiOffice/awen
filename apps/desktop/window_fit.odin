package main

import sdl "vendor:sdl3"

// The opening window must fit on the screen. Dagda (v0.21.2+) opens it at
// DEFAULT_WIN_W x DEFAULT_WIN_H logical points times the display scale, so at
// 150% on a 1920x1080 screen 1280x820 becomes 1920x1230 pixels: taller than the
// screen, and Windows puts the title bar above its top edge. Shrink the
// default size to the primary display's usable area (without the taskbar or
// dock), leaving room for the title bar and the window frame.

// Room left around the client area, in logical points: title bar plus a margin.
WINDOW_FIT_MARGIN_W :: f32(48)
WINDOW_FIT_MARGIN_H :: f32(72)

// Never shrink below this, even on a very small screen.
WINDOW_FIT_MIN_W :: f32(720)
WINDOW_FIT_MIN_H :: f32(480)

// fit_window_size_logical returns want, shrunk to fit usable (both in logical
// points). A usable size of zero means unknown and leaves want unchanged.
fit_window_size_logical :: proc(want_w, want_h, usable_w, usable_h: f32) -> (w, h: f32) {
	w, h = want_w, want_h
	if usable_w > 0 {
		w = min(w, max(usable_w - WINDOW_FIT_MARGIN_W, WINDOW_FIT_MIN_W))
	}
	if usable_h > 0 {
		h = min(h, max(usable_h - WINDOW_FIT_MARGIN_H, WINDOW_FIT_MIN_H))
	}
	return
}

// primary_usable_size_logical is the primary display's usable area in logical
// points, or 0, 0 if it can't be read.
primary_usable_size_logical :: proc() -> (w, h: f32) {
	if !sdl.InitSubSystem({.VIDEO}) {
		return 0, 0
	}
	defer sdl.QuitSubSystem({.VIDEO})

	disp := sdl.GetPrimaryDisplay()
	if disp == 0 {
		return 0, 0
	}
	rect: sdl.Rect
	if !sdl.GetDisplayUsableBounds(disp, &rect) || rect.w <= 0 || rect.h <= 0 {
		return 0, 0
	}
	w, h = f32(rect.w), f32(rect.h)
	when ODIN_OS == .Windows {
		// Windows reports desktop pixels; Dagda sizes windows in logical
		// points (the same conversion as Dagda's display_query_live_one).
		scale := sdl.GetDisplayContentScale(disp)
		if scale > 0 && scale != 1 {
			w, h = w / scale, h / scale
		}
	}
	return
}

// initial_window_size is the size Awen asks Dagda for when it opens.
initial_window_size :: proc() -> (w, h: i32) {
	uw, uh := primary_usable_size_logical()
	fw, fh := fit_window_size_logical(DEFAULT_WIN_W, DEFAULT_WIN_H, uw, uh)
	return i32(fw), i32(fh)
}
