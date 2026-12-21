package main

// External conversation threads & internal notes (#114)
//
// Reserved Object_Id range (STRICT): 8_400 .. 8_599
//   - Timeline root external status badge pills + external link buttons
//   - Thread panel root status badge + sticky external banner
//   - Thread composer segmented Reply / Internal note toggle
//   - Distinct internal note reply styling (amber tint + left accent stripe + badge)

import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:protocol"

ID_EXT_BADGE_BG_BASE    :: dagda.Object_Id(8_400) // 8_400 .. 8_447 (MAX_VISIBLE_MSGS = 48)
ID_EXT_BADGE_TXT_BASE   :: dagda.Object_Id(8_450) // 8_450 .. 8_497
ID_EXT_BADGE_LINK_BASE  :: dagda.Object_Id(8_500) // 8_500 .. 8_547

ID_EXT_ROOT_BADGE_BG    :: dagda.Object_Id(8_550)
ID_EXT_ROOT_BADGE_TXT   :: dagda.Object_Id(8_551)
ID_EXT_ROOT_LINK_BTN    :: dagda.Object_Id(8_552)

ID_EXT_BANNER_BG        :: dagda.Object_Id(8_555)
ID_EXT_BANNER_TXT       :: dagda.Object_Id(8_556)
ID_EXT_BANNER_LINK_BTN  :: dagda.Object_Id(8_557)

ID_EXT_MODE_SEG_BG      :: dagda.Object_Id(8_560)
ID_EXT_MODE_REPLY_BTN   :: dagda.Object_Id(8_561)
ID_EXT_MODE_NOTE_BTN    :: dagda.Object_Id(8_562)
ID_EXT_MODE_HINT_LBL    :: dagda.Object_Id(8_563)

ID_EXT_NOTE_STRIPE_BASE :: dagda.Object_Id(8_570) // 8_570 .. 8_599

EXT_BANNER_H   :: f32(34)
EXT_MODE_ROW_H :: f32(32)

External_Threads_UI_State :: struct {
	thread_internal_mode: bool,
	last_thread_root_buf: [128]u8,
	last_thread_root_id:  string,
	root_badge_buf:       [128]u8,
	banner_buf:           [192]u8,
	root_url_buf:         [512]u8,
	root_url:             string,
	row_badge_bufs:       [MAX_VISIBLE_MSGS][128]u8,
	row_url_bufs:         [MAX_VISIBLE_MSGS][512]u8,
	row_urls:             [MAX_VISIBLE_MSGS]string,
}

is_safe_external_url :: proc(url: string) -> bool {
	u := strings.trim_space(url)
	if len(u) < 9 {
		return false
	}
	lower := strings.to_lower(u, context.temp_allocator)
	if !strings.has_prefix(lower, "http://") && !strings.has_prefix(lower, "https://") {
		return false
	}
	for i := 0; i < len(u); i += 1 {
		if u[i] <= 0x20 || u[i] == 0x7f {
			return false
		}
	}
	return true
}

format_external_state_label :: proc(state: string) -> string {
	switch state {
	case "waiting":
		return "Waiting"
	case "active":
		return "Active"
	case "resolved":
		return "Resolved"
	}
	return state
}

@(private = "file")
ext_copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	if n > 0 {
		copy(dst[:n], src[:n])
	}
	return string(dst[:n])
}

external_state_colors :: proc(t: Awen_Theme, state: string) -> (bg, border, fg: dagda.Color) {
	switch state {
	case "waiting":
		return {245, 158, 11, 32}, {245, 158, 11, 110}, {245, 158, 11, 255} if t.is_dark else {180, 83, 9, 255}
	case "active":
		return {34, 197, 94, 30}, {34, 197, 94, 105}, {74, 222, 128, 255} if t.is_dark else {21, 128, 61, 255}
	case "resolved":
		return {148, 163, 184, 26}, {148, 163, 184, 90}, t.text_muted
	}
	return t.bg_card, t.border, t.text_secondary
}

internal_note_colors :: proc(t: Awen_Theme) -> (bg, border, stripe, fg: dagda.Color) {
	if t.is_dark {
		return {245, 158, 11, 26}, {245, 158, 11, 96}, {245, 158, 11, 210}, {251, 191, 36, 255}
	}
	return {245, 158, 11, 28}, {217, 119, 6, 96}, {217, 119, 6, 210}, {180, 83, 9, 255}
}

is_external_thread_keep_focus_id :: proc(id: dagda.Object_Id) -> bool {
	return id == ID_EXT_MODE_REPLY_BTN || id == ID_EXT_MODE_NOTE_BTN
}

// Resets thread_internal_mode whenever the user switches to a different thread root.
sync_external_thread_root_state :: proc(app: ^Desktop_App, root_id: string) {
	if root_id != app.ext_ui.last_thread_root_id {
		app.ext_ui.last_thread_root_id = ext_copy_into(app.ext_ui.last_thread_root_buf[:], root_id)
		app.ext_ui.thread_internal_mode = false
	}
}

// Looks up external_thread metadata on the currently open thread root (acquires client_state.mu).
active_thread_external_meta :: proc(app: ^Desktop_App) -> (ext: protocol.External_Thread, is_ext: bool) {
	sync.mutex_lock(&app.client_state.mu)
	defer sync.mutex_unlock(&app.client_state.mu)
	return active_thread_external_meta_locked(app)
}

active_thread_external_meta_locked :: proc(app: ^Desktop_App) -> (ext: protocol.External_Thread, is_ext: bool) {
	cid := app.client_state.active_channel_id
	root_id := app.client_state.active_thread_root_id
	if cid == "" || root_id == "" {
		return {}, false
	}
	if msgs, ok := app.client_state.messages_by_channel[cid]; ok {
		for m in msgs {
			if m.id == root_id {
				if e, has := m.external_thread.?; has {
					return e, true
				}
				return {}, false
			}
		}
	}
	return {}, false
}

resolve_thread_internal_send :: proc(
	raw_text: string,
	is_ext: bool,
	internal_mode: bool,
) -> (
	clean_body: string,
	send_internal: bool,
) {
	trimmed := strings.trim_space(raw_text)
	if !is_ext {
		return trimmed, false
	}
	if internal_mode {
		return trimmed, true
	}
	if strings.has_prefix(trimmed, "//") {
		stripped := strings.trim_left_space(trimmed[2:])
		return stripped, true
	}
	return trimmed, false
}

// Handles clicks on external thread mode toggle buttons and external URL links.
handle_external_thread_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	if id == ID_EXT_MODE_REPLY_BTN {
		app.ext_ui.thread_internal_mode = false
		return true
	}
	if id == ID_EXT_MODE_NOTE_BTN {
		app.ext_ui.thread_internal_mode = true
		app.thread_broadcast = false
		return true
	}
	if id == ID_EXT_ROOT_LINK_BTN || id == ID_EXT_BANNER_LINK_BTN {
		if is_safe_external_url(app.ext_ui.root_url) {
			_ = open_external_url(app.ext_ui.root_url)
		}
		return true
	}
	if id >= ID_EXT_BADGE_LINK_BASE && id < ID_EXT_BADGE_LINK_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS) {
		idx := int(id - ID_EXT_BADGE_LINK_BASE)
		if idx >= 0 && idx < MAX_VISIBLE_MSGS && is_safe_external_url(app.ext_ui.row_urls[idx]) {
			_ = open_external_url(app.ext_ui.row_urls[idx])
		}
		return true
	}
	return false
}

// Emits a compact external status badge pill (+ optional external link) on a timeline message row.
build_timeline_external_badge :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	child_n: ^int,
	vis_idx: int,
	ext: protocol.External_Thread,
	badge_x, badge_y, max_right: f32,
) {
	if vis_idx < 0 || vis_idx >= MAX_VISIBLE_MSGS {
		return
	}
	t := app.theme
	bg, border, fg := external_state_colors(t, ext.state)
	st_lbl := format_external_state_label(ext.state)
	badge_txt := fmt.bprintf(app.ext_ui.row_badge_bufs[vis_idx][:], "● %s · %s", st_lbl, truncate_preview(ext.label, 20, context.temp_allocator))
	has_link := is_safe_external_url(ext.url)
	link_w: f32 = 22 if has_link else 0
	text_w := math.ceil(sdlhost.measure_text(badge_txt, 10).width) + 14
	avail := max_right - badge_x - link_w - 4
	if avail < 56 {
		return
	}
	pill_w := min(text_w, avail)
	bg_id := ID_EXT_BADGE_BG_BASE + dagda.Object_Id(vis_idx)
	txt_id := ID_EXT_BADGE_TXT_BASE + dagda.Object_Id(vis_idx)
	add_rect(app, c, bg_id, "message.ext_badge_bg", {badge_x, badge_y, pill_w, 17}, bg, border, 1, 8)
	append_scroll_child(app, child_n, bg_id)
	add_label(app, c, txt_id, "message.ext_badge", badge_txt, {badge_x + 6, badge_y - 1, pill_w - 12, 18}, {
		box = .None, color = fg, font_size = 10, align = .Left, valign = .Middle, inset = 0,
	})
	append_scroll_child(app, child_n, txt_id)

	if has_link {
		app.ext_ui.row_urls[vis_idx] = ext_copy_into(app.ext_ui.row_url_bufs[vis_idx][:], strings.trim_space(ext.url))
		link_id := ID_EXT_BADGE_LINK_BASE + dagda.Object_Id(vis_idx)
		add_button(app, c, link_id, "message.ext_link", "↗", {badge_x + pill_w + 4, badge_y, 20, 17}, {
			fill = bg, hover = border, border = border, text = fg, corner_radius = 8, font_size = 10, align = .Center,
		})
		append_scroll_child(app, child_n, link_id)
	} else {
		app.ext_ui.row_urls[vis_idx] = ""
	}
}

// Emits the status badge (+ optional link) inside the Thread panel root card.
build_thread_root_external_badge :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	ext: protocol.External_Thread,
	x, y, max_w: f32,
) {
	t := app.theme
	bg, border, fg := external_state_colors(t, ext.state)
	st_lbl := format_external_state_label(ext.state)
	badge_txt := fmt.bprintf(app.ext_ui.root_badge_buf[:], "● %s · %s", st_lbl, truncate_preview(ext.label, 24, context.temp_allocator))
	has_link := is_safe_external_url(ext.url)
	link_w: f32 = 54 if has_link else 0
	pill_w := min(math.ceil(sdlhost.measure_text(badge_txt, 11).width) + 16, max(max_w - link_w - 6, 80))

	add_rect(app, c, ID_EXT_ROOT_BADGE_BG, "thread.ext_badge_bg", {x, y, pill_w, 20}, bg, border, 1, 9)
	add_label(app, c, ID_EXT_ROOT_BADGE_TXT, "thread.ext_badge", badge_txt, {x + 7, y, pill_w - 14, 20}, {
		box = .None, color = fg, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	if has_link {
		app.ext_ui.root_url = ext_copy_into(app.ext_ui.root_url_buf[:], strings.trim_space(ext.url))
		add_button(app, c, ID_EXT_ROOT_LINK_BTN, "thread.ext_link", "Open ↗", {x + pill_w + 6, y, 50, 20}, {
			fill = bg, hover = border, border = border, text = fg, corner_radius = 9, font_size = 10, align = .Center,
		})
	} else {
		app.ext_ui.root_url = ""
	}
}

// Emits the sticky subtle banner directly above the Thread composer in external threads.
build_thread_external_banner :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	ext: protocol.External_Thread,
	internal_mode: bool,
	panel_x, banner_y, panel_w: f32,
) {
	t := app.theme
	bx := panel_x + THREAD_COMP_MARGIN_X
	bw := max(panel_w - THREAD_COMP_MARGIN_X * 2, 180)
	bh := EXT_BANNER_H - 6

	bg, border, fg: dagda.Color
	banner_txt: string
	has_link := !internal_mode && is_safe_external_url(ext.url)
	if internal_mode {
		bg, border, _, fg = internal_note_colors(t)
		banner_txt = fmt.bprintf(app.ext_ui.banner_buf[:], "🔒 Internal note — not sent to visitor")
	} else if ext.state == "resolved" {
		bg, border, fg = external_state_colors(t, "resolved")
		banner_txt = fmt.bprintf(app.ext_ui.banner_buf[:], "Resolved %s — replying reopens & sends externally", truncate_preview(ext.label, 18, context.temp_allocator))
	} else {
		bg = {56, 189, 248, 22} if t.is_dark else {14, 165, 233, 22}
		border = {56, 189, 248, 80} if t.is_dark else {14, 165, 233, 80}
		fg = t.text_secondary
		banner_txt = fmt.bprintf(app.ext_ui.banner_buf[:], "External %s — replies are sent to visitor", truncate_preview(ext.label, 20, context.temp_allocator))
	}

	link_w: f32 = 48 if has_link else 0
	add_rect(app, c, ID_EXT_BANNER_BG, "thread.ext_banner_bg", {bx, banner_y, bw, bh}, bg, border, 1, 7)
	add_label(app, c, ID_EXT_BANNER_TXT, "thread.ext_banner", banner_txt, {bx + 8, banner_y, max(bw - 16 - link_w, 60), bh}, {
		box = .None, color = fg, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	if has_link {
		app.ext_ui.root_url = ext_copy_into(app.ext_ui.root_url_buf[:], strings.trim_space(ext.url))
		add_button(app, c, ID_EXT_BANNER_LINK_BTN, "thread.ext_banner_link", "Open ↗", {bx + bw - link_w - 4, banner_y + 4, link_w, bh - 8}, {
			fill = {0, 0, 0, 0}, hover = border, border = {0, 0, 0, 0}, text = t.accent_hover if t.is_dark else t.accent, corner_radius = 5, font_size = 10, align = .Center,
		})
	}
}

// Emits the segmented Reply / Internal note toggle inside the Thread composer card.
build_thread_composer_mode_toggle :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	internal_mode: bool,
	card_x, row_y, card_w: f32,
) {
	t := app.theme
	seg_x := card_x + 8
	seg_y := row_y + 5
	seg_h: f32 = 22
	reply_w: f32 = 54
	note_w: f32 = 100
	seg_w := reply_w + note_w + 6

	seg_bg := dagda.Color{148, 163, 184, 24} if t.is_dark else dagda.Color{15, 23, 42, 14}
	add_rect(app, c, ID_EXT_MODE_SEG_BG, "thread.mode_seg_bg", {seg_x, seg_y, seg_w, seg_h}, seg_bg, radius = 6)

	note_bg, note_border, _, note_fg := internal_note_colors(t)
	clear_col := dagda.Color{0, 0, 0, 0}
	hover_col := dagda.Color{255, 255, 255, 16} if t.is_dark else dagda.Color{15, 23, 42, 12}

	add_button(app, c, ID_EXT_MODE_REPLY_BTN, "thread.mode_reply", "Reply", {seg_x + 2, seg_y + 2, reply_w, seg_h - 4}, {
		fill          = t.bg_card if !internal_mode else clear_col,
		hover         = t.bg_card if !internal_mode else hover_col,
		border        = t.border if !internal_mode else clear_col,
		text          = t.text_primary if !internal_mode else t.text_muted,
		corner_radius = 5,
		font_size     = 11,
		align         = .Center,
	})
	add_button(app, c, ID_EXT_MODE_NOTE_BTN, "thread.mode_note", "🔒 Internal note", {seg_x + 4 + reply_w, seg_y + 2, note_w, seg_h - 4}, {
		fill          = note_bg if internal_mode else clear_col,
		hover         = note_bg if internal_mode else hover_col,
		border        = note_border if internal_mode else clear_col,
		text          = note_fg if internal_mode else t.text_muted,
		corner_radius = 5,
		font_size     = 11,
		align         = .Center,
	})

	hint_x := seg_x + seg_w + 8
	hint_w := (card_x + card_w - 8) - hint_x
	if !internal_mode && hint_w >= 58 {
		add_label(app, c, ID_EXT_MODE_HINT_LBL, "thread.mode_hint", "// for note", {hint_x, seg_y, hint_w, seg_h}, {
			box = .None, color = t.text_muted, font_size = 10, align = .Right, valign = .Middle, inset = 0,
		})
	}
}
