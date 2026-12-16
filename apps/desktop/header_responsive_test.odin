#+test
package main

import "core:testing"
import "dagda:dagda"

import "awen:client"
import "awen:protocol"

@(private = "file")
hr_make_test_app :: proc() -> ^Desktop_App {
	app := new(Desktop_App)
	client.state_init(&app.client_state)
	app.jobs = make([dynamic]Net_Job)
	app.search_hits = make([dynamic]protocol.Search_Hit)
	app.timeline_items = make([dynamic]Timeline_Item)
	app.timeline_id_to_idx = make(map[dagda.Object_Id]int)
	app.timeline_row_had_footer = make(map[dagda.Object_Id]bool)
	app.pending_attachments = make([dynamic]Pending_Attachment)
	init_schedule_forward_drafts(app)
	init_preferences(app)
	app.prefs.persist_disabled = true
	register_ui_svg_icons(app)

	app.theme = awen_dark_theme()
	app.signed_in = true
	app.client_state.has_me = true
	app.client_state.me = {
		id           = "u1",
		kind         = "human",
		handle       = "alice",
		display_name = "Alice Johnson",
		status       = "active",
	}
	app.client_state.active_workspace_id = "ws1"
	append(&app.client_state.workspaces, protocol.Workspace{
		id   = "ws1",
		slug = "acme",
		name = "Acme Corp",
		role = "owner",
	})
	append(&app.client_state.actors, app.client_state.me)
	append(&app.client_state.actors, protocol.Actor{
		id           = "u2",
		kind         = "human",
		handle       = "bob",
		display_name = "Bob Smith",
		status       = "active",
	})
	append(&app.client_state.channels, protocol.Channel{
		id           = "ch1",
		workspace_id = "ws1",
		kind         = "public",
		name         = "general",
		topic        = "Product design and feedback for the desktop app",
	})
	app.client_state.active_channel_id = "ch1"

	msgs := make([dynamic]protocol.Message)
	append(&msgs, protocol.Message{
		id          = "m1",
		channel_id  = "ch1",
		author_id   = "u1",
		body        = "Welcome to the simplified header and responsive tiling layout!",
		reply_count = 1,
		created_at  = 1797422400,
	})
	app.client_state.messages_by_channel["ch1"] = msgs
	return app
}

@(private = "file")
hr_destroy_test_app :: proc(app: ^Desktop_App) {
	for &j in app.jobs {
		if j.str1 != "" { delete(j.str1) }
		if j.str2 != "" { delete(j.str2) }
		if j.str3 != "" { delete(j.str3) }
		for k in 0 ..< min(j.att_count, MAX_PENDING_ATTACHMENTS) {
			if j.att_ids[k] != "" { delete(j.att_ids[k]) }
		}
	}
	destroy_schedule_forward_drafts(app)
	destroy_attachment_state(app)
	client.state_destroy(&app.client_state)
	delete(app.jobs)
	delete(app.search_hits)
	delete(app.timeline_items)
	delete(app.timeline_id_to_idx)
	delete(app.timeline_row_had_footer)
	free(app)
}

@(private = "file")
hr_rects_overlap :: proc(a, b: dagda.Rect) -> bool {
	return a.x < b.x + b.width && a.x + a.width > b.x && a.y < b.y + b.height && a.y + a.height > b.y
}

@(private = "file")
hr_point_in_rect :: proc(px, py: f32, r: dagda.Rect) -> bool {
	return px >= r.x && px <= r.x + r.width && py >= r.y && py <= r.y + r.height
}

// Builds a set of element IDs that live in scroll-container or popover local coordinates
// (clipped to their own container, never hit-tested directly in root canvas space).
@(private = "file")
hr_container_local_ids :: proc(app: ^Desktop_App) -> map[dagda.Object_Id]bool {
	s := make(map[dagda.Object_Id]bool, 128, context.temp_allocator)
	for cid in app.scroll_containers[0].child_ids {
		s[cid] = true
	}
	for pop in app.popovers {
		for cid in pop.content {
			s[cid] = true
		}
	}
	return s
}

// Simulates Dagda's topmost root-canvas hit-test (reverse canvas order) at canvas point (px, py).
@(private = "file")
hr_topmost_at :: proc(elements: []dagda.Canvas_Element, local_ids: map[dagda.Object_Id]bool, px, py: f32) -> (dagda.Canvas_Element, bool) {
	for i := len(elements) - 1; i >= 0; i -= 1 {
		if elements[i].info.id in local_ids {
			continue
		}
		if hr_point_in_rect(px, py, elements[i].bounds) {
			return elements[i], true
		}
	}
	return {}, false
}

@(test)
test_compute_responsive_layout_breakpoints :: proc(t: ^testing.T) {
	// 1. Wide 1280px (no rail, sidebar visible, docked right panel when open).
	wide := compute_responsive_layout(1280, false, false, false)
	testing.expect(t, !wide.compact)
	testing.expect(t, !wide.auto_collapsed_sidebar)
	testing.expect(t, wide.sidebar_visible)
	testing.expect(t, !wide.show_sidebar_toggle)
	testing.expect_value(t, wide.side_w, SIDEBAR_W)
	testing.expect_value(t, wide.main_w, 1280 - SIDEBAR_W)
	testing.expect(t, !wide.right_is_overlay)
	testing.expect(t, !wide.header_overflow)

	wide_dock := compute_responsive_layout(1280, false, false, true)
	testing.expect(t, !wide_dock.right_is_overlay)
	testing.expect_value(t, wide_dock.right_w, RIGHT_PANEL_W)
	testing.expect_value(t, wide_dock.main_w, 1280 - SIDEBAR_W - RIGHT_PANEL_W)
	testing.expect_value(t, wide_dock.right_x, wide_dock.main_x + wide_dock.main_w)
	testing.expect(t, !wide_dock.header_overflow)

	// 2. Wide with user-hidden sidebar shows header sidebar toggle button.
	wide_hidden := compute_responsive_layout(1280, true, true, false)
	testing.expect(t, !wide_hidden.sidebar_visible)
	testing.expect(t, wide_hidden.show_sidebar_toggle)
	testing.expect_value(t, wide_hidden.rail_w, f32(0))
	testing.expect_value(t, wide_hidden.side_w, f32(0))
	testing.expect_value(t, wide_hidden.main_w, f32(1280))

	// 3. Tiled Linux window (960px): sidebar compact 216px; right panel becomes elevated overlay drawer!
	tiled := compute_responsive_layout(960, false, false, false)
	testing.expect(t, tiled.compact)
	testing.expect(t, !tiled.auto_collapsed_sidebar)
	testing.expect(t, tiled.sidebar_visible)
	testing.expect_value(t, tiled.side_w, f32(216))
	testing.expect_value(t, tiled.main_w, f32(744))
	testing.expect(t, !tiled.header_overflow)

	tiled_overlay := compute_responsive_layout(960, false, false, true)
	testing.expect(t, tiled_overlay.right_is_overlay)
	// Full conversation width stays intact behind the overlay drawer (never squished!).
	testing.expect_value(t, tiled_overlay.main_w, f32(744))
	testing.expect_value(t, tiled_overlay.right_w, f32(340))
	testing.expect_value(t, tiled_overlay.right_x, f32(620))
	// Uncovered header width is 620 - 216 = 404 < 540 -> narrow overflow engages cleanly.
	testing.expect_value(t, tiled_overlay.hdr_w, f32(404))
	testing.expect(t, tiled_overlay.header_overflow)

	// 4. Narrow window (720px < 860px): sidebar auto-collapses, header toggle appears.
	narrow := compute_responsive_layout(720, true, false, false)
	testing.expect(t, narrow.auto_collapsed_sidebar)
	testing.expect(t, !narrow.sidebar_visible)
	testing.expect(t, narrow.show_sidebar_toggle)
	testing.expect_value(t, narrow.rail_w, f32(0))
	testing.expect_value(t, narrow.side_w, f32(0))
	testing.expect_value(t, narrow.main_w, f32(720))
	testing.expect(t, !narrow.header_overflow)

	// Narrow with user override opens sidebar and triggers header overflow (504 < 540).
	narrow_open := compute_responsive_layout(720, false, false, false, narrow_sidebar_override = true)
	testing.expect(t, narrow_open.sidebar_visible)
	testing.expect(t, narrow_open.show_sidebar_toggle)
	testing.expect_value(t, narrow_open.main_w, f32(504))
	testing.expect(t, narrow_open.header_overflow)

	// Ultra-narrow (500px < 540px): auto-collapsed AND header overflow active.
	tiny := compute_responsive_layout(500, false, false, false)
	testing.expect(t, !tiny.sidebar_visible)
	testing.expect(t, tiny.header_overflow)
}

@(test)
test_header_hit_targets_typography_and_jam_prominence :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := hr_make_test_app()
	defer hr_destroy_test_app(app)

	app.hdr.test_win_w = 1280
	app.hdr.test_win_h = 800

	// Verify all 4 new SVG icons are registered in trailing slots of dagda_images.
	testing.expect_value(t, app.dagda_images[MAX_CACHED_IMAGES + 16].id, IMG_ICON_PIN)
	testing.expect_value(t, app.dagda_images[MAX_CACHED_IMAGES + 17].id, IMG_ICON_HEADPHONES)
	testing.expect_value(t, app.dagda_images[MAX_CACHED_IMAGES + 18].id, IMG_ICON_STAR)
	testing.expect_value(t, app.dagda_images[MAX_CACHED_IMAGES + 19].id, IMG_ICON_SIDEBAR)

	canvas := build_canvas(app)

	// 1. Zero duplicate Object_Ids & no legacy Details text button emitted.
	idx_of := make(map[dagda.Object_Id]int, len(canvas.elements), context.temp_allocator)
	for el, idx in canvas.elements {
		testing.expectf(t, !(el.info.id in idx_of), "duplicate Object_Id %d (%s)", el.info.id, el.info.role)
		idx_of[el.info.id] = idx
	}
	testing.expect(t, !(ID_CH_DET_HDR_BTN in idx_of))
	testing.expect(t, !(ID_HDR_JAM_LIVE_LBL in idx_of)) // Sync is quiet at rest!

	// 2. Dead-center hit-test invariant: EVERY header button must be the topmost element at its dead center
	//    (ZERO .Image / .Label / .Rectangle drawn on top of any header .Button).
	local_ids := hr_container_local_ids(app)
	hdr_btns := [6]dagda.Object_Id{
		ID_BTN_STAR,
		ID_CH_TITLE,
		ID_CH_DET_NOTIF_BTN,
		ID_BTN_PINS,
		ID_BTN_SEARCH,
		ID_BTN_JAM,
	}
	for bid in hdr_btns {
		bidx, has := idx_of[bid]
		testing.expectf(t, has, "missing header button %d", bid)
		btn := canvas.elements[bidx]
		testing.expect_value(t, btn.kind, dagda.Element_Kind.Button)
		cx := btn.bounds.x + btn.bounds.width / 2
		cy := btn.bounds.y + btn.bounds.height / 2
		top, found := hr_topmost_at(canvas.elements, local_ids, cx, cy)
		testing.expect(t, found)
		testing.expectf(t, top.info.id == bid, "header button %d (%s) obscured at center by %d (%s, kind=%v)", bid, btn.info.role, top.info.id, top.info.role, top.kind)

		// Verify no overlapping root-canvas .Image or .Label is emitted AFTER the button.
		for other, oidx in canvas.elements {
			if oidx <= bidx || (other.info.id in local_ids) {
				continue
			}
			if other.kind == .Image || other.kind == .Label {
				testing.expectf(
					t,
					!hr_rects_overlap(btn.bounds, other.bounds),
					"element %d (%s, kind=%v) emitted ON TOP of header button %d (%s)",
					other.info.id, other.info.role, other.kind, bid, btn.info.role,
				)
			}
		}
	}

	// 3. Verify Slack-calibrated typography: 17px bold channel title, 15px bold author, 12px meta.
	found_title_style := false
	found_author_style := false
	found_meta_style := false
	for ls in app.label_styles {
		if ls.id == ID_HDR_TITLE_LBL {
			found_title_style = true
			if fs, ok := ls.style.font_size.?; ok {
				testing.expect_value(t, fs, f32(17))
			}
		}
		if ls.id == ID_MSG_CARD_BASE + 4 {
			found_author_style = true
			if fs, ok := ls.style.font_size.?; ok {
				testing.expect_value(t, fs, f32(15))
			}
		}
		if ls.id == ID_MSG_CARD_BASE + 5 {
			found_meta_style = true
			if fs, ok := ls.style.font_size.?; ok {
				testing.expect_value(t, fs, f32(12))
			}
		}
	}
	testing.expect(t, found_title_style)
	testing.expect(t, found_author_style)
	testing.expect(t, found_meta_style)

	found_title_bold := false
	for st in app.styled_texts {
		if st.id == ID_HDR_TITLE_LBL && len(st.spans) > 0 && (st.spans[0].style.bold.? or_else false) {
			found_title_bold = true
			break
		}
	}
	testing.expect(t, found_title_bold)

	// 4. Clicking `# general ⌄` (ID_CH_TITLE) opens & toggles Channel Details!
	testing.expect(t, on_handle(app, ID_CH_TITLE, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Channel_Details)
	testing.expect(t, on_handle(app, ID_CH_TITLE, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.None)

	// 5. Smart Sync prominence: activating a Sync switches Sync from 30x30 icon to wide live pill!
	jam_rest_w := canvas.elements[idx_of[ID_BTN_JAM]].bounds.width
	testing.expect_value(t, jam_rest_w, HEADER_ICON_BTN_SZ)

	app.client_state.active_jam_by_channel["ch1"] = protocol.Jam{id = "jam_live_1", channel_id = "ch1"}
	canvas_live := build_canvas(app)
	jam_live_idx := -1
	jam_lbl_idx := -1
	for el, idx in canvas_live.elements {
		if el.info.id == ID_BTN_JAM { jam_live_idx = idx }
		if el.info.id == ID_HDR_JAM_LIVE_LBL { jam_lbl_idx = idx }
	}
	testing.expect(t, jam_live_idx >= 0)
	testing.expect(t, jam_lbl_idx >= 0)
	testing.expect(t, jam_lbl_idx < jam_live_idx) // Label strictly underneath clickable Button!
	testing.expect_value(t, canvas_live.elements[jam_lbl_idx].text, "Sync live")
	testing.expect(t, canvas_live.elements[jam_live_idx].bounds.width > 70)
}

@(test)
test_tiled_overlay_drawer_and_narrow_overflow_menu :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := hr_make_test_app()
	defer hr_destroy_test_app(app)

	// Half-screen Linux tiled window (960x800) with Thread panel open.
	app.hdr.test_win_w = 960
	app.hdr.test_win_h = 800
	app.right_panel = .Thread
	app.client_state.active_thread_root_id = "m1"

	canvas := build_canvas(app)
	testing.expect(t, app.hdr.right_is_overlay)
	testing.expect(t, app.hdr.overflow_active)

	idx_of := make(map[dagda.Object_Id]int, len(canvas.elements), context.temp_allocator)
	for el, idx in canvas.elements {
		testing.expectf(t, !(el.info.id in idx_of), "duplicate Object_Id %d (%s)", el.info.id, el.info.role)
		idx_of[el.info.id] = idx
	}

	// Main pane keeps full 744px width behind the overlay drawer (never squished!).
	testing.expect_value(t, canvas.elements[idx_of[ID_BG_MAIN]].bounds.width, f32(744))

	// Scrim + dismiss button sit between timeline and overlay drawer, and drawer carries drop shadow.
	scrim_bg_idx, has_sbg := idx_of[ID_HDR_DRAWER_SCRIM_BG]
	scrim_btn_idx, has_sbtn := idx_of[ID_HDR_DRAWER_SCRIM_BTN]
	right_bg_idx, has_rbg := idx_of[ID_BG_RIGHT]
	testing.expect(t, has_sbg)
	testing.expect(t, has_sbtn)
	testing.expect(t, has_rbg)
	testing.expect(t, scrim_bg_idx < scrim_btn_idx)
	testing.expect(t, scrim_btn_idx < right_bg_idx)

	found_drawer_shadow := false
	for gr in app.graphics {
		if gr.id == ID_BG_RIGHT && gr.shadow.blur > 0 {
			found_drawer_shadow = true
			break
		}
	}
	testing.expect(t, found_drawer_shadow)

	// Narrow overflow collapsed Pins & Notifs into ID_HDR_OVERFLOW_BTN!
	testing.expect(t, ID_HDR_OVERFLOW_BTN in idx_of)
	testing.expect(t, !(ID_BTN_PINS in idx_of))
	testing.expect(t, !(ID_CH_DET_NOTIF_BTN in idx_of))

	// Dead-center hit check on overflow button.
	local_ids := hr_container_local_ids(app)
	ov_el := canvas.elements[idx_of[ID_HDR_OVERFLOW_BTN]]
	ov_top, ov_ok := hr_topmost_at(canvas.elements, local_ids, ov_el.bounds.x + ov_el.bounds.width / 2, ov_el.bounds.y + ov_el.bounds.height / 2)
	testing.expect(t, ov_ok)
	testing.expect_value(t, ov_top.info.id, ID_HDR_OVERFLOW_BTN)

	// Click overflow button -> opens popovers[5] with Notifs, Pins, Channel Details.
	testing.expect(t, on_handle(app, ID_HDR_OVERFLOW_BTN, .Activate))
	testing.expect(t, app.hdr.overflow_open)
	_ = build_canvas(app)
	testing.expect_value(t, app.popovers[5].info.id, ID_HDR_OVERFLOW_POP)
	testing.expect_value(t, app.popovers[5].anchor_id, ID_HDR_OVERFLOW_BTN)
	testing.expect_value(t, len(app.popovers[5].items), 3)
	testing.expect_value(t, app.popovers[5].items[0], ID_HDR_OVERFLOW_NOTIFS)
	testing.expect_value(t, app.popovers[5].items[1], ID_HDR_OVERFLOW_PINS)
	testing.expect_value(t, app.popovers[5].items[2], ID_HDR_OVERFLOW_DETAILS)

	// Route 1: Channel Notifications… opens popovers[3] re-anchored to ID_HDR_OVERFLOW_BTN!
	testing.expect(t, on_popover(app, {popover_id = ID_HDR_OVERFLOW_POP, kind = .Accept, item_id = ID_HDR_OVERFLOW_NOTIFS, has_item = true}))
	testing.expect(t, !app.hdr.overflow_open)
	testing.expect(t, app.ch_det.notif_menu_open)
	_ = build_canvas(app)
	testing.expect_value(t, app.popovers[3].info.id, ID_CH_DET_NOTIF_POP)
	testing.expect_value(t, app.popovers[3].anchor_id, ID_HDR_OVERFLOW_BTN)
	app.ch_det.notif_menu_open = false

	// Route 2: Pinned Messages opens Pins panel.
	app.hdr.overflow_open = true
	testing.expect(t, on_popover(app, {popover_id = ID_HDR_OVERFLOW_POP, kind = .Accept, item_id = ID_HDR_OVERFLOW_PINS, has_item = true}))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Pins)

	// Route 3: Channel Details opens Channel Details panel.
	app.hdr.overflow_open = true
	testing.expect(t, on_popover(app, {popover_id = ID_HDR_OVERFLOW_POP, kind = .Accept, item_id = ID_HDR_OVERFLOW_DETAILS, has_item = true}))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Channel_Details)

	// Clicking scrim closes the overlay drawer!
	testing.expect(t, on_handle(app, ID_HDR_DRAWER_SCRIM_BTN, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.None)
}

@(test)
test_narrow_auto_collapse_and_sidebar_toggle :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := hr_make_test_app()
	defer hr_destroy_test_app(app)

	// Narrow 720x800 auto-collapses sidebar and exposes ID_HDR_SIDEBAR_BTN at far left.
	app.hdr.test_win_w = 720
	app.hdr.test_win_h = 800
	canvas := build_canvas(app)

	has_sidebar := false
	side_btn_idx := -1
	side_icon_idx := -1
	for el, idx in canvas.elements {
		if el.info.id == ID_BG_SIDEBAR { has_sidebar = true }
		if el.info.id == ID_HDR_SIDEBAR_BTN { side_btn_idx = idx }
		if el.info.id == ID_HDR_SIDEBAR_ICON { side_icon_idx = idx }
	}
	testing.expect(t, !has_sidebar)
	testing.expect(t, side_btn_idx >= 0)
	testing.expect(t, side_icon_idx >= 0)
	testing.expect(t, side_icon_idx < side_btn_idx) // Icon strictly underneath clickable button!

	// Clicking sidebar toggle opens sidebar via narrow_sidebar_override & activates overflow.
	testing.expect(t, on_handle(app, ID_HDR_SIDEBAR_BTN, .Activate))
	testing.expect(t, app.hdr.narrow_sidebar_override)
	canvas_open := build_canvas(app)
	has_sidebar_open := false
	for el in canvas_open.elements {
		if el.info.id == ID_BG_SIDEBAR { has_sidebar_open = true; break }
	}
	testing.expect(t, has_sidebar_open)
	testing.expect(t, app.hdr.overflow_active)

	// Widening back to 1280px auto-resets narrow_sidebar_override and hides toggle button.
	app.hdr.test_win_w = 1280
	canvas_wide := build_canvas(app)
	testing.expect(t, !app.hdr.narrow_sidebar_override)
	has_toggle_wide := false
	for el in canvas_wide.elements {
		if el.info.id == ID_HDR_SIDEBAR_BTN { has_toggle_wide = true; break }
	}
	testing.expect(t, !has_toggle_wide)
}
