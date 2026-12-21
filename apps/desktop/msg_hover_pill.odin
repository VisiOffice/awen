package main

import "core:fmt"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

// Hover Pill, Anchored More (⋮) Menu & User Profile Hover Card
// Reserved Object_Id range: 4_000 .. 4_199 (strictly owned by this file).

// Floating Hover Action Pill IDs (4_000 .. 4_015).
ID_MSG_PILL_BG          :: dagda.Object_Id(4_000)
ID_MSG_PILL_REACT_BTN   :: dagda.Object_Id(4_001)
ID_MSG_PILL_REACT_ICON  :: dagda.Object_Id(4_002)
ID_MSG_PILL_THREAD_BTN  :: dagda.Object_Id(4_003)
ID_MSG_PILL_THREAD_ICON :: dagda.Object_Id(4_004)
ID_MSG_PILL_FWD_BTN     :: dagda.Object_Id(4_005)
ID_MSG_PILL_FWD_ICON    :: dagda.Object_Id(4_006)
ID_MSG_PILL_SAVE_BTN    :: dagda.Object_Id(4_007)
ID_MSG_PILL_SAVE_ICON   :: dagda.Object_Id(4_008)
ID_MSG_PILL_MORE_BTN    :: dagda.Object_Id(4_009)
ID_MSG_PILL_MORE_ICON   :: dagda.Object_Id(4_010)

// Anchored More (⋮) Menu Popover IDs (4_020 .. 4_035, uses app.popovers[4]).
ID_MSG_MORE_POP         :: dagda.Object_Id(4_020)
ID_MSG_MORE_EDIT        :: dagda.Object_Id(4_021)
ID_MSG_MORE_PIN         :: dagda.Object_Id(4_022)
ID_MSG_MORE_LINK        :: dagda.Object_Id(4_023)
ID_MSG_MORE_DIVIDER     :: dagda.Object_Id(4_024)
ID_MSG_MORE_DELETE      :: dagda.Object_Id(4_025)

// Anchored User Profile Hover Card Popover IDs (4_040 .. 4_060, shares app.popovers[4]).
ID_PROFILE_CARD_POP      :: dagda.Object_Id(4_040)
ID_PROFILE_CARD_AV_BG    :: dagda.Object_Id(4_041)
ID_PROFILE_CARD_AV_TXT   :: dagda.Object_Id(4_042)
ID_PROFILE_CARD_NAME     :: dagda.Object_Id(4_043)
ID_PROFILE_CARD_HANDLE   :: dagda.Object_Id(4_044)
ID_PROFILE_CARD_PRES_DOT :: dagda.Object_Id(4_045)
ID_PROFILE_CARD_PRES_LBL :: dagda.Object_Id(4_046)
ID_PROFILE_CARD_DIV      :: dagda.Object_Id(4_047)
ID_PROFILE_CARD_STATUS   :: dagda.Object_Id(4_048)
ID_PROFILE_CARD_MSG_BTN  :: dagda.Object_Id(4_049)
ID_PROFILE_CARD_COPY_BTN :: dagda.Object_Id(4_050)

// Per-visible-row hit-testable author avatar & name link IDs (4_100 .. 4_197).
ID_MSG_HOVER_AVATAR_BASE :: dagda.Object_Id(4_100) // 4_100 .. 4_147 (MAX_VISIBLE_MSGS = 48)
ID_MSG_HOVER_AUTHOR_BASE :: dagda.Object_Id(4_150) // 4_150 .. 4_197 (MAX_VISIBLE_MSGS = 48)

MSG_PILL_BTN_SZ :: f32(28)
MSG_PILL_GAP    :: f32(2)
MSG_PILL_PAD_X  :: f32(4)
MSG_PILL_PAD_Y  :: f32(3)
MSG_PILL_W      :: f32(MSG_PILL_PAD_X * 2 + MSG_PILL_BTN_SZ * 5 + MSG_PILL_GAP * 4) // 156pt
MSG_PILL_H      :: f32(MSG_PILL_PAD_Y * 2 + MSG_PILL_BTN_SZ)                        // 34pt
PROFILE_CARD_W  :: f32(272)

// Mutually exclusive popover mode sharing app.popovers[4].
Msg_Popover_Mode :: enum {
	None,
	More_Menu,
	Profile_Card,
}

Msg_Hover_Pill_State :: struct {
	// Target message for the currently open More menu or Profile card.
	popover_msg_id:       string,
	popover_msg_buf:      [128]u8,
	popover_ch_id:        string,
	popover_ch_buf:       [128]u8,

	// More menu backing slices & formatted label buffer.
	more_content:         [5]dagda.Object_Id,
	more_items:           [4]dagda.Object_Id,
	more_pin_lbl_buf:     [32]u8,

	// User Profile Hover Card state & backing buffers.
	profile_actor_id:     string,
	profile_actor_buf:    [128]u8,
	profile_handle:       string,
	profile_handle_buf:   [64]u8,
	profile_author_fb:    string,
	profile_author_fb_buf:[96]u8,
	profile_anchor_id:    dagda.Object_Id,
	profile_anchor_rect:  dagda.Rect, // canvas-space rect of author+avatar cluster for gap bridging
	profile_pinned_click: bool,
	profile_content:      [14]dagda.Object_Id,
	profile_init_buf:     [4]u8,
	profile_name_buf:     [96]u8,
	profile_name_span:    [1]dagda.Text_Style_Span,
	profile_handle_lbl:   [72]u8,
	profile_pres_buf:     [32]u8,
	profile_status_buf:   [140]u8,

	// Snapshot of the message currently displaying the floating hover pill.
	pill_visible:         bool,
	pill_msg_id:          string,
	pill_msg_buf:         [128]u8,
	pill_ch_id:           string,
	pill_ch_buf:          [128]u8,
	pill_is_own:          bool,
	pill_is_pinned:       bool,
	pill_is_saved:        bool,

	// Per-visible-row hover lookup table (refreshed on each build_canvas).
	vis_count:            int,
	vis_row_ids:          [MAX_VISIBLE_MSGS]dagda.Object_Id,
	vis_msg_ids:          [MAX_VISIBLE_MSGS]string,
	vis_msg_bufs:         [MAX_VISIBLE_MSGS][128]u8,
	vis_ch_ids:           [MAX_VISIBLE_MSGS]string,
	vis_ch_bufs:          [MAX_VISIBLE_MSGS][128]u8,
	vis_author_ids:       [MAX_VISIBLE_MSGS]string,
	vis_author_bufs:      [MAX_VISIBLE_MSGS][128]u8,
	vis_author_names:     [MAX_VISIBLE_MSGS]string,
	vis_author_name_bufs: [MAX_VISIBLE_MSGS][96]u8,
	vis_author_el_ids:    [MAX_VISIBLE_MSGS]dagda.Object_Id,
	vis_avatar_el_ids:    [MAX_VISIBLE_MSGS]dagda.Object_Id,
	vis_dot_el_ids:       [MAX_VISIBLE_MSGS]dagda.Object_Id,
	vis_anchor_rects:     [MAX_VISIBLE_MSGS]dagda.Rect,
}

@(private = "file")
mhp_copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	if n > 0 {
		copy(dst[:n], src[:n])
	}
	return string(dst[:n])
}

close_msg_popovers :: proc(app: ^Desktop_App) {
	app.msg_more_menu_open = false
	app.msg_popover_mode = .None
	app.msg_pill.popover_msg_id = ""
	app.msg_pill.popover_ch_id = ""
	app.msg_pill.profile_actor_id = ""
	app.msg_pill.profile_handle = ""
	app.msg_pill.profile_author_fb = ""
	app.msg_pill.profile_anchor_id = 0
	app.msg_pill.profile_anchor_rect = {}
	app.msg_pill.profile_pinned_click = false
}

reset_msg_hover_state :: proc(app: ^Desktop_App) {
	app.hovered_msg_id = ""
	app.polish.focused_msg_id = ""
	app.polish.focused_el_id = 0
	app.msg_pill.pill_visible = false
	app.msg_pill.pill_msg_id = ""
	app.msg_pill.pill_ch_id = ""
	app.msg_pill.vis_count = 0
	close_msg_popovers(app)
}

// Returns the message ID that should currently show the row highlight & floating action pill.
// Locks onto the owning message while Emoji Picker, More (⋮) menu, or Profile Card is open.
active_pill_msg_id :: proc(app: ^Desktop_App) -> string {
	if app.emoji_picker_open && app.emoji_picker_msg_id != "" {
		return app.emoji_picker_msg_id
	}
	if app.msg_more_menu_open && app.msg_popover_mode == .More_Menu && app.msg_pill.popover_msg_id != "" {
		return app.msg_pill.popover_msg_id
	}
	if app.msg_popover_mode == .Profile_Card && app.msg_pill.popover_msg_id != "" {
		return app.msg_pill.popover_msg_id
	}
	return app.hovered_msg_id
}

// Computes the full-width message row background fill (pinned keeps its warm tint).
msg_row_hover_bg :: proc(t: Awen_Theme, is_pinned, is_hovered: bool) -> dagda.Color {
	if is_pinned {
		return t.is_dark ? dagda.Color{27, 29, 39, 255} : dagda.Color{254, 252, 243, 255}
	}
	if is_hovered {
		return t.is_dark ? dagda.Color{25, 29, 38, 255} : dagda.Color{244, 246, 251, 255}
	}
	return t.bg_main
}

is_msg_pill_element :: proc(id: dagda.Object_Id) -> bool {
	return id >= ID_MSG_PILL_BG && id <= ID_MSG_PILL_MORE_ICON
}

is_msg_more_element :: proc(id: dagda.Object_Id) -> bool {
	return id >= ID_MSG_MORE_POP && id <= ID_MSG_MORE_DELETE
}

is_profile_card_element :: proc(id: dagda.Object_Id) -> bool {
	return (id >= ID_PROFILE_CARD_POP && id <= ID_PROFILE_CARD_COPY_BTN) ||
		(id >= ID_PROFILE_CARD_META_1 && id <= ID_PROFILE_CARD_VIEW_BTN)
}

is_emoji_picker_element :: proc(id: dagda.Object_Id) -> bool {
	if id == ID_EMOJI_POP || id == ID_EMOJI_HEADER {
		return true
	}
	if id >= ID_EMOJI_ITEM_BASE && id < ID_EMOJI_ITEM_BASE + dagda.Object_Id(EMOJI_PICKER_COUNT) {
		return true
	}
	if id >= ID_CEMOJI_RX_BASE && id < ID_CEMOJI_RX_BASE + dagda.Object_Id(MAX_PICKER_CUSTOM_EMOJI) {
		return true
	}
	return false
}

// Records visible timeline row i's element IDs and canvas-space author cluster rect for O(1) hover lookup.
record_visible_msg_hover_slot :: proc(
	app: ^Desktop_App,
	slot: int,
	row_id: dagda.Object_Id,
	item: Timeline_Item,
	author_el_id, avatar_el_id, dot_el_id: dagda.Object_Id,
	anchor_canvas_rect: dagda.Rect,
) {
	if slot < 0 || slot >= MAX_VISIBLE_MSGS {
		return
	}
	mp := &app.msg_pill
	mp.vis_row_ids[slot] = row_id
	mp.vis_msg_ids[slot] = mhp_copy_into(mp.vis_msg_bufs[slot][:], item.msg.id)
	mp.vis_ch_ids[slot] = mhp_copy_into(mp.vis_ch_bufs[slot][:], item.msg.channel_id)
	mp.vis_author_ids[slot] = mhp_copy_into(mp.vis_author_bufs[slot][:], item.msg.author_id)
	mp.vis_author_names[slot] = mhp_copy_into(mp.vis_author_name_bufs[slot][:], item.author)
	mp.vis_author_el_ids[slot] = author_el_id
	mp.vis_avatar_el_ids[slot] = avatar_el_id
	mp.vis_dot_el_ids[slot] = dot_el_id
	mp.vis_anchor_rects[slot] = anchor_canvas_rect
	if slot + 1 > mp.vis_count {
		mp.vis_count = slot + 1
	}
}

// Maps any hovered Object_Id belonging to visible timeline row i to its slot index,
// distinguishing author name/avatar targets from the rest of the message row.
resolve_hovered_timeline_row :: proc(
	app: ^Desktop_App,
	id: dagda.Object_Id,
) -> (
	row_slot: int,
	is_author_target: bool,
	ok: bool,
) {
	if id == 0 {
		return -1, false, false
	}
	mp := &app.msg_pill
	n := min(mp.vis_count, MAX_VISIBLE_MSGS)

	// 1. Per-row Avatar buttons (4_100 .. 4_147) & Author Text_Link IDs (4_150 .. 4_197).
	if id >= ID_MSG_HOVER_AVATAR_BASE && id < ID_MSG_HOVER_AVATAR_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS) {
		idx := int(id - ID_MSG_HOVER_AVATAR_BASE)
		if idx >= 0 && idx < n && mp.vis_msg_ids[idx] != "" {
			return idx, true, true
		}
	}
	if id >= ID_MSG_HOVER_AUTHOR_BASE && id < ID_MSG_HOVER_AUTHOR_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS) {
		idx := int(id - ID_MSG_HOVER_AUTHOR_BASE)
		if idx >= 0 && idx < n && mp.vis_msg_ids[idx] != "" {
			return idx, true, true
		}
	}
	// #59 Agents: AI badge pill is part of the author cluster
	if id >= ID_MSG_AI_BADGE_BG_BASE && id < ID_MSG_AI_BADGE_BG_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS) {
		idx := int(id - ID_MSG_AI_BADGE_BG_BASE)
		if idx >= 0 && idx < n && mp.vis_msg_ids[idx] != "" {
			return idx, true, true
		}
	}
	if id >= ID_MSG_AI_BADGE_TXT_BASE && id < ID_MSG_AI_BADGE_TXT_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS) {
		idx := int(id - ID_MSG_AI_BADGE_TXT_BASE)
		if idx >= 0 && idx < n && mp.vis_msg_ids[idx] != "" {
			return idx, true, true
		}
	}

	// 2. Per-row Card sub-elements (ID_MSG_CARD_BASE + i*12 .. +11).
	if id >= ID_MSG_CARD_BASE && id < ID_MSG_CARD_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS * 12) {
		rel := int(id - ID_MSG_CARD_BASE)
		idx := rel / 12
		off := rel % 12
		if idx >= 0 && idx < n && mp.vis_msg_ids[idx] != "" {
			// off == 1 (avatar_bg), 2 (avatar_txt), 3 (dot), 4 (author) are author targets.
			is_auth := off == 1 || off == 2 || off == 3 || off == 4
			return idx, is_auth, true
		}
	}

	// 3. Per-row Attachments (ID_MSG_ATT_BASE + i*4 .. +3).
	att_stride :: MAX_MSG_ATTACHMENTS_PER_ROW * 2
	if id >= ID_MSG_ATT_BASE && id < ID_MSG_ATT_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS * att_stride) {
		idx := int(id - ID_MSG_ATT_BASE) / att_stride
		if idx >= 0 && idx < n && mp.vis_msg_ids[idx] != "" {
			return idx, false, true
		}
	}

	// 4. Per-row Reaction pills (ID_RX_PILL_BASE + i*6 .. +5).
	if id >= ID_RX_PILL_BASE && id < ID_RX_PILL_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS * MAX_RX_PILLS_PER_MSG) {
		idx := int(id - ID_RX_PILL_BASE) / MAX_RX_PILLS_PER_MSG
		if idx >= 0 && idx < n && mp.vis_msg_ids[idx] != "" {
			return idx, false, true
		}
	}

	// 5. Per-row Thread reply pill (ID_THREAD_PILL_BASE + i).
	if id >= ID_THREAD_PILL_BASE && id < ID_THREAD_PILL_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS) {
		idx := int(id - ID_THREAD_PILL_BASE)
		if idx >= 0 && idx < n && mp.vis_msg_ids[idx] != "" {
			return idx, false, true
		}
	}

	// 5b. Per-row saved-message bookmark icon (ID_POLISH_MSG_SAVED_ICON_BASE + i).
	if id >= ID_POLISH_MSG_SAVED_ICON_BASE && id < ID_POLISH_MSG_SAVED_ICON_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS) {
		idx := int(id - ID_POLISH_MSG_SAVED_ICON_BASE)
		if idx >= 0 && idx < n && mp.vis_msg_ids[idx] != "" {
			return idx, false, true
		}
	}

	// 6. Stable hash-based row background rects (row_id >= ID_MSG_ROW_BASE).
	if id >= ID_MSG_ROW_BASE {
		for i in 0 ..< n {
			if mp.vis_row_ids[i] == id && mp.vis_msg_ids[i] != "" {
				return i, false, true
			}
		}
	}

	return -1, false, false
}

// Checks whether a pointer lies inside the tight vertical bridge corridor between
// the author/avatar anchor rect and the User Profile Hover Card popover (so crossing
// Dagda's 2pt POPOVER_GAP never flickers or dismisses the card prematurely).
@(private = "file")
point_in_profile_bridge :: proc(anchor: dagda.Rect, p: dagda.Point) -> bool {
	if anchor.width <= 0 || anchor.height <= 0 {
		return false
	}
	corridor := dagda.Rect{
		x      = anchor.x - 12,
		y      = anchor.y - 12,
		width  = max(anchor.width + 24, PROFILE_CARD_W + 16),
		height = anchor.height + 24,
	}
	return p.x >= corridor.x && p.x <= corridor.x + corridor.width &&
		p.y >= corridor.y && p.y <= corridor.y + corridor.height
}

open_profile_card_for_slot :: proc(
	app: ^Desktop_App,
	slot: int,
	anchor_id: dagda.Object_Id,
	pinned_click: bool,
) {
	mp := &app.msg_pill
	if slot < 0 || slot >= mp.vis_count || mp.vis_msg_ids[slot] == "" {
		return
	}
	// Close competing popovers cleanly (only one Dagda popover shows at a time).
	app.emoji_picker_open = false
	app.emoji_picker_msg_id = ""
	app.ws_picker_open = false
	app.ch_det.notif_menu_open = false

	app.msg_more_menu_open = false
	app.msg_popover_mode = .Profile_Card
	mp.popover_msg_id = mhp_copy_into(mp.popover_msg_buf[:], mp.vis_msg_ids[slot])
	mp.popover_ch_id = mhp_copy_into(mp.popover_ch_buf[:], mp.vis_ch_ids[slot])
	mp.profile_actor_id = mhp_copy_into(mp.profile_actor_buf[:], mp.vis_author_ids[slot])
	mp.profile_author_fb = mhp_copy_into(mp.profile_author_fb_buf[:], mp.vis_author_names[slot])
	mp.profile_anchor_id = anchor_id != 0 ? anchor_id : mp.vis_author_el_ids[slot]
	if mp.profile_anchor_id == 0 {
		mp.profile_anchor_id = mp.vis_avatar_el_ids[slot]
	}
	mp.profile_anchor_rect = mp.vis_anchor_rects[slot]
	mp.profile_pinned_click = pinned_click
	app.hovered_msg_id = mhp_copy_into(app.hovered_msg_buf[:], mp.vis_msg_ids[slot])
}

// Processes Dagda's sdlhost.Hover_Event and returns true ONLY when hover or profile-card
// state actually changes (moving within the same row triggers zero frame rebuilds).
handle_msg_hover :: proc(app: ^Desktop_App, ev: sdlhost.Hover_Event) -> bool {
	if !app.signed_in {
		changed := app.hovered_msg_id != "" || app.msg_popover_mode != .None
		if changed {
			reset_msg_hover_state(app)
		}
		return changed
	}

	// Keep the hovered row & pill locked while Emoji Picker or More (⋮) menu is open.
	if app.emoji_picker_open || app.msg_more_menu_open {
		return false
	}

	// Keep a click-pinned Profile Card open until dismissed by outside click / Escape / button.
	if app.msg_popover_mode == .Profile_Card && app.msg_pill.profile_pinned_click {
		return false
	}

	if ev.has_target {
		// Hovering inside the Profile Card popover keeps both the card and its owning row active.
		if is_profile_card_element(ev.target_id) {
			return false
		}

		// Hovering the Emoji Picker keeps its owning row active.
		if is_emoji_picker_element(ev.target_id) {
			return false
		}

		// Hovering anywhere on the floating action pill (bg, any button, or any SVG icon)
		// keeps the pill's owning row hovered; closes a hover-opened profile card if open.
		if is_msg_pill_element(ev.target_id) {
			if app.msg_popover_mode == .Profile_Card {
				close_msg_popovers(app)
				return true
			}
			return false
		}

		// Check if pointer is over any visible timeline row element.
		if slot, is_author, ok := resolve_hovered_timeline_row(app, ev.target_id); ok {
			mp := &app.msg_pill
			new_mid := mp.vis_msg_ids[slot]
			changed := false

			if new_mid != app.hovered_msg_id {
				app.hovered_msg_id = mhp_copy_into(app.hovered_msg_buf[:], new_mid)
				changed = true
			}

			if is_author && mp.vis_author_ids[slot] != "" {
				anchor_id := mp.vis_author_el_ids[slot]
				if ev.target_id == mp.vis_avatar_el_ids[slot] || ev.target_id == mp.vis_dot_el_ids[slot] {
					anchor_id = mp.vis_avatar_el_ids[slot]
				}
				already_open := app.msg_popover_mode == .Profile_Card &&
					mp.profile_actor_id == mp.vis_author_ids[slot] &&
					mp.popover_msg_id == new_mid
				if !already_open {
					open_profile_card_for_slot(app, slot, anchor_id, pinned_click = false)
					changed = true
				}
			} else if app.msg_popover_mode == .Profile_Card {
				// Allow crossing the tiny gap between author/avatar and the Profile Card below it.
				same_msg := mp.popover_msg_id == new_mid
				if !(same_msg && point_in_profile_bridge(mp.profile_anchor_rect, ev.point)) {
					close_msg_popovers(app)
					changed = true
				}
			}
			return changed
		}
	}

	// Pointer left the timeline / window: clear hover and close hover-triggered Profile Card.
	changed := false
	if app.hovered_msg_id != "" {
		app.hovered_msg_id = ""
		changed = true
	}
	if app.msg_popover_mode == .Profile_Card {
		close_msg_popovers(app)
		changed = true
	}
	return changed
}

// Processes Dagda v0.19's sdlhost.Hover_Change transition callback (fired on element
// enter/exit, window leave, touch clear, scroll under a stationary pointer, rebuild
// removing the hovered row, and driver hover-set ops). Returns true when a rebuild is needed.
handle_msg_hover_change :: proc(app: ^Desktop_App, change: sdlhost.Hover_Change) -> bool {
	if !app.signed_in {
		changed := app.hovered_msg_id != "" || app.msg_popover_mode != .None
		if changed {
			reset_msg_hover_state(app)
		}
		return changed
	}
	if app.emoji_picker_open || app.msg_more_menu_open {
		return false
	}
	if app.msg_popover_mode == .Profile_Card && app.msg_pill.profile_pinned_click {
		return false
	}

	if change.has_target {
		// Walk the frontmost-first hover stack so nested targets resolve cleanly.
		for k in 0 ..< change.stack_len {
			tid := change.stack[k]
			if is_profile_card_element(tid) || is_emoji_picker_element(tid) {
				return false
			}
			if is_msg_pill_element(tid) {
				if app.msg_popover_mode == .Profile_Card {
					close_msg_popovers(app)
					return true
				}
				return false
			}
			if slot, is_author, ok := resolve_hovered_timeline_row(app, tid); ok {
				mp := &app.msg_pill
				new_mid := mp.vis_msg_ids[slot]
				changed := false
				if new_mid != app.hovered_msg_id {
					app.hovered_msg_id = mhp_copy_into(app.hovered_msg_buf[:], new_mid)
					changed = true
				}
				if is_author && mp.vis_author_ids[slot] != "" {
					anchor_id := mp.vis_author_el_ids[slot]
					if tid == mp.vis_avatar_el_ids[slot] || tid == mp.vis_dot_el_ids[slot] {
						anchor_id = mp.vis_avatar_el_ids[slot]
					}
					already_open := app.msg_popover_mode == .Profile_Card &&
						mp.profile_actor_id == mp.vis_author_ids[slot] &&
						mp.popover_msg_id == new_mid
					if !already_open {
						open_profile_card_for_slot(app, slot, anchor_id, pinned_click = false)
						changed = true
					}
				}
				return changed
			}
		}
	}

	// Pointer left window, touch cleared hover, or moved outside timeline rows.
	changed := false
	if app.hovered_msg_id != "" {
		app.hovered_msg_id = ""
		changed = true
	}
	if app.msg_popover_mode == .Profile_Card {
		close_msg_popovers(app)
		changed = true
	}
	return changed
}

// Emits the Slack-style floating rounded icon action pill at the top-right edge of the
// hovered message row. Called AFTER all visible timeline rows so the pill floats above them.
//
// CRITICAL Dagda hit-test rule: for every icon button, emit the decorative .Image FIRST
// (underneath) and the transparent .Button AFTER (on top) with fill.a == 0 at rest so 100%
// of the 28x28 button (including dead center over the SVG icon) hit-tests the .Button!
build_msg_hover_pill :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	child_n: ^int,
	tip_n: ^int,
	item: Timeline_Item,
	is_own: bool,
	msg_y, pane_w: f32,
	emoji_anchor_id: ^dagda.Object_Id,
) {
	t := app.theme
	mp := &app.msg_pill

	mp.pill_visible = true
	mp.pill_msg_id = mhp_copy_into(mp.pill_msg_buf[:], item.msg.id)
	mp.pill_ch_id = mhp_copy_into(mp.pill_ch_buf[:], item.msg.channel_id)
	mp.pill_is_own = is_own
	mp.pill_is_pinned = item.is_pinned
	mp.pill_is_saved = item.is_saved

	pill_x := max(pane_w - 16 - MSG_PILL_W, 8)
	pill_y := item.grouped ? max(msg_y - 1, 1) : (msg_y + 4)

	pill_shadow := dagda.Shadow{
		offset = {0, 4},
		blur   = 12,
		spread = 0,
		color  = t.is_dark ? dagda.Color{0, 0, 0, 115} : dagda.Color{15, 23, 42, 32},
	}
	add_rect(app, c, ID_MSG_PILL_BG, "message.pill_bg", {pill_x, pill_y, MSG_PILL_W, MSG_PILL_H}, t.bg_card, t.border, 1, 9, pill_shadow)
	append_scroll_child(app, child_n, ID_MSG_PILL_BG)

	sync.mutex_lock(&app.client_state.mu)
	active_thread_id := strings.clone(app.client_state.active_thread_root_id, context.temp_allocator)
	sync.mutex_unlock(&app.client_state.mu)

	react_open := app.emoji_picker_open && app.emoji_picker_msg_id == item.msg.id
	if react_open {
		emoji_anchor_id^ = ID_MSG_PILL_REACT_BTN
	}
	thread_open := app.right_panel == .Thread && active_thread_id == item.msg.id
	fwd_open := app.right_panel == .Forward && app.fwd_msg_id == item.msg.id
	more_open := app.msg_more_menu_open && app.msg_popover_mode == .More_Menu && mp.popover_msg_id == item.msg.id

	clear_col := dagda.Color{0, 0, 0, 0}
	hover_tint := t.is_dark ? dagda.Color{255, 255, 255, 24} : dagda.Color{0, 0, 0, 18}
	active_tint := t.is_dark ? dagda.Color{99, 102, 241, 44} : dagda.Color{79, 70, 229, 26}

	Pill_Btn_Spec :: struct {
		btn_id:       dagda.Object_Id,
		icon_id:      dagda.Object_Id,
		role:         string,
		icon_role:    string,
		img_id:       u64,
		tooltip:      string,
		active:       bool,
		accent_edge:  bool,
	}

	specs := [5]Pill_Btn_Spec{
		{
			btn_id      = ID_MSG_PILL_REACT_BTN,
			icon_id     = ID_MSG_PILL_REACT_ICON,
			role        = "message.pill_react",
			icon_role   = "message.pill_react_icon",
			img_id      = IMG_ICON_SMILE_PLUS,
			tooltip     = "Add reaction",
			active      = react_open,
			accent_edge = react_open,
		},
		{
			btn_id      = ID_MSG_PILL_THREAD_BTN,
			icon_id     = ID_MSG_PILL_THREAD_ICON,
			role        = "message.pill_thread",
			icon_role   = "message.pill_thread_icon",
			img_id      = IMG_ICON_THREADS,
			tooltip     = "Reply in thread",
			active      = thread_open,
			accent_edge = false,
		},
		{
			btn_id      = ID_MSG_PILL_FWD_BTN,
			icon_id     = ID_MSG_PILL_FWD_ICON,
			role        = "message.pill_forward",
			icon_role   = "message.pill_forward_icon",
			img_id      = IMG_ICON_FORWARD,
			tooltip     = "Forward message",
			active      = fwd_open,
			accent_edge = false,
		},
		{
			btn_id      = ID_MSG_PILL_SAVE_BTN,
			icon_id     = ID_MSG_PILL_SAVE_ICON,
			role        = "message.pill_save",
			icon_role   = "message.pill_save_icon",
			img_id      = IMG_ICON_LATER,
			tooltip     = item.is_saved ? "Remove from Later" : "Save for later",
			active      = item.is_saved,
			accent_edge = false,
		},
		{
			btn_id      = ID_MSG_PILL_MORE_BTN,
			icon_id     = ID_MSG_PILL_MORE_ICON,
			role        = "message.pill_more",
			icon_role   = "message.pill_more_icon",
			img_id      = IMG_ICON_MORE,
			tooltip     = "More actions",
			active      = more_open,
			accent_edge = more_open,
		},
	}

	bx := pill_x + MSG_PILL_PAD_X
	by := pill_y + MSG_PILL_PAD_Y
	for sp in specs {
		icon_tint := sp.active ? t.accent_hover : t.text_secondary
		// 1. Decorative SVG icon FIRST (underneath).
		add_svg_icon(app, c, sp.icon_id, sp.icon_role, sp.img_id, {bx + 6, by + 6, 16, 16}, icon_tint)
		append_scroll_child(app, child_n, sp.icon_id)

		// 2. Transparent interactive .Button AFTER (on top) for 100% hit-test reliability.
		add_button(app, c, sp.btn_id, sp.role, "", {bx, by, MSG_PILL_BTN_SZ, MSG_PILL_BTN_SZ}, {
			fill          = sp.active ? active_tint : clear_col,
			hover         = hover_tint,
			border        = sp.accent_edge ? t.accent : clear_col,
			text          = clear_col,
			corner_radius = 6,
			font_size     = 12,
		})
		append_scroll_child(app, child_n, sp.btn_id)

		if tip_n^ < MAX_TOOLTIPS {
			app.tooltips[tip_n^] = {id = sp.btn_id, text = sp.tooltip}
			tip_n^ += 1
		}
		bx += MSG_PILL_BTN_SZ + MSG_PILL_GAP
	}
}

// Populates app.popovers[4] for either the anchored More (⋮) Menu or the User Profile Hover Card.
build_msg_hover_popover :: proc(app: ^Desktop_App, c: ^Builder_Cursor) {
	switch app.msg_popover_mode {
	case .None:
		app.popovers[4] = {}
	case .More_Menu:
		build_msg_more_menu_popover(app, c)
	case .Profile_Card:
		build_profile_card_popover(app, c)
	}
}

@(private = "file")
build_msg_more_menu_popover :: proc(app: ^Desktop_App, c: ^Builder_Cursor) {
	mp := &app.msg_pill
	if !app.msg_more_menu_open || !mp.pill_visible || mp.popover_msg_id == "" || mp.pill_msg_id != mp.popover_msg_id {
		app.msg_more_menu_open = false
		app.msg_popover_mode = .None
		app.popovers[4] = {}
		return
	}

	t := app.theme
	pop_w: f32 = 188
	pad: f32 = 6
	row_h: f32 = 32
	py := pad
	content_n := 0
	item_n := 0

	if mp.pill_is_own {
		add_label(app, c, ID_MSG_MORE_EDIT, "msg_more.edit", "Edit message", {pad, py, pop_w - 2 * pad, row_h}, {
			box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 10,
		})
		mp.more_content[content_n] = ID_MSG_MORE_EDIT; content_n += 1
		mp.more_items[item_n] = ID_MSG_MORE_EDIT;      item_n += 1
		py += row_h
	}

	pin_lbl := fmt.bprintf(mp.more_pin_lbl_buf[:], "%s", mp.pill_is_pinned ? "Unpin message" : "Pin to channel")
	add_label(app, c, ID_MSG_MORE_PIN, "msg_more.pin", pin_lbl, {pad, py, pop_w - 2 * pad, row_h}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 10,
	})
	mp.more_content[content_n] = ID_MSG_MORE_PIN; content_n += 1
	mp.more_items[item_n] = ID_MSG_MORE_PIN;      item_n += 1
	py += row_h

	add_label(app, c, ID_MSG_MORE_LINK, "msg_more.link", "Copy link", {pad, py, pop_w - 2 * pad, row_h}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 10,
	})
	mp.more_content[content_n] = ID_MSG_MORE_LINK; content_n += 1
	mp.more_items[item_n] = ID_MSG_MORE_LINK;      item_n += 1
	py += row_h

	if mp.pill_is_own {
		py += 3
		add_rect(app, c, ID_MSG_MORE_DIVIDER, "msg_more.divider", {pad + 8, py, pop_w - 2 * pad - 16, 1}, t.border_subtle)
		mp.more_content[content_n] = ID_MSG_MORE_DIVIDER; content_n += 1
		py += 4

		add_label(app, c, ID_MSG_MORE_DELETE, "msg_more.delete", "Delete message", {pad, py, pop_w - 2 * pad, row_h}, {
			box = .None, color = t.danger, font_size = 13, align = .Left, valign = .Middle, inset = 10,
		})
		mp.more_content[content_n] = ID_MSG_MORE_DELETE; content_n += 1
		mp.more_items[item_n] = ID_MSG_MORE_DELETE;      item_n += 1
		py += row_h
	}

	app.popovers[4] = {
		info      = {id = ID_MSG_MORE_POP, role = "message.more_popover"},
		anchor    = .Element,
		anchor_id = ID_MSG_PILL_MORE_BTN,
		side      = .Below,
		size      = {pop_w, py + pad},
		content   = mp.more_content[:content_n],
		items     = mp.more_items[:item_n],
	}
}

@(private = "file")
build_profile_card_popover :: proc(app: ^Desktop_App, c: ^Builder_Cursor) {
	mp := &app.msg_pill
	if mp.profile_actor_id == "" || mp.profile_anchor_id == 0 {
		close_msg_popovers(app)
		app.popovers[4] = {}
		return
	}

	// Verify anchor belongs to a currently visible message row.
	anchor_visible := false
	for i in 0 ..< min(mp.vis_count, MAX_VISIBLE_MSGS) {
		if mp.vis_author_el_ids[i] == mp.profile_anchor_id || mp.vis_avatar_el_ids[i] == mp.profile_anchor_id {
			anchor_visible = true
			mp.profile_anchor_rect = mp.vis_anchor_rects[i]
			break
		}
	}
	if !anchor_visible {
		close_msg_popovers(app)
		app.popovers[4] = {}
		return
	}

	// Snapshot actor metadata, presence & optional agent profile under client_state.mu.
	// Clone all borrowed strings into context.temp_allocator BEFORE unlocking client_state.mu.
	actor_display_name := ""
	actor_handle := ""
	actor_kind := ""
	actor_status_emoji := ""
	actor_status_text := ""
	actor_dnd_until: i64 = 0
	found_actor := false
	is_online := false
	is_self := false
	ws_role := ""
	self_dnd_until: i64 = 0
	ag_prof: protocol.Agent_Profile
	has_ag_prof := false
	ag_paused := false
	ag_working := false
	ag_owner_name := ""
	ag_client_name := ""

	sync.mutex_lock(&app.client_state.mu)
	actor: protocol.Actor
	if app.client_state.has_me && app.client_state.me.id == mp.profile_actor_id {
		actor = app.client_state.me
		found_actor = true
		is_self = true
		self_dnd_until = app.client_state.dnd_until
	}
	for a in app.client_state.actors {
		if a.id == mp.profile_actor_id {
			actor = a
			found_actor = true
			break
		}
	}
	if found_actor {
		actor_display_name = strings.clone(actor.display_name, context.temp_allocator) if actor.display_name != "" else ""
		actor_handle = strings.clone(actor.handle, context.temp_allocator) if actor.handle != "" else ""
		actor_kind = strings.clone(actor.kind, context.temp_allocator) if actor.kind != "" else ""
		actor_status_emoji = strings.clone(actor.status_emoji, context.temp_allocator) if actor.status_emoji != "" else ""
		actor_status_text = strings.clone(actor.status_text, context.temp_allocator) if actor.status_text != "" else ""
		actor_dnd_until = actor.dnd_until
	}
	is_online = app.client_state.online_actor_ids[mp.profile_actor_id]
	is_away := client.actor_is_away_locked(&app.client_state, mp.profile_actor_id)
	if found_actor && actor.kind == "agent" {
		if p, ok := app.client_state.agent_profiles_by_id[actor.id]; ok {
			ag_prof = client.clone_agent_profile(p, context.temp_allocator)
			has_ag_prof = true
		}
		ag_paused = (has_ag_prof && !ag_prof.enabled) || app.client_state.paused_agent_ids[actor.id]
		_, ag_working = client.agent_live_status_locked(&app.client_state, actor.id, "", protocol.now_unix())
		if cn, ok := app.client_state.agent_clients_by_id[actor.id]; ok && cn != "" {
			ag_client_name = strings.clone(cn, context.temp_allocator)
		} else if has_ag_prof && ag_prof.client_name != "" {
			ag_client_name = strings.clone(ag_prof.client_name, context.temp_allocator)
		}
		if actor.owner_actor_id != "" {
			ag_owner_name = strings.clone(actor.owner_actor_id, context.temp_allocator)
			for oa in app.client_state.actors {
				if oa.id == actor.owner_actor_id {
					ag_owner_name = strings.clone(oa.display_name != "" ? oa.display_name : oa.handle, context.temp_allocator)
					break
				}
			}
		}
	}
	if is_self {
		for ws in app.client_state.workspaces {
			if ws.id == app.client_state.active_workspace_id {
				ws_role = strings.clone(ws.role, context.temp_allocator)
				break
			}
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	disp_name := actor_display_name if (found_actor && actor_display_name != "") else (actor_handle if (found_actor && actor_handle != "") else mp.profile_author_fb)
	if disp_name == "" {
		disp_name = mp.profile_actor_id
	}
	handle := actor_handle if (found_actor && actor_handle != "") else disp_name
	mp.profile_handle = mhp_copy_into(mp.profile_handle_buf[:], handle)

	is_agent := found_actor && actor_kind == "agent"
	now_ts := protocol.now_unix()
	dnd_until := actor_dnd_until
	if is_self && self_dnd_until > dnd_until {
		dnd_until = self_dnd_until
	}
	is_dnd := dnd_until > now_ts

	t := app.theme
	pop_w := PROFILE_CARD_W
	pad: f32 = 14
	content_n := 0

	// Top row: 44x44 rounded squircle avatar + bold display name + @handle + presence / AI Agent badge.
	av_sz: f32 = 44
	init_s := format_initials(mp.profile_init_buf[:], disp_name)
	if add_avatar_or_rect(app, c, ID_PROFILE_CARD_AV_BG, "profile_card.avatar_bg", {pad, pad, av_sz, av_sz}, avatar_color_for_name(disp_name), 10, avatar_url_for(app, mp.profile_actor_id)) {
		init_s = ""
	}
	mp.profile_content[content_n] = ID_PROFILE_CARD_AV_BG; content_n += 1

	add_label(app, c, ID_PROFILE_CARD_AV_TXT, "profile_card.avatar_init", init_s, {pad, pad - 1, av_sz, av_sz}, {
		box = .None, color = {255, 255, 255, 255}, font_size = 16, align = .Center, valign = .Middle, inset = 0,
	})
	mp.profile_content[content_n] = ID_PROFILE_CARD_AV_TXT; content_n += 1

	tx := pad + av_sz + 12
	tw := pop_w - tx - pad

	name_s := fmt.bprintf(mp.profile_name_buf[:], "%s", truncate_preview(disp_name, 22))
	add_label(app, c, ID_PROFILE_CARD_NAME, "profile_card.name", name_s, {tx - 16, pad - 3, tw + 32, 22}, {
		box = .None, color = t.text_primary, font_size = 14, align = .Left, valign = .Middle, inset = 0,
	}, rich = true)
	if len(name_s) > 0 && c.styled_n < MAX_STYLED_TEXTS {
		mp.profile_name_span[0] = {start = 0, end = len(name_s), style = {bold = true, color = t.text_primary}}
		app.styled_texts[c.styled_n] = {id = ID_PROFILE_CARD_NAME, spans = mp.profile_name_span[:]}
		c.styled_n += 1
	}
	mp.profile_content[content_n] = ID_PROFILE_CARD_NAME; content_n += 1

	handle_s := fmt.bprintf(mp.profile_handle_lbl[:], "@%s", truncate_preview(strings.trim_left(handle, "@"), 24))
	add_label(app, c, ID_PROFILE_CARD_HANDLE, "profile_card.handle", handle_s, {tx, pad + 18, tw, 17}, {
		box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	mp.profile_content[content_n] = ID_PROFILE_CARD_HANDLE; content_n += 1

	if is_agent {
		badge_txt := "AI · Paused" if ag_paused else (ag_working ? "AI · Working" : "AI Agent")
		badge_col := t.amber_star if ag_paused else t.accent_hover
		badge_border := t.amber_star if ag_paused else t.accent
		badge_w: f32 = ag_paused || ag_working ? 82 : 64
		add_rect(app, c, ID_PROFILE_CARD_PRES_DOT, "profile_card.agent_pill", {tx, pad + 37, badge_w, 18}, t.accent_soft, badge_border, 1, 9)
		mp.profile_content[content_n] = ID_PROFILE_CARD_PRES_DOT; content_n += 1

		pres_s := fmt.bprintf(mp.profile_pres_buf[:], "%s", badge_txt)
		add_label(app, c, ID_PROFILE_CARD_PRES_LBL, "profile_card.presence", pres_s, {tx, pad + 36, badge_w, 19}, {
			box = .None, color = badge_col, font_size = 10, align = .Center, valign = .Middle, inset = 0,
		})
		mp.profile_content[content_n] = ID_PROFILE_CARD_PRES_LBL; content_n += 1
	} else {
		pres := Presence.Offline
		if is_online {
			pres = .Away if is_away else .Active
		}
		pres_txt := "Do Not Disturb" if is_dnd else presence_label(pres)
		pres_col := t.amber_star if is_dnd else (t.text_muted if pres == .Offline else t.online_green)

		if is_dnd {
			add_rect(app, c, ID_PROFILE_CARD_PRES_DOT, "profile_card.presence_dot", {tx, pad + 42, 8, 8}, t.amber_star, radius = 4)
		} else {
			add_presence_dot(app, c, ID_PROFILE_CARD_PRES_DOT, "profile_card.presence_dot", {tx, pad + 42, 8, 8}, pres, t.bg_card)
		}
		mp.profile_content[content_n] = ID_PROFILE_CARD_PRES_DOT; content_n += 1

		pres_s := fmt.bprintf(mp.profile_pres_buf[:], "%s", pres_txt)
		add_label(app, c, ID_PROFILE_CARD_PRES_LBL, "profile_card.presence", pres_s, {tx + 13, pad + 37, tw - 13, 18}, {
			box = .None, color = pres_col, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		mp.profile_content[content_n] = ID_PROFILE_CARD_PRES_LBL; content_n += 1
	}

	// Divider line (1pt, border_subtle).
	div_y := pad + 64
	add_rect(app, c, ID_PROFILE_CARD_DIV, "profile_card.divider", {pad, div_y, pop_w - 2 * pad, 1}, t.border_subtle)
	mp.profile_content[content_n] = ID_PROFILE_CARD_DIV; content_n += 1

	// Status / Agent metadata section
	status_y := div_y + 9
	btn_y := status_y + 30
	if is_agent {
		owner_part := fmt.tprintf("Owner: %s", ag_owner_name) if ag_owner_name != "" else "AI Agent"
		auto_part := client.format_agent_autonomy(has_ag_prof ? ag_prof.autonomy : "on_request")
		meta1_s := fmt.bprintf(app.agents.hover_meta1_buf[:], "%s · %s", truncate_preview(owner_part, 20), auto_part)
		add_label(app, c, ID_PROFILE_CARD_META_1, "profile_card.agent_meta1", meta1_s, {pad, status_y, pop_w - 2 * pad, 18}, {
			box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		mp.profile_content[content_n] = ID_PROFILE_CARD_META_1; content_n += 1

		rt_str := client.format_agent_runtime(has_ag_prof ? ag_prof.runtime : "hosted", ag_client_name, context.temp_allocator)
		meta2_s := fmt.bprintf(app.agents.hover_meta2_buf[:], "%s", truncate_preview(rt_str, 34))
		add_label(app, c, ID_PROFILE_CARD_META_2, "profile_card.agent_meta2", meta2_s, {pad, status_y + 19, pop_w - 2 * pad, 18}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		mp.profile_content[content_n] = ID_PROFILE_CARD_META_2; content_n += 1

		role_sum := client.get_agent_role_summary(ag_prof.instructions, 38, context.temp_allocator) if has_ag_prof else ""
		status_s := fmt.bprintf(mp.profile_status_buf[:], "%s", role_sum != "" ? role_sum : "No instructions set")
		add_label(app, c, ID_PROFILE_CARD_STATUS, "profile_card.status", status_s, {pad, status_y + 38, pop_w - 2 * pad, 20}, {
			box = .None, color = t.text_primary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		mp.profile_content[content_n] = ID_PROFILE_CARD_STATUS; content_n += 1
		btn_y = status_y + 66
	} else {
		status_s: string
		st_emoji := strings.trim_space(actor_status_emoji)
		st_text := strings.trim_space(actor_status_text)
		if found_actor && (st_emoji != "" || st_text != "") {
			if st_emoji != "" && st_text != "" {
				status_s = fmt.bprintf(mp.profile_status_buf[:], "%s  %s", st_emoji, truncate_preview(st_text, 34))
			} else if st_emoji != "" {
				status_s = fmt.bprintf(mp.profile_status_buf[:], "%s", st_emoji)
			} else {
				status_s = fmt.bprintf(mp.profile_status_buf[:], "%s", truncate_preview(st_text, 38))
			}
		} else {
			role_lbl := "Workspace Member"
			if ws_role == "owner" || ws_role == "admin" {
				role_lbl = "Workspace Admin"
			}
			status_s = fmt.bprintf(mp.profile_status_buf[:], "%s", role_lbl)
		}
		add_label(app, c, ID_PROFILE_CARD_STATUS, "profile_card.status", status_s, {pad, status_y, pop_w - 2 * pad, 22}, {
			box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		mp.profile_content[content_n] = ID_PROFILE_CARD_STATUS; content_n += 1
	}

	// Bottom action row: pure .Button elements (never overlay .Label/.Image on top!).
	btn_h: f32 = 30
	iw := pop_w - 2 * pad
	if is_agent && !is_self {
		gap: f32 = 6
		bw := (iw - gap * 2) / 3
		add_button(app, c, ID_PROFILE_CARD_VIEW_BTN, "profile_card.view_agent", "Profile", {pad, btn_y, bw, btn_h}, {
			fill          = t.accent,
			hover         = t.accent_hover,
			border        = t.accent,
			text          = {255, 255, 255, 255},
			corner_radius = 7,
			font_size     = 11,
		})
		mp.profile_content[content_n] = ID_PROFILE_CARD_VIEW_BTN; content_n += 1

		add_button(app, c, ID_PROFILE_CARD_MSG_BTN, "profile_card.message", "Message", {pad + bw + gap, btn_y, bw, btn_h}, {
			fill          = t.bg_surface,
			hover         = t.bg_hover,
			border        = t.border,
			text          = t.text_primary,
			corner_radius = 7,
			font_size     = 11,
		})
		mp.profile_content[content_n] = ID_PROFILE_CARD_MSG_BTN; content_n += 1

		add_button(app, c, ID_PROFILE_CARD_COPY_BTN, "profile_card.copy_handle", "Copy @", {pad + (bw + gap) * 2, btn_y, iw - (bw + gap) * 2, btn_h}, {
			fill          = t.bg_surface,
			hover         = t.bg_hover,
			border        = t.border,
			text          = t.text_primary,
			corner_radius = 7,
			font_size     = 11,
		})
		mp.profile_content[content_n] = ID_PROFILE_CARD_COPY_BTN; content_n += 1
	} else if !is_self {
		gap: f32 = 8
		bw := (iw - gap) / 2
		add_button(app, c, ID_PROFILE_CARD_MSG_BTN, "profile_card.message", "Message", {pad, btn_y, bw, btn_h}, {
			fill          = t.accent,
			hover         = t.accent_hover,
			border        = t.accent,
			text          = {255, 255, 255, 255},
			corner_radius = 7,
			font_size     = 12,
		})
		mp.profile_content[content_n] = ID_PROFILE_CARD_MSG_BTN; content_n += 1

		add_button(app, c, ID_PROFILE_CARD_COPY_BTN, "profile_card.copy_handle", "Copy @handle", {pad + bw + gap, btn_y, bw, btn_h}, {
			fill          = t.bg_surface,
			hover         = t.bg_hover,
			border        = t.border,
			text          = t.text_primary,
			corner_radius = 7,
			font_size     = 12,
		})
		mp.profile_content[content_n] = ID_PROFILE_CARD_COPY_BTN; content_n += 1
	} else {
		add_button(app, c, ID_PROFILE_CARD_COPY_BTN, "profile_card.copy_handle", "Copy @handle", {pad, btn_y, iw, btn_h}, {
			fill          = t.bg_surface,
			hover         = t.bg_hover,
			border        = t.border,
			text          = t.text_primary,
			corner_radius = 7,
			font_size     = 12,
		})
		mp.profile_content[content_n] = ID_PROFILE_CARD_COPY_BTN; content_n += 1
	}

	pop_h := btn_y + btn_h + pad
	app.popovers[4] = {
		info      = {id = ID_PROFILE_CARD_POP, role = "message.profile_card"},
		anchor    = .Element,
		anchor_id = mp.profile_anchor_id,
		side      = .Below,
		size      = {pop_w, pop_h},
		content   = mp.profile_content[:content_n],
		items     = nil,
	}
}

// Shared per-message action helpers invoked from both the Hover Pill and More (⋮) Menu.
msg_pill_start_edit :: proc(app: ^Desktop_App, ch_id, msg_id: string) -> bool {
	if msg_id == "" || ch_id == "" {
		return false
	}
	msg_body := ""
	found := false
	sync.mutex_lock(&app.client_state.mu)
	if msgs, ok := app.client_state.messages_by_channel[ch_id]; ok {
		for m in msgs {
			if m.id == msg_id && m.deleted_at == 0 {
				msg_body = strings.clone(m.body, context.temp_allocator)
				found = true
				break
			}
		}
	}
	sync.mutex_unlock(&app.client_state.mu)
	if found {
		return start_editing_message(app, msg_id, ch_id, msg_body)
	}
	return false
}

msg_pill_delete_message :: proc(app: ^Desktop_App, ch_id, msg_id: string) -> bool {
	if msg_id == "" || ch_id == "" {
		return false
	}
	mid := strings.clone(msg_id, context.temp_allocator)
	cid := strings.clone(ch_id, context.temp_allocator)
	if app.editing_msg_id == mid {
		_ = cancel_editing_message(app, focus_composer = false)
	}
	if app.hovered_msg_id == mid {
		app.hovered_msg_id = ""
	}
	if app.emoji_picker_msg_id == mid {
		app.emoji_picker_open = false
		app.emoji_picker_msg_id = ""
	}
	sync.mutex_lock(&app.client_state.mu)
	if list, has := app.client_state.messages_by_channel[cid]; has {
		for m, idx in list {
			if m.id == mid {
				ordered_remove(&list, idx)
				app.client_state.messages_by_channel[cid] = list
				break
			}
		}
	}
	for _, &tlist in app.client_state.thread_messages_by_root {
		for tm, idx in tlist {
			if tm.id == mid {
				ordered_remove(&tlist, idx)
				break
			}
		}
	}
	sync.mutex_unlock(&app.client_state.mu)
	sdlhost.scroll_invalidate_all(ID_SCROLL_TIMELINE)
	set_status_banner(app, "Message deleted")
	enqueue_job(app, {kind = .Delete_Message, str1 = cid, str2 = mid})
	return true
}

msg_pill_toggle_pin :: proc(app: ^Desktop_App, ch_id, msg_id: string) -> bool {
	if msg_id == "" || ch_id == "" {
		return false
	}
	sync.mutex_lock(&app.client_state.mu)
	is_p := false
	if plist, ok := app.client_state.pins_by_channel[ch_id]; ok {
		for p in plist {
			if p.message_id == msg_id {
				is_p = true
				break
			}
		}
	}
	sync.mutex_unlock(&app.client_state.mu)
	enqueue_job(app, {kind = .Pin_Message, str1 = ch_id, str2 = msg_id, flag = !is_p})
	return true
}

msg_pill_toggle_save :: proc(app: ^Desktop_App, msg_id: string) -> bool {
	if msg_id == "" {
		return false
	}
	sync.mutex_lock(&app.client_state.mu)
	is_s := app.client_state.bookmarked_message_ids[msg_id]
	sync.mutex_unlock(&app.client_state.mu)
	enqueue_job(app, {kind = .Bookmark_Message, str1 = msg_id, flag = !is_s})
	return true
}

// Handles clicks on the 5 floating hover pill buttons (and defensively their icon IDs),
// the author avatar/name buttons, and the Profile Card's Message / Copy @handle buttons.
handle_msg_hover_pill_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	mp := &app.msg_pill

	// 1. Floating Action Pill buttons (and defensive icon forwarding).
	switch id {
	case ID_MSG_PILL_REACT_BTN, ID_MSG_PILL_REACT_ICON:
		if mp.pill_msg_id == "" {
			return false
		}
		close_msg_popovers(app)
		if app.emoji_picker_open && app.emoji_picker_msg_id == mp.pill_msg_id {
			app.emoji_picker_open = false
			app.emoji_picker_msg_id = ""
		} else {
			app.emoji_picker_open = true
			app.emoji_picker_msg_id = mhp_copy_into(app.emoji_picker_msg_buf[:], mp.pill_msg_id)
			app.composer_dismiss = app.ac_token_at
		}
		return true

	case ID_MSG_PILL_THREAD_BTN, ID_MSG_PILL_THREAD_ICON:
		if mp.pill_msg_id == "" {
			return false
		}
		close_msg_popovers(app)
		app.emoji_picker_open = false
		app.emoji_picker_msg_id = ""
		app.right_panel = .Thread
		enqueue_job(app, {kind = .Load_Thread, str1 = mp.pill_ch_id, str2 = mp.pill_msg_id})
		return true

	case ID_MSG_PILL_FWD_BTN, ID_MSG_PILL_FWD_ICON:
		if mp.pill_msg_id == "" {
			return false
		}
		close_msg_popovers(app)
		return open_forward_panel(app, mp.pill_ch_id, mp.pill_msg_id)

	case ID_MSG_PILL_SAVE_BTN, ID_MSG_PILL_SAVE_ICON:
		if mp.pill_msg_id == "" {
			return false
		}
		return msg_pill_toggle_save(app, mp.pill_msg_id)

	case ID_MSG_PILL_MORE_BTN, ID_MSG_PILL_MORE_ICON:
		if mp.pill_msg_id == "" {
			return false
		}
		if app.msg_more_menu_open && app.msg_popover_mode == .More_Menu && mp.popover_msg_id == mp.pill_msg_id {
			close_msg_popovers(app)
		} else {
			app.emoji_picker_open = false
			app.emoji_picker_msg_id = ""
			app.ws_picker_open = false
			app.ch_det.notif_menu_open = false
			app.msg_more_menu_open = true
			app.msg_popover_mode = .More_Menu
			mp.popover_msg_id = mhp_copy_into(mp.popover_msg_buf[:], mp.pill_msg_id)
			mp.popover_ch_id = mhp_copy_into(mp.popover_ch_buf[:], mp.pill_ch_id)
		}
		return true

	// 2. Profile Hover Card bottom action buttons.
	case ID_PROFILE_CARD_VIEW_BTN:
		actor_id := strings.clone(mp.profile_actor_id, context.temp_allocator)
		close_msg_popovers(app)
		if actor_id != "" {
			open_agent_profile_panel(app, actor_id)
		}
		return true

	case ID_PROFILE_CARD_MSG_BTN:
		actor_id := strings.clone(mp.profile_actor_id, context.temp_allocator)
		close_msg_popovers(app)
		if actor_id == "" {
			return true
		}
		enqueue_job(app, {kind = .Create_DM, str1 = actor_id})
		return true

	case ID_PROFILE_CARD_COPY_BTN:
		raw_h := strings.trim_left(strings.trim_space(mp.profile_handle), "@")
		close_msg_popovers(app)
		if raw_h != "" {
			at_handle := fmt.tprintf("@%s", raw_h)
			_ = set_clipboard_text(at_handle)
			set_status_banner(app, "Copied %s to clipboard", at_handle)
		}
		return true
	}

	// 3. Clicking a visible message row's Avatar button or Author Text_Link pins/toggles the Profile Card.
	if id >= ID_MSG_HOVER_AVATAR_BASE && id < ID_MSG_HOVER_AVATAR_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS) {
		slot := int(id - ID_MSG_HOVER_AVATAR_BASE)
		if slot >= 0 && slot < mp.vis_count && mp.vis_author_ids[slot] != "" {
			if app.msg_popover_mode == .Profile_Card && mp.profile_pinned_click && mp.popover_msg_id == mp.vis_msg_ids[slot] {
				close_msg_popovers(app)
			} else {
				open_profile_card_for_slot(app, slot, mp.vis_avatar_el_ids[slot], pinned_click = true)
			}
			return true
		}
	}
	if id >= ID_MSG_HOVER_AUTHOR_BASE && id < ID_MSG_HOVER_AUTHOR_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS) {
		slot := int(id - ID_MSG_HOVER_AUTHOR_BASE)
		if slot >= 0 && slot < mp.vis_count && mp.vis_author_ids[slot] != "" {
			if app.msg_popover_mode == .Profile_Card && mp.profile_pinned_click && mp.popover_msg_id == mp.vis_msg_ids[slot] {
				close_msg_popovers(app)
			} else {
				open_profile_card_for_slot(app, slot, mp.vis_author_el_ids[slot], pinned_click = true)
			}
			return true
		}
	}

	return false
}

// Handles Popover_Events for app.popovers[4] (More Menu and Profile Card).
handle_msg_hover_popover :: proc(app: ^Desktop_App, ev: sdlhost.Popover_Event) -> bool {
	if ev.popover_id == ID_PROFILE_CARD_POP {
		switch ev.kind {
		case .Highlight:
			return false
		case .Dismiss, .Accept:
			close_msg_popovers(app)
			return true
		}
		return false
	}

	if ev.popover_id != ID_MSG_MORE_POP {
		return false
	}

	switch ev.kind {
	case .Highlight:
		return false
	case .Dismiss:
		close_msg_popovers(app)
		return true
	case .Accept:
		ch_id := strings.clone(app.msg_pill.popover_ch_id, context.temp_allocator)
		msg_id := strings.clone(app.msg_pill.popover_msg_id, context.temp_allocator)
		close_msg_popovers(app)
		switch ev.item_id {
		case ID_MSG_MORE_EDIT:
			_ = msg_pill_start_edit(app, ch_id, msg_id)
		case ID_MSG_MORE_PIN:
			_ = msg_pill_toggle_pin(app, ch_id, msg_id)
		case ID_MSG_MORE_LINK:
			_ = copy_message_link(app, ch_id, msg_id)
		case ID_MSG_MORE_DELETE:
			_ = msg_pill_delete_message(app, ch_id, msg_id)
		}
		return true
	}
	return false
}
