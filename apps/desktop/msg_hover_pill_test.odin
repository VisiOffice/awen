#+test
package main

import "core:strings"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

@(private = "file")
mhp_test_free_jobs :: proc(app: ^Desktop_App) {
	for j in app.jobs {
		if j.str1 != "" { delete(j.str1) }
		if j.str2 != "" { delete(j.str2) }
		if j.str3 != "" { delete(j.str3) }
		for k in 0 ..< j.att_count {
			if j.att_ids[k] != "" { delete(j.att_ids[k]) }
		}
	}
	clear(&app.jobs)
}

@(private = "file")
mhp_make_test_app :: proc() -> ^Desktop_App {
	app := new(Desktop_App)
	client.state_init(&app.client_state)
	app.jobs = make([dynamic]Net_Job)
	app.search_hits = make([dynamic]protocol.Search_Hit)
	app.timeline_items = make([dynamic]Timeline_Item)
	app.timeline_id_to_idx = make(map[dagda.Object_Id]int)
	app.timeline_row_had_footer = make(map[dagda.Object_Id]bool)
	app.pending_attachments = make([dynamic]Pending_Attachment)
	init_schedule_forward_drafts(app)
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
		status_emoji = "☕",
		status_text  = "Coffee break",
	})
	append(&app.client_state.actors, protocol.Actor{
		id           = "u3",
		kind         = "agent",
		handle       = "codex-bot",
		display_name = "Codex Bot",
		status       = "active",
	})
	app.client_state.online_actor_ids["u1"] = true
	app.client_state.online_actor_ids["u2"] = true

	append(&app.client_state.channels, protocol.Channel{
		id           = "ch1",
		workspace_id = "ws1",
		kind         = "public",
		name         = "general",
	})
	app.client_state.active_channel_id = "ch1"

	msgs := make([dynamic]protocol.Message)
	append(&msgs, protocol.Message{
		id          = "msg1",
		channel_id  = "ch1",
		author_id   = "u1",
		body        = "Shipping the new hover action pill today!",
		reply_count = 2,
		created_at  = 1797422400,
	})
	append(&msgs, protocol.Message{
		id         = "msg2",
		channel_id = "ch1",
		author_id  = "u2",
		body       = "Looks super clean without permanent clutter!",
		created_at = 1797422500,
	})
	append(&msgs, protocol.Message{
		id         = "msg3",
		channel_id = "ch1",
		author_id  = "u3",
		body       = "All tests verified green.",
		created_at = 1797422600,
	})
	app.client_state.messages_by_channel["ch1"] = msgs

	return app
}

@(private = "file")
mhp_destroy_test_app :: proc(app: ^Desktop_App) {
	mhp_test_free_jobs(app)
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
mhp_rects_overlap :: proc(a, b: dagda.Rect) -> bool {
	return a.x < b.x + b.width && a.x + a.width > b.x && a.y < b.y + b.height && a.y + a.height > b.y
}

@(test)
test_resting_timeline_hides_all_message_actions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := mhp_make_test_app()
	defer mhp_destroy_test_app(app)

	canvas := build_canvas(app)
	seen := make(map[dagda.Object_Id]bool, len(canvas.elements), context.temp_allocator)
	for el in canvas.elements {
		testing.expectf(t, !(el.info.id in seen), "duplicate Object_Id %d (%s)", el.info.id, el.info.role)
		seen[el.info.id] = true
		testing.expectf(t, !is_msg_pill_element(el.info.id), "resting timeline must not emit pill element %d (%s)", el.info.id, el.info.role)
		testing.expectf(
			t,
			!(el.info.id >= ID_MSG_ACTION_BASE && el.info.id < ID_MSG_ACTION_BASE + 512),
			"resting timeline must not emit legacy action button %d (%s)",
			el.info.id, el.info.role,
		)
		testing.expectf(
			t,
			!(el.info.id >= ID_MSG_EDIT_BASE && el.info.id < ID_MSG_LINK_BASE + 64),
			"resting timeline must not emit legacy edit/del/fwd/link button %d (%s)",
			el.info.id, el.info.role,
		)
	}
	testing.expect_value(t, app.msg_pill.pill_visible, false)
	testing.expect_value(t, app.popovers[4].anchor, dagda.Popover_Anchor.None)
}

@(test)
test_hover_tracking_zero_rebuild_and_pill_hit_order :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := mhp_make_test_app()
	defer mhp_destroy_test_app(app)

	_ = build_canvas(app)
	testing.expect_value(t, app.msg_pill.vis_count, 3)

	// 1. Hovering row 0 background triggers one rebuild and sets hovered_msg_id = "msg1".
	row0_id := app.msg_pill.vis_row_ids[0]
	testing.expect(t, handle_msg_hover(app, {has_target = true, target_id = row0_id}))
	testing.expect_value(t, app.hovered_msg_id, "msg1")

	// 2. Moving across elements inside the SAME row costs ZERO rebuilds!
	body0_id := ID_MSG_CARD_BASE + 6
	meta0_id := ID_MSG_CARD_BASE + 5
	rx0_id := ID_RX_PILL_BASE
	th0_id := ID_THREAD_PILL_BASE
	att0_id := ID_MSG_ATT_BASE
	testing.expect(t, !handle_msg_hover(app, {has_target = true, target_id = body0_id}))
	testing.expect(t, !handle_msg_hover(app, {has_target = true, target_id = meta0_id}))
	testing.expect(t, !handle_msg_hover(app, {has_target = true, target_id = rx0_id}))
	testing.expect(t, !handle_msg_hover(app, {has_target = true, target_id = th0_id}))
	testing.expect(t, !handle_msg_hover(app, {has_target = true, target_id = att0_id}))
	testing.expect_value(t, app.hovered_msg_id, "msg1")

	// 3. Rebuild canvas: verify pill card + 5 SVG icons UNDERNEATH transparent 28x28 .Buttons!
	canvas := build_canvas(app)
	testing.expect_value(t, app.msg_pill.pill_visible, true)
	testing.expect_value(t, app.msg_pill.pill_msg_id, "msg1")

	idx_of := make(map[dagda.Object_Id]int, len(canvas.elements), context.temp_allocator)
	for el, idx in canvas.elements {
		testing.expectf(t, !(el.info.id in idx_of), "duplicate Object_Id %d (%s)", el.info.id, el.info.role)
		idx_of[el.info.id] = idx
	}
	testing.expect(t, ID_MSG_PILL_BG in idx_of)

	Pair :: struct {
		icon: dagda.Object_Id,
		btn:  dagda.Object_Id,
	}
	pairs := [5]Pair{
		{ID_MSG_PILL_REACT_ICON,  ID_MSG_PILL_REACT_BTN},
		{ID_MSG_PILL_THREAD_ICON, ID_MSG_PILL_THREAD_BTN},
		{ID_MSG_PILL_FWD_ICON,    ID_MSG_PILL_FWD_BTN},
		{ID_MSG_PILL_SAVE_ICON,   ID_MSG_PILL_SAVE_BTN},
		{ID_MSG_PILL_MORE_ICON,   ID_MSG_PILL_MORE_BTN},
	}
	for p in pairs {
		icon_idx, has_icon := idx_of[p.icon]
		btn_idx, has_btn := idx_of[p.btn]
		testing.expect(t, has_icon)
		testing.expect(t, has_btn)
		// Critical Dagda hit-testing invariant: .Image MUST precede .Button so .Button hit-tests on top!
		testing.expectf(t, icon_idx < btn_idx, "icon %d (idx %d) must precede button %d (idx %d)", p.icon, icon_idx, p.btn, btn_idx)
		testing.expect_value(t, canvas.elements[icon_idx].kind, dagda.Element_Kind.Image)
		testing.expect_value(t, canvas.elements[btn_idx].kind, dagda.Element_Kind.Button)
		testing.expect_value(t, canvas.elements[btn_idx].bounds.width, MSG_PILL_BTN_SZ)
		testing.expect_value(t, canvas.elements[btn_idx].bounds.height, MSG_PILL_BTN_SZ)
		// Inactive pill button fill must have alpha 0 so icon underneath renders crisply.
		found_style := false
		for bs in app.button_styles {
			if bs.id == p.btn {
				found_style = true
				if fill, ok := bs.style.fill.?; ok {
					testing.expect_value(t, fill.a, u8(0))
				}
				break
			}
		}
		testing.expect(t, found_style)
	}

	// 4. Hovering pill background, buttons, and icons keeps hovered_msg_id locked with zero rebuilds.
	testing.expect(t, !handle_msg_hover(app, {has_target = true, target_id = ID_MSG_PILL_BG}))
	testing.expect(t, !handle_msg_hover(app, {has_target = true, target_id = ID_MSG_PILL_MORE_BTN}))
	testing.expect(t, !handle_msg_hover(app, {has_target = true, target_id = ID_MSG_PILL_REACT_ICON}))
	testing.expect_value(t, app.hovered_msg_id, "msg1")

	// 5. Row hover highlight tint differs from bg_main, while pinned keeps warm tint.
	dark := awen_dark_theme()
	light := awen_light_theme()
	testing.expect(t, msg_row_hover_bg(dark, false, true) != dark.bg_main)
	testing.expect(t, msg_row_hover_bg(light, false, true) != light.bg_main)
	testing.expect_value(t, msg_row_hover_bg(dark, true, true), msg_row_hover_bg(dark, true, false))

	// 6. Switching hover to row 1 triggers rebuild; leaving timeline clears hover.
	testing.expect(t, handle_msg_hover(app, {has_target = true, target_id = ID_MSG_CARD_BASE + 12 + 6}))
	testing.expect_value(t, app.hovered_msg_id, "msg2")
	testing.expect(t, handle_msg_hover(app, {has_target = false}))
	testing.expect_value(t, app.hovered_msg_id, "")
	testing.expect(t, !handle_msg_hover(app, {has_target = false}))
}

@(test)
test_more_menu_and_emoji_picker_keep_pill_open :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := mhp_make_test_app()
	defer mhp_destroy_test_app(app)

	_ = build_canvas(app)
	// Hover own message (msg1).
	_ = handle_msg_hover(app, {has_target = true, target_id = app.msg_pill.vis_row_ids[0]})
	_ = build_canvas(app)

	// Open More (⋮) menu on own message.
	testing.expect(t, handle_msg_hover_pill_click(app, ID_MSG_PILL_MORE_BTN))
	testing.expect(t, app.msg_more_menu_open)
	testing.expect_value(t, app.msg_popover_mode, Msg_Popover_Mode.More_Menu)

	_ = build_canvas(app)
	testing.expect_value(t, app.popovers[4].info.id, ID_MSG_MORE_POP)
	testing.expect_value(t, app.popovers[4].anchor_id, ID_MSG_PILL_MORE_BTN)
	testing.expect_value(t, len(app.popovers[4].items), 4)
	testing.expect_value(t, app.popovers[4].items[0], ID_MSG_MORE_EDIT)
	testing.expect_value(t, app.popovers[4].items[1], ID_MSG_MORE_PIN)
	testing.expect_value(t, app.popovers[4].items[2], ID_MSG_MORE_LINK)
	testing.expect_value(t, app.popovers[4].items[3], ID_MSG_MORE_DELETE)

	// Moving mouse outside while More menu is open keeps pill & menu open (zero rebuild).
	testing.expect(t, !handle_msg_hover(app, {has_target = false}))
	testing.expect_value(t, active_pill_msg_id(app), "msg1")

	// Accept Edit -> starts inline edit mode and closes More menu.
	testing.expect(t, handle_msg_hover_popover(app, {popover_id = ID_MSG_MORE_POP, kind = .Accept, item_id = ID_MSG_MORE_EDIT, has_item = true}))
	testing.expect(t, !app.msg_more_menu_open)
	testing.expect_value(t, app.editing_msg_id, "msg1")

	// Open More menu on peer message (msg2): Edit and Delete must NOT appear!
	_ = handle_msg_hover(app, {has_target = true, target_id = app.msg_pill.vis_row_ids[1]})
	_ = build_canvas(app)
	testing.expect(t, handle_msg_hover_pill_click(app, ID_MSG_PILL_MORE_BTN))
	_ = build_canvas(app)
	testing.expect_value(t, len(app.popovers[4].items), 2)
	testing.expect_value(t, app.popovers[4].items[0], ID_MSG_MORE_PIN)
	testing.expect_value(t, app.popovers[4].items[1], ID_MSG_MORE_LINK)

	// Accept Pin -> enqueues Pin_Message job.
	testing.expect(t, handle_msg_hover_popover(app, {popover_id = ID_MSG_MORE_POP, kind = .Accept, item_id = ID_MSG_MORE_PIN, has_item = true}))
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Pin_Message)
	testing.expect_value(t, app.jobs[0].str2, "msg2")
	testing.expect_value(t, app.jobs[0].flag, true)

	// Click React icon button -> opens Emoji Picker anchored to ID_MSG_PILL_REACT_BTN.
	testing.expect(t, handle_msg_hover_pill_click(app, ID_MSG_PILL_REACT_BTN))
	_ = build_canvas(app)
	testing.expect_value(t, app.popovers[1].info.id, ID_EMOJI_POP)
	testing.expect_value(t, app.popovers[1].anchor_id, ID_MSG_PILL_REACT_BTN)
	testing.expect(t, !handle_msg_hover(app, {has_target = false}))
	testing.expect_value(t, active_pill_msg_id(app), "msg2")
}

@(test)
test_user_profile_hover_card_presence_bridge_and_actions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := mhp_make_test_app()
	defer mhp_destroy_test_app(app)

	_ = build_canvas(app)

	// 1. Hover peer author name (Bob on row 1) -> opens User Profile Hover Card.
	bob_author_el := app.msg_pill.vis_author_el_ids[1]
	testing.expect(t, handle_msg_hover(app, {has_target = true, target_id = bob_author_el}))
	testing.expect_value(t, app.hovered_msg_id, "msg2")
	testing.expect_value(t, app.msg_popover_mode, Msg_Popover_Mode.Profile_Card)
	testing.expect_value(t, app.msg_pill.profile_actor_id, "u2")

	canvas := build_canvas(app)
	testing.expect_value(t, app.popovers[4].info.id, ID_PROFILE_CARD_POP)
	testing.expect_value(t, app.popovers[4].anchor_id, bob_author_el)

	found_msg_btn := false
	found_copy_btn := false
	found_status := ""
	found_pres := ""
	for el in canvas.elements {
		if el.info.id == ID_PROFILE_CARD_MSG_BTN  { found_msg_btn = true }
		if el.info.id == ID_PROFILE_CARD_COPY_BTN { found_copy_btn = true }
		if el.info.id == ID_PROFILE_CARD_STATUS   { found_status = el.text }
		if el.info.id == ID_PROFILE_CARD_PRES_LBL { found_pres = el.text }
	}
	testing.expect(t, found_msg_btn)
	testing.expect(t, found_copy_btn)
	testing.expect_value(t, found_pres, "Active")
	testing.expect(t, strings.contains(found_status, "Coffee break"))

	// Ensure no label or image overlaps Profile Card buttons.
	for btn in canvas.elements {
		if btn.info.id != ID_PROFILE_CARD_MSG_BTN && btn.info.id != ID_PROFILE_CARD_COPY_BTN {
			continue
		}
		for other in canvas.elements {
			if other.info.id == btn.info.id || !is_profile_card_element(other.info.id) {
				continue
			}
			if other.kind == .Label || other.kind == .Image {
				testing.expectf(t, !mhp_rects_overlap(btn.bounds, other.bounds), "profile card %s overlaps button %s", other.info.role, btn.info.role)
			}
		}
	}

	// 2. Moving pointer onto the Profile Card keeps it open with zero rebuilds.
	testing.expect(t, !handle_msg_hover(app, {has_target = true, target_id = ID_PROFILE_CARD_POP}))
	testing.expect(t, !handle_msg_hover(app, {has_target = true, target_id = ID_PROFILE_CARD_MSG_BTN}))
	testing.expect_value(t, app.msg_popover_mode, Msg_Popover_Mode.Profile_Card)

	// 3. Crossing the 2px gap right below anchor on the same row keeps the card open.
	ar := app.msg_pill.profile_anchor_rect
	gap_pt := dagda.Point{ar.x + 20, ar.y + ar.height + 2}
	testing.expect(t, !handle_msg_hover(app, {has_target = true, target_id = app.msg_pill.vis_row_ids[1], point = gap_pt}))
	testing.expect_value(t, app.msg_popover_mode, Msg_Popover_Mode.Profile_Card)

	// 4. Moving to a far non-name area of the row closes Profile Card while keeping row hovered.
	far_pt := dagda.Point{ar.x + 420, ar.y + 40}
	testing.expect(t, handle_msg_hover(app, {has_target = true, target_id = app.msg_pill.vis_row_ids[1], point = far_pt}))
	testing.expect_value(t, app.msg_popover_mode, Msg_Popover_Mode.None)
	testing.expect_value(t, app.hovered_msg_id, "msg2")

	// 5. Re-open by clicking Bob's avatar -> pinned open, then click Message -> enqueues Create_DM.
	testing.expect(t, handle_msg_hover_pill_click(app, ID_MSG_HOVER_AVATAR_BASE + 1))
	testing.expect(t, app.msg_pill.profile_pinned_click)
	testing.expect(t, !handle_msg_hover(app, {has_target = false})) // pinned ignores passive leave
	testing.expect(t, handle_msg_hover_pill_click(app, ID_PROFILE_CARD_MSG_BTN))
	testing.expect_value(t, app.msg_popover_mode, Msg_Popover_Mode.None)
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Create_DM)
	testing.expect_value(t, app.jobs[0].str1, "u2")

	// 6. Hover AI Agent (Codex Bot, row 2) -> shows AI Agent badge.
	testing.expect(t, handle_msg_hover(app, {has_target = true, target_id = app.msg_pill.vis_avatar_el_ids[2]}))
	c_agent := build_canvas(app)
	agent_pres := ""
	for el in c_agent.elements {
		if el.info.id == ID_PROFILE_CARD_PRES_LBL { agent_pres = el.text }
	}
	testing.expect_value(t, agent_pres, "AI Agent")

	// 7. Hover own author (Alice, row 0) -> hides Message button, shows Copy @handle + Workspace Admin.
	testing.expect(t, handle_msg_hover(app, {has_target = true, target_id = app.msg_pill.vis_author_el_ids[0]}))
	c_self := build_canvas(app)
	self_has_msg := false
	self_has_copy := false
	self_status := ""
	for el in c_self.elements {
		if el.info.id == ID_PROFILE_CARD_MSG_BTN  { self_has_msg = true }
		if el.info.id == ID_PROFILE_CARD_COPY_BTN { self_has_copy = true }
		if el.info.id == ID_PROFILE_CARD_STATUS   { self_status = el.text }
	}
	testing.expect(t, !self_has_msg)
	testing.expect(t, self_has_copy)
	testing.expect_value(t, self_status, "Workspace Admin")

	// 8. Click Copy @handle -> sets status banner and closes Profile Card.
	testing.expect(t, handle_msg_hover_pill_click(app, ID_PROFILE_CARD_COPY_BTN))
	testing.expect_value(t, app.msg_popover_mode, Msg_Popover_Mode.None)
	testing.expect(t, strings.contains(app.status_banner, "@alice"))
}
