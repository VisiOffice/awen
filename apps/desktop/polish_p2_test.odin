#+test
package main

import "core:strings"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

@(private = "file")
p2_make_test_app :: proc() -> ^Desktop_App {
	app := new(Desktop_App)
	client.state_init(&app.client_state)
	app.jobs = make([dynamic]Net_Job)
	app.search_hits = make([dynamic]protocol.Search_Hit)
	app.timeline_items = make([dynamic]Timeline_Item)
	app.timeline_id_to_idx = make(map[dagda.Object_Id]int)
	app.timeline_row_had_footer = make(map[dagda.Object_Id]bool)
	app.pending_attachments = make([dynamic]Pending_Attachment)
	admin_ext_init(app)
	init_schedule_forward_drafts(app)
	init_preferences(app)
	app.drafts_persist_disabled = true
	app.prefs.persist_disabled = true
	init_menus_and_actions(app)
	apply_scheme(app, .Dark)

	app.editable_targets = {
		ID_SIGNIN_SERVER_FLD,
		ID_SIGNIN_TOKEN_FLD,
		ID_COMPOSER_FIELD,
		ID_THREAD_FIELD,
		ID_SEARCH_FIELD,
		ID_AGENT_HANDLE_FLD,
		ID_AGENT_NAME_FLD,
		ID_WS_NAME_FLD,
		ID_NEW_CH_NAME_FLD,
		ID_NEW_CH_TOPIC_FLD,
		ID_NEW_DM_FILTER_FLD,
		ID_CEMOJI_SLUG_FLD,
		ID_CH_DET_NAME_FLD,
		ID_CH_DET_TOPIC_FLD,
		ID_STATUS_EMOJI_FLD,
		ID_STATUS_TEXT_FLD,
		ID_REM_TEXT_FLD,
		ID_SCHED_BODY_FLD,
		ID_SCHED_MINS_FLD,
		ID_FWD_NOTE_FLD,
		ID_PREFS_NOTIF_KEYWORDS_FLD,
		ID_DRAFT_EDIT_FLD,
		ID_SPAWN_INSTR_FLD,
		ID_AG_SET_INSTR_FLD,
		ID_AG_SET_MODEL_FLD,
		ID_AG_SET_BUDGET_FLD,
		ID_AG_SET_AUTO_SCHED_FLD,
		ID_AG_SET_AUTO_TZ_FLD,
		ID_AG_SET_AUTO_PROMPT_FLD,
	}
	app.placeholders[2] = {id = ID_COMPOSER_FIELD, text = "Message #general"}
	app.placeholders[3] = {id = ID_THREAD_FIELD, text = "Reply in thread…"}
	sync_composer_field_colors(app)

	app.signed_in = true
	app.composer_dismiss = -1
	app.ac_token_at = -1
	app.client_state.has_me = true
	app.client_state.me = {
		id           = "u1",
		kind         = "human",
		handle       = "alice",
		display_name = "Alice Chen",
		status       = "active",
	}
	app.client_state.active_workspace_id = "ws1"
	append(&app.client_state.workspaces, protocol.Workspace{
		id   = "ws1",
		slug = "acme",
		name = "Acme Studio",
		role = "owner",
	})
	append(&app.client_state.actors, app.client_state.me)
	append(&app.client_state.actors, protocol.Actor{
		id           = "u2",
		kind         = "human",
		handle       = "bob",
		display_name = "Bob Rivera",
		status       = "active",
	})
	app.client_state.online_actor_ids["u1"] = true
	app.client_state.online_actor_ids["u2"] = true

	append(&app.client_state.channels, protocol.Channel{
		id = "ch1", workspace_id = "ws1", kind = "public", name = "general",
	})
	append(&app.client_state.channels, protocol.Channel{
		id = "ch2", workspace_id = "ws1", kind = "public", name = "engineering",
	})
	app.client_state.active_channel_id = "ch1"

	// Populate 3 messages:
	//   m1: non-grouped, saved, with reaction + thread replies + inline link + unfurl + attachment
	//   m2: grouped continuation from same author within 60s, saved
	//   m3: non-grouped, unsaved
	unfurls := make([]protocol.Link_Unfurl, 1)
	unfurls[0] = {
		url   = "https://awen.dev/docs",
		title = "Awen Desktop Docs",
	}
	atts := make([]protocol.Attachment, 1)
	atts[0] = {
		id        = "att1",
		filename  = "spec.pdf",
		mime_type = "application/pdf",
		byte_size = 4200,
	}

	msgs := make([dynamic]protocol.Message)
	append(&msgs, protocol.Message{
		id          = "m1",
		channel_id  = "ch1",
		author_id   = "u2",
		body        = "Check #engineering and @alice at https://awen.dev/docs",
		reply_count = 2,
		created_at  = 1797422400,
		seq         = 1,
		unfurls     = unfurls,
		attachments = atts,
	})
	append(&msgs, protocol.Message{
		id         = "m2",
		channel_id = "ch1",
		author_id  = "u2",
		body       = "Follow-up grouped saved note",
		created_at = 1797422460,
		seq        = 2,
	})
	append(&msgs, protocol.Message{
		id         = "m3",
		channel_id = "ch1",
		author_id  = "u1",
		body       = "Regular unsaved reply",
		created_at = 1797422520,
		seq        = 3,
	})
	app.client_state.messages_by_channel["ch1"] = msgs
	app.client_state.bookmarked_message_ids["m1"] = true
	app.client_state.bookmarked_message_ids["m2"] = true

	rx := make([dynamic]protocol.Reaction)
	append(&rx, protocol.Reaction{message_id = "m1", actor_id = "u1", emoji = "🚀"})
	app.client_state.reactions_by_msg["m1"] = rx

	return app
}

@(private = "file")
p2_destroy_test_app :: proc(app: ^Desktop_App) {
	if msgs, ok := app.client_state.messages_by_channel["ch1"]; ok {
		for m in msgs {
			if len(m.unfurls) > 0 { delete(m.unfurls) }
			if len(m.attachments) > 0 { delete(m.attachments) }
		}
	}
	for j in app.jobs {
		if j.str1 != "" { delete(j.str1) }
		if j.str2 != "" { delete(j.str2) }
		if j.str3 != "" { delete(j.str3) }
		for k in 0 ..< min(j.att_count, MAX_PENDING_ATTACHMENTS) {
			if j.att_ids[k] != "" { delete(j.att_ids[k]) }
		}
	}
	clear(&app.jobs)
	admin_ext_destroy(app)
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
p2_rects_overlap :: proc(a, b: dagda.Rect) -> bool {
	return a.x < b.x + b.width && a.x + a.width > b.x && a.y < b.y + b.height && a.y + a.height > b.y
}

@(private = "file")
p2_find_el :: proc(canvas: dagda.Canvas, id: dagda.Object_Id) -> (el: dagda.Canvas_Element, idx: int, ok: bool) {
	for e, i in canvas.elements {
		if e.info.id == id {
			return e, i, true
		}
	}
	return {}, -1, false
}

@(private = "file")
p2_find_graphic :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> (g: sdlhost.Graphic, ok: bool) {
	for entry in app.graphics {
		if entry.id == id {
			return entry, true
		}
	}
	return {}, false
}

@(test)
test_p2_transitions_registration_and_reduced_motion :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := p2_make_test_app()
	defer p2_destroy_test_app(app)

	// 1. All reserved ID_POLISH_* constants must reside strictly in 4_900 .. 4_999.
	polish_ids := [?]dagda.Object_Id{
		ID_POLISH_THREAD_CARD,
		ID_POLISH_TH_BCAST_BG,
		ID_POLISH_TH_BCAST_BOX,
		ID_POLISH_TH_BCAST_CHK,
		ID_POLISH_TH_BCAST_LBL,
		ID_POLISH_TH_SEND_BG,
		ID_POLISH_TH_SEND_ICON,
		ID_POLISH_MSG_SAVED_ICON_BASE,
		ID_POLISH_MSG_SAVED_ICON_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS - 1),
	}
	for id in polish_ids {
		testing.expectf(t, id >= 4_900 && id <= 4_999, "ID_POLISH_* %d must stay within 4_900..4_999", id)
	}

	// 2. Verify all 5 transition specs are registered with valid IDs and crisp short ease-out curves.
	expected_ids := [NUM_UI_TRANSITIONS]dagda.Object_Id{
		ID_BG_RIGHT,
		ID_HDR_DRAWER_SCRIM_BG,
		ID_PREFS_CARD,
		ID_PREFS_SCRIM,
		ID_MSG_PILL_BG,
	}
	for exp, i in expected_ids {
		tr := app.polish.transitions[i]
		testing.expect_value(t, tr.id, exp)
		testing.expect_value(t, tr.curve.kind, dagda.Transition_Curve_Kind.Ease_Out)
		testing.expectf(t, tr.curve.duration_ms >= 80 && tr.curve.duration_ms <= 150, "transition %d duration %.1fms should be short (80..150ms)", i, tr.curve.duration_ms)
		testing.expect(t, .Opacity in tr.properties, "transition should support smooth opacity fades")

		// Reduced-motion evaluation must snap immediately to (1.0, true).
		prog_rm, done_rm := dagda.transition_eval_duration(tr.curve, 10, reduced_motion = true)
		testing.expect_value(t, prog_rm, f32(1))
		testing.expect(t, done_rm, "reduced_motion must snap transitions immediately")

		// Normal evaluation at midpoint must be strictly in (0, 1) and not yet done.
		prog_mid, done_mid := dagda.transition_eval_duration(tr.curve, tr.curve.duration_ms * 0.5, reduced_motion = false)
		testing.expect(t, prog_mid > 0.5 && prog_mid < 1.0 && !done_mid, "ease-out midpoint should be ahead of linear and in progress")
	}
}

@(test)
test_p2_unified_thread_composer_parity_and_hit_testing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := p2_make_test_app()
	defer p2_destroy_test_app(app)

	app.right_panel = .Thread
	app.client_state.active_thread_root_id = "m1"

	// 1. Both ID_COMPOSER_FIELD and ID_THREAD_FIELD have transparent background & border in composer_field_colors.
	testing.expect_value(t, len(app.composer_field_colors), 2)
	testing.expect_value(t, app.composer_field_colors[0].id, ID_COMPOSER_FIELD)
	testing.expect_value(t, app.composer_field_colors[1].id, ID_THREAD_FIELD)
	bg_col, has_bg := app.composer_field_colors[1].background.?
	bd_col, has_bd := app.composer_field_colors[1].border.?
	testing.expect(t, has_bg && bg_col.a == 0)
	testing.expect(t, has_bd && bd_col.a == 0)

	// 2. Empty state: muted Send button, unchecked broadcast pill ("Also send to #general"), unfocused card border.
	app.thread_text = ""
	app.thread_broadcast = false
	c_idle := build_canvas(app)

	card_el, _, ok_card := p2_find_el(c_idle, ID_POLISH_THREAD_CARD)
	fld_el, _, ok_fld := p2_find_el(c_idle, ID_THREAD_FIELD)
	bcast_btn, bcast_btn_idx, ok_bb := p2_find_el(c_idle, ID_THREAD_BROADCAST)
	bcast_lbl, bcast_lbl_idx, ok_bl := p2_find_el(c_idle, ID_POLISH_TH_BCAST_LBL)
	send_btn, send_btn_idx, ok_sb := p2_find_el(c_idle, ID_THREAD_SEND)
	_, send_icon_idx, ok_si := p2_find_el(c_idle, ID_POLISH_TH_SEND_ICON)
	testing.expect(t, ok_card && ok_fld && ok_bb && ok_bl && ok_sb && ok_si)

	testing.expect_value(t, bcast_lbl.text, "Also send to #general")
	testing.expect(t, bcast_lbl_idx < bcast_btn_idx, "broadcast label must be emitted BEFORE clickable button")
	testing.expect(t, send_icon_idx < send_btn_idx, "send icon must be emitted BEFORE clickable button")
	testing.expect(t, fld_el.bounds.y >= card_el.bounds.y && bcast_btn.bounds.y >= fld_el.bounds.y, "input sits above integrated bottom row inside card")

	g_card_idle, _ := p2_find_graphic(app, ID_POLISH_THREAD_CARD)
	g_send_idle, _ := p2_find_graphic(app, ID_POLISH_TH_SEND_BG)
	g_sico_idle, _ := p2_find_graphic(app, ID_POLISH_TH_SEND_ICON)
	testing.expect_value(t, g_card_idle.corner_radius, THREAD_COMP_CARD_RADIUS)
	testing.expect_value(t, g_card_idle.fill, app.theme.bg_surface)
	testing.expect_value(t, g_card_idle.stroke, app.theme.border)
	testing.expect_value(t, g_send_idle.fill, app.theme.bg_card)
	testing.expect_value(t, g_sico_idle.image_tint, app.theme.text_muted)

	// 3. Focus ID_THREAD_FIELD + type text + toggle broadcast -> accent card border, vibrant Send, checked pill with ✓.
	testing.expect(t, on_text_selection(app, {active = true, id = ID_THREAD_FIELD}))
	testing.expect(t, app.polish.thread_focused)
	testing.expect(t, on_handle(app, ID_THREAD_BROADCAST, .Activate))
	testing.expect(t, app.thread_broadcast)
	copy(app.thread_buf[:], "Looks great, shipping now!")
	app.thread_text = string(app.thread_buf[:len("Looks great, shipping now!")])

	c_act := build_canvas(app)
	testing.expect_value(t, app.palette.field_focus_border, app.tokens.accent)
	g_card_act, _ := p2_find_graphic(app, ID_POLISH_THREAD_CARD)
	g_send_act, _ := p2_find_graphic(app, ID_POLISH_TH_SEND_BG)
	g_sico_act, _ := p2_find_graphic(app, ID_POLISH_TH_SEND_ICON)
	g_bbox_act, _ := p2_find_graphic(app, ID_POLISH_TH_BCAST_BOX)
	_, chk_idx, ok_chk := p2_find_el(c_act, ID_POLISH_TH_BCAST_CHK)
	bcast_btn2, bcast_btn2_idx, _ := p2_find_el(c_act, ID_THREAD_BROADCAST)
	send_btn2, send_btn2_idx, _ := p2_find_el(c_act, ID_THREAD_SEND)

	testing.expect_value(t, g_card_act.stroke, app.theme.accent)
	testing.expect_value(t, g_send_act.fill, app.theme.accent)
	testing.expect_value(t, g_sico_act.image_tint, dagda.Color{255, 255, 255, 255})
	testing.expect_value(t, g_bbox_act.fill, app.theme.accent)
	testing.expect(t, ok_chk && chk_idx < bcast_btn2_idx, "checkmark must render BEFORE ID_THREAD_BROADCAST button")

	// 4. Strict Dagda hit-testing invariant: ZERO .Image/.Label/.Rectangle drawn AFTER either thread button overlapping it!
	for i in bcast_btn2_idx + 1 ..< len(c_act.elements) {
		later := c_act.elements[i]
		if later.kind == .Image || later.kind == .Label || later.kind == .Rectangle {
			testing.expectf(t, !p2_rects_overlap(bcast_btn2.bounds, later.bounds), "element %v overlaps ID_THREAD_BROADCAST after button", later.info.id)
		}
	}
	for i in send_btn2_idx + 1 ..< len(c_act.elements) {
		later := c_act.elements[i]
		if later.kind == .Image || later.kind == .Label || later.kind == .Rectangle {
			testing.expectf(t, !p2_rects_overlap(send_btn2.bounds, later.bounds), "element %v overlaps ID_THREAD_SEND after button", later.info.id)
		}
	}
}

@(test)
test_p2_saved_message_indicator_at_rest_clean_grouped_and_compact :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := p2_make_test_app()
	defer p2_destroy_test_app(app)

	// 1. Clean mode at rest (zero hover):
	//    - m1 (slot 0, non-grouped, saved) -> meta contains "· Saved" AND saved bookmark SVG emitted
	//    - m2 (slot 1, grouped, saved)     -> left-gutter saved bookmark SVG emitted at rest
	//    - m3 (slot 2, non-grouped, unsaved) -> neither "· Saved" nor bookmark SVG
	app.prefs.data.density = .Clean
	app.hovered_msg_id = ""
	c_clean := build_canvas(app)

	meta0, _, ok_m0 := p2_find_el(c_clean, ID_MSG_CARD_BASE + 5)
	meta2, _, ok_m2 := p2_find_el(c_clean, ID_MSG_CARD_BASE + 2 * 12 + 5)
	saved0, _, ok_s0 := p2_find_el(c_clean, ID_POLISH_MSG_SAVED_ICON_BASE + 0)
	saved1, _, ok_s1 := p2_find_el(c_clean, ID_POLISH_MSG_SAVED_ICON_BASE + 1)
	_, _, ok_s2 := p2_find_el(c_clean, ID_POLISH_MSG_SAVED_ICON_BASE + 2)

	testing.expect(t, ok_m0 && ok_m2)
	testing.expect(t, strings.contains(meta0.text, "· Saved"), "saved clean non-grouped meta must include '· Saved' at rest")
	testing.expect(t, !strings.contains(meta2.text, "Saved"), "unsaved message meta must not show Saved")
	testing.expect(t, ok_s0 && saved0.kind == .Image, "saved clean non-grouped row emits bookmark icon at rest")
	testing.expect(t, ok_s1 && saved1.kind == .Image && saved1.bounds.x < 68, "saved grouped row emits subtle left-gutter bookmark icon at rest")
	testing.expect(t, !ok_s2, "unsaved row must not emit saved bookmark icon")

	g_s0, has_gs0 := p2_find_graphic(app, ID_POLISH_MSG_SAVED_ICON_BASE + 0)
	testing.expect(t, has_gs0 && g_s0.image_id == IMG_ICON_LATER)
	testing.expect_value(t, g_s0.image_tint, app.theme.accent_hover)

	// 2. Compact mode at rest: saved rows emit compact left-margin bookmark icon without changing measured row height.
	app.prefs.data.density = .Compact
	c_comp := build_canvas(app)
	cs0, _, ok_cs0 := p2_find_el(c_comp, ID_POLISH_MSG_SAVED_ICON_BASE + 0)
	cs1, _, ok_cs1 := p2_find_el(c_comp, ID_POLISH_MSG_SAVED_ICON_BASE + 1)
	_, _, ok_cs2 := p2_find_el(c_comp, ID_POLISH_MSG_SAVED_ICON_BASE + 2)
	testing.expect(t, ok_cs0 && cs0.bounds.x < 20, "saved compact row 0 shows bookmark icon cleanly left of timestamp")
	testing.expect(t, ok_cs1 && cs1.bounds.x < 20, "saved compact row 1 shows bookmark icon cleanly left of timestamp")
	testing.expect(t, !ok_cs2, "unsaved compact row 2 does not show bookmark icon")

	// Row height measurement must stay identical whether saved or unsaved (inline / gutter placement).
	h_saved, _ := vlist_measure_row(app, 0, app.timeline_items[0].row_id)
	app.timeline_items[0].is_saved = false
	h_unsaved, _ := vlist_measure_row(app, 0, app.timeline_items[0].row_id)
	testing.expect_value(t, h_saved, h_unsaved)
}

@(test)
test_p2_keyboard_focus_reveal_and_pointer_cursor_audit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := p2_make_test_app()
	defer p2_destroy_test_app(app)

	app.right_panel = .Thread
	app.client_state.active_thread_root_id = "m1"
	_ = build_canvas(app)

	// --- Part A: Keyboard Focus Reveal (on_focus_change) ---
	testing.expect_value(t, app.hovered_msg_id, "")
	testing.expect(t, !app.msg_pill.pill_visible)

	// 1. Focus moves onto row 0's avatar button -> reveals row highlight + floating pill!
	testing.expect(t, on_focus_change(app, {id = ID_MSG_HOVER_AVATAR_BASE + 0, entered = true}))
	testing.expect_value(t, app.hovered_msg_id, "m1")
	c_rev := build_canvas(app)
	testing.expect(t, app.msg_pill.pill_visible, "floating hover pill must appear when message avatar gets keyboard focus")
	_, _, has_pill_bg := p2_find_el(c_rev, ID_MSG_PILL_BG)
	testing.expect(t, has_pill_bg)

	// 2. Tab moves from avatar button -> hover pill React button (Dagda fires leave old, enter new).
	_ = on_focus_change(app, {id = ID_MSG_HOVER_AVATAR_BASE + 0, entered = false})
	_ = on_focus_change(app, {id = ID_MSG_PILL_REACT_BTN, entered = true})
	testing.expect_value(t, app.hovered_msg_id, "m1")

	// 3. Focus moves onto row 0's reaction pill or thread preview bar -> still reveals m1.
	_ = on_focus_change(app, {id = ID_MSG_PILL_REACT_BTN, entered = false})
	_ = on_focus_change(app, {id = ID_THREAD_PILL_BASE + 0, entered = true})
	testing.expect_value(t, app.hovered_msg_id, "m1")

	// 4. Focus leaves timeline to composer -> cleanly hides highlight & floating pill.
	_ = on_focus_change(app, {id = ID_THREAD_PILL_BASE + 0, entered = false})
	_ = on_focus_change(app, {id = ID_COMPOSER_FIELD, entered = true})
	testing.expect_value(t, app.hovered_msg_id, "")
	_ = build_canvas(app)
	testing.expect(t, !app.msg_pill.pill_visible, "pill must clear cleanly when focus leaves timeline")

	// --- Part B: Pointer Cursor Audit (on_pointer_shape) ---
	// Re-reveal pill briefly so pill buttons are present in current frame.
	_ = on_focus_change(app, {id = ID_MSG_HOVER_AVATAR_BASE + 0, entered = true})
	_ = build_canvas(app)

	// Buttons -> .Hand
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_SIDEBAR_CH_BASE + 0}), sdlhost.Pointer_Shape.Hand)
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_SIDE_SEC_CHANNELS_BTN}), sdlhost.Pointer_Shape.Hand)
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_MSG_HOVER_AVATAR_BASE + 0}), sdlhost.Pointer_Shape.Hand)
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_MSG_PILL_REACT_BTN}), sdlhost.Pointer_Shape.Hand)
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_THREAD_PILL_BASE + 0}), sdlhost.Pointer_Shape.Hand)
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_RX_PILL_BASE + 0}), sdlhost.Pointer_Shape.Hand)
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_MSG_ATT_BASE + 1}), sdlhost.Pointer_Shape.Hand)
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_THREAD_SEND}), sdlhost.Pointer_Shape.Hand)
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_THREAD_BROADCAST}), sdlhost.Pointer_Shape.Hand)

	// Author name label & Unfurl card -> .Hand
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_MSG_CARD_BASE + 4}), sdlhost.Pointer_Shape.Hand)
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_MSG_CARD_BASE + 7}), sdlhost.Pointer_Shape.Hand)
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_MSG_CARD_BASE + 9}), sdlhost.Pointer_Shape.Hand)

	// Editable fields -> .Text
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_COMPOSER_FIELD}), sdlhost.Pointer_Shape.Text)
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_THREAD_FIELD}), sdlhost.Pointer_Shape.Text)

	// Selectable message body with inline links -> .Auto (Dagda resolves .Hand on links, .Text on selectable prose)
	body0_id := ID_MSG_CARD_BASE + 6
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = body0_id}), sdlhost.Pointer_Shape.Auto)
	body_is_selectable := false
	for sid in app.selectable_targets {
		if sid == body0_id {
			body_is_selectable = true
			break
		}
	}
	testing.expect(t, body_is_selectable, "message body must be selectable for I-beam cursor")

	// Empty background & container rects -> .Default
	testing.expect_value(t, on_pointer_shape(app, {has_target = false}), sdlhost.Pointer_Shape.Default)
	testing.expect_value(t, on_pointer_shape(app, {has_target = true, target_id = ID_BG_MAIN}), sdlhost.Pointer_Shape.Default)
}

@(test)
test_p2_active_sidebar_channel_pill_alignment_and_tint :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := p2_make_test_app()
	defer p2_destroy_test_app(app)

	canvas := build_canvas(app)

	// Slot 0 is active `# general`; Slot 1 is inactive `# engineering`.
	bar_el, _, ok_bar := p2_find_el(canvas, ID_ACTIVE_CH_BAR)
	ch0_btn, _, ok_ch0 := p2_find_el(canvas, ID_SIDEBAR_CH_BASE + 0)
	hash0_el, _, ok_h0 := p2_find_el(canvas, ID_SIDEBAR_LOCK_BASE + 0)
	ch1_btn, _, ok_ch1 := p2_find_el(canvas, ID_SIDEBAR_CH_BASE + 1)
	hash1_el, _, ok_h1 := p2_find_el(canvas, ID_SIDEBAR_LOCK_BASE + 1)
	testing.expect(t, ok_bar && ok_ch0 && ok_h0 && ok_ch1 && ok_h1)

	// 1. Active left bar tucked cleanly inside rounded pill bounds (inset 1px from left, 6px top/bottom).
	testing.expect_value(t, bar_el.bounds.x, ch0_btn.bounds.x + 1)
	testing.expect_value(t, bar_el.bounds.y, ch0_btn.bounds.y + 6)
	testing.expect_value(t, bar_el.bounds.width, f32(3))
	testing.expect_value(t, bar_el.bounds.height, f32(18))
	testing.expect(t, bar_el.bounds.y + bar_el.bounds.height <= ch0_btn.bounds.y + ch0_btn.bounds.height - 6)

	g_bar, has_gbar := p2_find_graphic(app, ID_ACTIVE_CH_BAR)
	testing.expect(t, has_gbar)
	testing.expect_value(t, g_bar.corner_radius, f32(1.5))

	// 2. Active # hash icon aligned optically with 14px bold label (sy + 9) and tinted bright t.text_primary.
	testing.expect_value(t, hash0_el.bounds.y, ch0_btn.bounds.y + 9)
	testing.expect_value(t, hash1_el.bounds.y, ch1_btn.bounds.y + 9)

	g_h0, has_gh0 := p2_find_graphic(app, ID_SIDEBAR_LOCK_BASE + 0)
	g_h1, has_gh1 := p2_find_graphic(app, ID_SIDEBAR_LOCK_BASE + 1)
	testing.expect(t, has_gh0 && has_gh1)
	testing.expect_value(t, g_h0.image_id, IMG_ICON_HASH)
	testing.expect_value(t, g_h0.image_tint, app.theme.text_primary)
	testing.expect_value(t, g_h1.image_tint, app.theme.text_secondary)
}

@(test)
test_timeline_short_history_is_bottom_anchored :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := p2_make_test_app()
	defer p2_destroy_test_app(app)

	// Three messages fill a fraction of the viewport. Like Slack/Discord, they
	// must sit just above the composer, not under the header.
	c := build_canvas(app)
	first_meta, _, ok_first := p2_find_el(c, ID_MSG_CARD_BASE + 5)
	last_body, _, ok_last := p2_find_el(c, ID_MSG_CARD_BASE + 2 * 12 + 6)
	composer, _, ok_comp := p2_find_el(c, ID_COMPOSER_FIELD)
	testing.expect(t, ok_first && ok_last && ok_comp)

	// Row bounds are in timeline content coordinates (0 = top of the viewport).
	scroll := app.scroll_containers[0]
	testing.expect_value(t, scroll.id, ID_SCROLL_TIMELINE)
	last_bottom := last_body.bounds.y + last_body.bounds.height
	gap := scroll.viewport.height - last_bottom
	testing.expectf(t, gap >= 0 && gap < 40, "last message must sit at the bottom of the timeline (gap %v)", gap)
	testing.expectf(t, first_meta.bounds.y > 200, "short history leaves the empty space above it (first row at %v)", first_meta.bounds.y)
	testing.expect(t, scroll.viewport.y + scroll.viewport.height <= composer.bounds.y, "the timeline never overlaps the composer")
}

@(test)
test_dagda_v019_field_styles_and_hover_change :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := p2_make_test_app()
	defer p2_destroy_test_app(app)

	init_desktop_field_styles(app)
	found_comp, found_thread, found_signin := false, false, false
	for fs in app.field_styles {
		if fs.id == ID_COMPOSER_FIELD {
			found_comp = true
			box, has_box := fs.box.?
			rad, has_rad := fs.corner_radius.?
			testing.expect(t, has_box && box == .None, "composer field must use borderless Field_Box.None")
			testing.expect(t, has_rad && rad == 8, "composer field must set corner_radius = 8")
		} else if fs.id == ID_THREAD_FIELD {
			found_thread = true
			box, has_box := fs.box.?
			testing.expect(t, has_box && box == .None, "thread field must use borderless Field_Box.None")
		} else if fs.id == ID_SIGNIN_SERVER_FLD {
			found_signin = true
			rad, has_rad := fs.corner_radius.?
			testing.expect(t, has_rad && rad == 8, "standalone fields must set corner_radius = 8")
			testing.expect(t, fs.box == nil, "standalone fields must keep default Field_Box.Box")
		}
	}
	testing.expect(t, found_comp && found_thread && found_signin)

	// Build timeline so visible row hover slots are populated.
	_ = build_canvas(app)
	testing.expect(t, app.msg_pill.vis_count >= 2)
	row0 := app.msg_pill.vis_row_ids[0]
	mid0 := app.msg_pill.vis_msg_ids[0]
	row1 := app.msg_pill.vis_row_ids[1]
	mid1 := app.msg_pill.vis_msg_ids[1]

	// 1. Entering row 0 via on_hover_change reveals pill for row 0.
	ch0 := sdlhost.Hover_Change{has_target = true, target_id = row0, stack_len = 1}
	ch0.stack[0] = row0
	testing.expect(t, on_hover_change(app, ch0))
	testing.expect_value(t, app.hovered_msg_id, mid0)

	// 2. Same row fires no rebuild.
	testing.expect(t, !on_hover_change(app, ch0))

	// 3. Moving to row 1 switches hovered message cleanly.
	ch1 := sdlhost.Hover_Change{has_target = true, target_id = row1, stack_len = 1}
	ch1.stack[0] = row1
	testing.expect(t, on_hover_change(app, ch1))
	testing.expect_value(t, app.hovered_msg_id, mid1)

	// 4. Leaving window / touch clear (`has_target = false`) clears hover cleanly.
	ch_leave := sdlhost.Hover_Change{has_target = false, stack_len = 0}
	testing.expect(t, on_hover_change(app, ch_leave))
	testing.expect_value(t, app.hovered_msg_id, "")
	testing.expect(t, !on_hover_change(app, ch_leave))
}
