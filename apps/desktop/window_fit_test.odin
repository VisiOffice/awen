package main

import "core:testing"

@(test)
test_window_fit_keeps_default_on_large_screen :: proc(t: ^testing.T) {
	// 2560x1400 usable at 100%.
	w, h := fit_window_size_logical(DEFAULT_WIN_W, DEFAULT_WIN_H, 2560, 1400)
	testing.expect_value(t, w, DEFAULT_WIN_W)
	testing.expect_value(t, h, DEFAULT_WIN_H)
}

@(test)
test_window_fit_shrinks_at_150_percent :: proc(t: ^testing.T) {
	// 1920x1032 usable pixels at 150% = 1280x688 logical points.
	w, h := fit_window_size_logical(DEFAULT_WIN_W, DEFAULT_WIN_H, 1280, 688)
	testing.expect_value(t, w, f32(1280) - WINDOW_FIT_MARGIN_W)
	testing.expect_value(t, h, f32(688) - WINDOW_FIT_MARGIN_H)
}

@(test)
test_window_fit_respects_minimum :: proc(t: ^testing.T) {
	w, h := fit_window_size_logical(DEFAULT_WIN_W, DEFAULT_WIN_H, 600, 400)
	testing.expect_value(t, w, WINDOW_FIT_MIN_W)
	testing.expect_value(t, h, WINDOW_FIT_MIN_H)
}

@(test)
test_window_fit_unknown_screen_keeps_default :: proc(t: ^testing.T) {
	w, h := fit_window_size_logical(DEFAULT_WIN_W, DEFAULT_WIN_H, 0, 0)
	testing.expect_value(t, w, DEFAULT_WIN_W)
	testing.expect_value(t, h, DEFAULT_WIN_H)
}
