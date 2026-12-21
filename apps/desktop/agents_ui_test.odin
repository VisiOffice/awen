#+test
package main

import "core:strings"
import "core:sync"
import "core:testing"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

@(private = "file")
ag_make_test_app :: proc() -> ^Desktop_App {
	app := new(Desktop_App)
	client.state_init(&app.client_state)
	app.jobs = make([dynamic]Net_Job)
	app.search_hits = make([dynamic]protocol.Search_Hit)
	app.timeline_items = make([dynamic]Timeline_Item)
	app.timeline_id_to_idx = make(map[dagda.Object_Id]int)
	app.timeline_row_had_footer = make(map[dagda.Object_Id]bool)
	app.pending_attachments = make([dynamic]Pending_Attachment)
	admin_ext_init(app)
	agents_ui_init(app)
	init_schedule_forward_drafts(app)
	init_preferences(app)
	app.drafts_persist_disabled = true
	app.prefs.persist_disabled = true
	init_menus_and_actions(app)
	apply_scheme(app, .Dark)
	init_desktop_field_styles(app)
	app.signed_in = true
	app.composer_dismiss = -1
	app.ac_token_at = -1
	app.client_state.has_me = true
	app.client_state.me = {
		id           = "u1",
		workspace_id = "ws1",
		kind         = "human",
		handle       = "alice",
		display_name = "Alice",
		status       = "active",
	}
	app.client_state.active_workspace_id = "ws1"
	append(&app.client_state.workspaces, protocol.Workspace{
		id   = "ws1",
		slug = "acme",
		name = "Acme",
		role = "owner",
	})
	append(&app.client_state.actors, app.client_state.me)
	append(&app.client_state.actors, protocol.Actor{
		id             = "ag1",
		workspace_id   = "ws1",
		kind           = "agent",
		handle         = "scout",
		display_name   = "Scout",
		owner_actor_id = "u1",
		status         = "active",
		created_at     = 100,
	})
	append(&app.client_state.actors, protocol.Actor{
		id             = "ag2",
		workspace_id   = "ws1",
		kind           = "agent",
		handle         = "triage",
		display_name   = "Triage Bot",
		owner_actor_id = "u1",
		status         = "active",
		created_at     = 90,
	})
	append(&app.client_state.channels, protocol.Channel{
		id           = "ch1",
		workspace_id = "ws1",
		kind         = "public",
		name         = "general",
	})
	append(&app.client_state.channels, protocol.Channel{
		id           = "ch2",
		workspace_id = "ws1",
		kind         = "private",
		name         = "ops",
	})
	app.client_state.active_channel_id = "ch1"
	client.state_set_agent_profile(&app.client_state, protocol.Agent_Profile{
		actor_id     = "ag1",
		workspace_id = "ws1",
		instructions = "Triages alerts and summarizes threads.\nBe concise.",
		model        = "anthropic/claude-opus-5-5",
		autonomy     = "suggest",
		send_mode    = "draft",
		runtime      = "external",
		enabled      = true,
		client_name  = "Claude Code",
		updated_at   = 10,
	})
	client.state_set_agent_profile(&app.client_state, protocol.Agent_Profile{
		actor_id     = "ag2",
		workspace_id = "ws1",
		instructions = "Watches incidents.",
		autonomy     = "on_request",
		send_mode    = "draft",
		runtime      = "hosted",
		enabled      = false,
		updated_at   = 11,
	})
	return app
}

@(private = "file")
ag_free_jobs :: proc(app: ^Desktop_App) {
	for j in app.jobs {
		if j.str1 != "" { delete(j.str1) }
		if j.str2 != "" { delete(j.str2) }
		if j.str3 != "" { delete(j.str3) }
		for k in 0 ..< min(j.att_count, MAX_PENDING_ATTACHMENTS) {
			if j.att_ids[k] != "" { delete(j.att_ids[k]) }
		}
	}
	clear(&app.jobs)
}

@(private = "file")
ag_destroy_test_app :: proc(app: ^Desktop_App) {
	ag_free_jobs(app)
	agents_ui_destroy(app)
	admin_ext_destroy(app)
	destroy_schedule_forward_drafts(app)
	destroy_attachment_state(app)
	delete(app.jobs)
	delete(app.search_hits)
	delete(app.timeline_items)
	delete(app.timeline_id_to_idx)
	delete(app.timeline_row_had_footer)
	client.state_destroy(&app.client_state)
	free(app)
}

@(private = "file")
ag_rects_overlap :: proc(a, b: dagda.Rect) -> bool {
	return a.x < b.x + b.width && a.x + a.width > b.x && a.y < b.y + b.height && a.y + a.height > b.y
}

@(private = "file")
ag_audit_canvas :: proc(t: ^testing.T, app: ^Desktop_App, elements: []dagda.Canvas_Element, label: string, min_x, max_x: f32) {
	ag_check_unique_ids(t, elements, label)

	scroll_set := make(map[dagda.Object_Id]bool, len(app.scroll_containers[0].child_ids), context.temp_allocator)
	for cid in app.scroll_containers[0].child_ids {
		scroll_set[cid] = true
	}

	for bi in 0 ..< len(elements) {
		b := elements[bi]
		if b.kind != .Button {
			continue
		}
		b_scroll := b.info.id in scroll_set
		if !b_scroll {
			if b.bounds.x + b.bounds.width <= min_x || b.bounds.x >= max_x {
				continue
			}
		}
		for di := bi + 1; di < len(elements); di += 1 {
			d := elements[di]
			if (d.info.id in scroll_set) != b_scroll {
				continue
			}
			if d.kind != .Image && d.kind != .Label && d.kind != .Rectangle {
				continue
			}
			if d.info.role == "message.presence" {
				continue
			}
			if b.info.role == "message.avatar" && d.info.role == "message.body" {
				continue
			}
			if ag_rects_overlap(b.bounds, d.bounds) {
				testing.expectf(
					t,
					false,
					"%s: decorative %v (%d %s) drawn AFTER button (%d %s) overlaps hit target",
					label, d.kind, d.info.id, d.info.role, b.info.id, b.info.role,
				)
			}
		}
	}
}

@(private = "file")
ag_check_unique_ids :: proc(t: ^testing.T, elements: []dagda.Canvas_Element, label: string) {
	seen := make(map[dagda.Object_Id]bool, len(elements), context.temp_allocator)
	for el in elements {
		testing.expectf(t, !(el.info.id in seen), "%s: duplicate Object_Id %d (%s)", label, el.info.id, el.info.role)
		seen[el.info.id] = true
	}
}

@(private = "file")
ag_find_el :: proc(elements: []dagda.Canvas_Element, id: dagda.Object_Id) -> (dagda.Canvas_Element, bool) {
	for el in elements {
		if el.info.id == id {
			return el, true
		}
	}
	return {}, false
}

@(private = "file")
ag_seed_members :: proc(app: ^Desktop_App, ch_id: string, entries: []protocol.Channel_Member_Info) {
	copy(app.ch_det.members_ch_id_buf[:len(ch_id)], ch_id)
	app.ch_det.members_ch_id_len = len(ch_id)
	copy(app.ch_det.members_req_ch_buf[:len(ch_id)], ch_id)
	app.ch_det.members_req_ch_len = len(ch_id)
	app.ch_det.members_loaded = true
	app.ch_det.members_loading = false
	app.ch_det.member_count = min(len(entries), MAX_CH_DET_MEMBERS_STORED)
	for i in 0 ..< app.ch_det.member_count {
		m := entries[i]
		e := &app.ch_det.members[i]
		copy(e.id_buf[:len(m.actor.id)], m.actor.id)
		e.id_len = len(m.actor.id)
		copy(e.handle_buf[:len(m.actor.handle)], m.actor.handle)
		e.handle_len = len(m.actor.handle)
		copy(e.name_buf[:len(m.actor.display_name)], m.actor.display_name)
		e.name_len = len(m.actor.display_name)
		copy(e.kind_buf[:len(m.actor.kind)], m.actor.kind)
		e.kind_len = len(m.actor.kind)
		copy(e.role_buf[:len(m.role)], m.role)
		e.role_len = len(m.role)
	}
}

@(test)
test_agent_live_status_channel_and_thread :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := ag_make_test_app()
	defer ag_destroy_test_app(app)

	now_ts := protocol.now_unix()
	// Live channel agent status + human typing simultaneously
	frame := strings.concatenate({
		`{"op":"ephemeral","type":"agent.status","channel_id":"ch1","actor_id":"ag1","state":"searching","detail":"Checking pricing docs","ts":`,
		"0}",
	}, context.temp_allocator)
	client.state_apply_ws_frame(&app.client_state, frame)
	client.state_apply_ws_frame(&app.client_state, `{"op":"ephemeral","type":"typing","channel_id":"ch1","actor_id":"u2"}`)
	append(&app.client_state.actors, protocol.Actor{id = "u2", kind = "human", handle = "bob", display_name = "Bob", status = "active"})
	_ = now_ts

	canvas := build_canvas(app)
	ag_check_unique_ids(t, canvas.elements, "channel_live_status_and_typing")

	st_el, has_st := ag_find_el(canvas.elements, ID_AGENT_STATUS_LABEL)
	testing.expect(t, has_st, "expected agent live status label in channel")
	testing.expect(t, strings.contains(st_el.text, "Scout is searching"), "expected 'Scout is searching' in live status label")
	testing.expect(t, strings.contains(st_el.text, "Checking pricing docs"), "expected detail in live status label")

	ty_el, has_ty := ag_find_el(canvas.elements, ID_TYPING_LABEL)
	testing.expect(t, has_ty, "expected human typing label alongside agent status")
	testing.expect(t, strings.contains(ty_el.text, "Bob is typing"), "expected Bob typing text")
	testing.expect(t, st_el.bounds.x + st_el.bounds.width <= ty_el.bounds.x, "agent status and typing label must not overlap")

	// Thread-scoped agent status inside Thread right panel
	msgs := make([dynamic]protocol.Message)
	append(&msgs, protocol.Message{id = "m_root", seq = 1, channel_id = "ch1", author_id = "u1", body = "Check pricing?", created_at = 100})
	app.client_state.messages_by_channel["ch1"] = msgs
	app.client_state.active_thread_root_id = "m_root"
	app.right_panel = .Thread

	client.state_apply_ws_frame(&app.client_state, `{"op":"ephemeral","type":"agent.status","channel_id":"ch1","thread_root_id":"m_root","actor_id":"ag1","state":"replying"}`)
	client.state_apply_ws_frame(&app.client_state, `{"op":"ephemeral","type":"typing","channel_id":"ch1","thread_root_id":"m_root","actor_id":"ag1","label":"Visitor"}`)
	canvas_th := build_canvas(app)
	ag_check_unique_ids(t, canvas_th.elements, "thread_live_status_and_typing")
	th_el, has_th := ag_find_el(canvas_th.elements, ID_THREAD_AGENT_STATUS_LBL)
	testing.expect(t, has_th, "expected thread agent status label")
	testing.expect_value(t, th_el.text, "Scout is replying…")
	th_ty_el, has_th_ty := ag_find_el(canvas_th.elements, ID_THREAD_TYPING_LABEL)
	testing.expect(t, has_th_ty, "expected thread typing label")
	testing.expect(t, strings.contains(th_ty_el.text, "Visitor is typing"), "expected custom agent label in thread typing indicator")
	testing.expect(t, th_el.bounds.y + th_el.bounds.height <= th_ty_el.bounds.y, "thread agent status and thread typing must not overlap")
	// Thread typing with label must NOT pollute the main channel typing indicator
	ch_ty_el, has_ch_ty := ag_find_el(canvas_th.elements, ID_TYPING_LABEL)
	testing.expect(t, has_ch_ty)
	testing.expect(t, !strings.contains(ch_ty_el.text, "Visitor"), "thread typing must not leak into main channel typing bar")

	// Sending idle clears channel status
	client.state_apply_ws_frame(&app.client_state, `{"op":"ephemeral","type":"agent.status","channel_id":"ch1","actor_id":"ag1","state":"idle"}`)
	canvas_idle := build_canvas(app)
	_, still_has := ag_find_el(canvas_idle.elements, ID_AGENT_STATUS_LABEL)
	testing.expect(t, !still_has, "idle frame should clear channel agent status")
}

@(test)
test_agent_draft_suggestion_cards_and_approval_meta :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := ag_make_test_app()
	defer ag_destroy_test_app(app)

	// Seed a sent draft message with approval attribution
	msgs := make([dynamic]protocol.Message)
	append(&msgs, protocol.Message{
		id         = "m_approved",
		seq        = 1,
		channel_id = "ch1",
		author_id  = "ag1",
		body       = "Here is the Q3 summary.",
		created_at = 200,
		approval   = protocol.Message_Approval{approved_by = "u1", edited = true, draft_id = "dr_old"},
	})
	app.client_state.messages_by_channel["ch1"] = msgs

	// Live agent.draft & agent.suggestion WS events
	client.state_apply_ws_frame(&app.client_state, `{"op":"event","event":{"seq":10,"id":"e10","workspace_id":"ws1","channel_id":"ch1","actor_id":"ag1","type":"agent.draft","payload_json":"{\"id\":\"dr1\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"agent_actor_id\":\"ag1\",\"body\":\"Proposed answer for #general\",\"state\":\"pending\",\"created_at\":300}","created_at":300}}`)
	client.state_apply_ws_frame(&app.client_state, `{"op":"event","event":{"seq":11,"id":"e11","workspace_id":"ws1","channel_id":"ch1","actor_id":"ag1","type":"agent.suggestion","payload_json":"{\"id\":\"sg1\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"agent_actor_id\":\"ag1\",\"summary\":\"Summarize outage timeline\",\"proposed_action\":\"Post a 5-bullet timeline in #general\",\"state\":\"pending\",\"created_at\":305}","created_at":305}}`)

	canvas := build_canvas(app)
	ag_check_unique_ids(t, canvas.elements, "draft_and_suggestion_cards")
	testing.expect_value(t, app.agents.draft_count, 1)
	testing.expect_value(t, app.agents.sug_count, 1)

	// Verify AI badge + Approved & edited by Alice on the sent message
	ai_el, has_ai := ag_find_el(canvas.elements, ID_MSG_AI_BADGE_TXT_BASE)
	testing.expect(t, has_ai, "expected AI badge on agent message")
	testing.expect_value(t, ai_el.text, "AI")
	meta_el, has_meta := ag_find_el(canvas.elements, ID_MSG_CARD_BASE + 5)
	testing.expect(t, has_meta)
	testing.expect(t, strings.contains(meta_el.text, "Approved & edited by Alice"), "expected approval attribution in message meta")

	// Verify Draft card buttons: Send, Edit -> Save & Send, Discard
	_, has_send := ag_find_el(canvas.elements, ID_DRAFT_CARD_SEND_BTN_BASE)
	_, has_edit := ag_find_el(canvas.elements, ID_DRAFT_CARD_EDIT_BTN_BASE)
	_, has_disc := ag_find_el(canvas.elements, ID_DRAFT_CARD_DISCARD_BTN_BASE)
	testing.expect(t, has_send && has_edit && has_disc, "expected Send/Edit/Discard buttons on draft card")

	// Click Send -> Send_Agent_Draft (flag=false)
	jobs_n := len(app.jobs)
	testing.expect(t, on_handle(app, ID_DRAFT_CARD_SEND_BTN_BASE, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_n + 1)
	testing.expect_value(t, app.jobs[jobs_n].kind, Net_Job_Kind.Send_Agent_Draft)
	testing.expect_value(t, app.jobs[jobs_n].str2, "dr1")
	testing.expect(t, !app.jobs[jobs_n].flag)

	// Click Edit -> enters inline edit mode -> edit text -> Save & Send
	testing.expect(t, on_handle(app, ID_DRAFT_CARD_EDIT_BTN_BASE, .Activate))
	testing.expect_value(t, app.agents.editing_draft_id, "dr1")
	testing.expect_value(t, app.agents.draft_edit_text, "Proposed answer for #general")
	canvas_ed := build_canvas(app)
	ag_check_unique_ids(t, canvas_ed.elements, "draft_inline_edit")
	_, has_ed_fld := ag_find_el(canvas_ed.elements, ID_DRAFT_EDIT_FLD)
	testing.expect(t, has_ed_fld, "expected inline draft edit field")

	testing.expect(t, on_text_commit(app, ID_DRAFT_EDIT_FLD, "Polished answer for #general"))
	jobs_n = len(app.jobs)
	testing.expect(t, on_handle(app, ID_DRAFT_EDIT_SAVE_BTN, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_n + 1)
	testing.expect_value(t, app.jobs[jobs_n].kind, Net_Job_Kind.Send_Agent_Draft)
	testing.expect_value(t, app.jobs[jobs_n].str3, "Polished answer for #general")
	testing.expect(t, app.jobs[jobs_n].flag)
	testing.expect_value(t, app.agents.editing_draft_id, "")

	// Click Discard -> Discard_Agent_Draft
	jobs_n = len(app.jobs)
	testing.expect(t, on_handle(app, ID_DRAFT_CARD_DISCARD_BTN_BASE, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_n + 1)
	testing.expect_value(t, app.jobs[jobs_n].kind, Net_Job_Kind.Discard_Agent_Draft)

	// Suggestion card: Do it & Not now
	jobs_n = len(app.jobs)
	testing.expect(t, on_handle(app, ID_SUG_CARD_ACCEPT_BTN_BASE, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_n + 1)
	testing.expect_value(t, app.jobs[jobs_n].kind, Net_Job_Kind.Accept_Agent_Suggestion)
	testing.expect_value(t, app.jobs[jobs_n].str2, "sg1")

	jobs_n = len(app.jobs)
	testing.expect(t, on_handle(app, ID_SUG_CARD_DISMISS_BTN_BASE, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_n + 1)
	testing.expect_value(t, app.jobs[jobs_n].kind, Net_Job_Kind.Dismiss_Agent_Suggestion)

	// Live resolve events remove cards immediately
	client.state_apply_ws_frame(&app.client_state, `{"op":"event","event":{"seq":12,"id":"e12","workspace_id":"ws1","channel_id":"ch1","actor_id":"u1","type":"agent.draft_resolved","payload_json":"{\"id\":\"dr1\",\"channel_id\":\"ch1\",\"state\":\"sent\"}","created_at":310}}`)
	client.state_apply_ws_frame(&app.client_state, `{"op":"event","event":{"seq":13,"id":"e13","workspace_id":"ws1","channel_id":"ch1","actor_id":"u1","type":"agent.suggestion_resolved","payload_json":"{\"id\":\"sg1\",\"channel_id\":\"ch1\",\"state\":\"accepted\"}","created_at":311}}`)
	canvas_after := build_canvas(app)
	ag_check_unique_ids(t, canvas_after.elements, "after_resolve")
	testing.expect_value(t, app.agents.draft_count, 0)
	testing.expect_value(t, app.agents.sug_count, 0)

	// External draft states: sending (no Send/Edit buttons), timed-out warning, failed (error + Dismiss), voided (hidden)
	client.state_apply_ws_frame(&app.client_state, `{"op":"event","event":{"seq":14,"id":"e14","workspace_id":"ws1","channel_id":"ch1","actor_id":"ag1","type":"agent.draft_updated","payload_json":"{\"id\":\"dr_ext\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"agent_actor_id\":\"ag1\",\"body\":\"External reply\",\"state\":\"sending\",\"delivery_mode\":\"external\",\"resolved_at\":1,\"sending_timed_out\":true,\"created_at\":320}","created_at":320}}`)
	canvas_sending := build_canvas(app)
	ag_check_unique_ids(t, canvas_sending.elements, "draft_sending")
	testing.expect_value(t, app.agents.draft_count, 1)
	_, has_send_sending := ag_find_el(canvas_sending.elements, ID_DRAFT_CARD_SEND_BTN_BASE)
	_, has_edit_sending := ag_find_el(canvas_sending.elements, ID_DRAFT_CARD_EDIT_BTN_BASE)
	testing.expect(t, !has_send_sending && !has_edit_sending, "sending draft must not render Send/Edit buttons")
	st_el, has_st := ag_find_el(canvas_sending.elements, ID_DRAFT_CARD_STATUS_BASE)
	testing.expect(t, has_st && strings.contains(st_el.text, "do not retry blindly"), "expected timeout warning label")

	client.state_apply_ws_frame(&app.client_state, `{"op":"event","event":{"seq":15,"id":"e15","workspace_id":"ws1","channel_id":"ch1","actor_id":"ag1","type":"agent.draft_updated","payload_json":"{\"id\":\"dr_ext\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"agent_actor_id\":\"ag1\",\"body\":\"External reply\",\"state\":\"failed\",\"delivery_mode\":\"external\",\"delivery_error\":\"SMTP 550\",\"created_at\":320}","created_at":325}}`)
	canvas_failed := build_canvas(app)
	ag_check_unique_ids(t, canvas_failed.elements, "draft_failed")
	err_el, has_err := ag_find_el(canvas_failed.elements, ID_DRAFT_CARD_STATUS_BASE)
	testing.expect(t, has_err && strings.contains(err_el.text, "SMTP 550"), "expected delivery_error in failed draft card")
	disc_btn, has_dismiss := ag_find_el(canvas_failed.elements, ID_DRAFT_CARD_DISCARD_BTN_BASE)
	testing.expect(t, has_dismiss && disc_btn.text == "Dismiss", "expected Dismiss button on failed draft card")

	client.state_apply_ws_frame(&app.client_state, `{"op":"event","event":{"seq":16,"id":"e16","workspace_id":"ws1","channel_id":"ch1","actor_id":"ag1","type":"agent.draft_resolved","payload_json":"{\"id\":\"dr_ext\",\"channel_id\":\"ch1\",\"state\":\"voided\"}","created_at":330}}`)
	_ = build_canvas(app)
	testing.expect_value(t, app.agents.draft_count, 0)
}

@(test)
test_agent_profile_members_group_and_mention_autocomplete :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := ag_make_test_app()
	defer ag_destroy_test_app(app)

	// 1. Mention autocomplete includes [AI], role summary, and [Paused]
	app.composer_focused = true
	app.composer_text = "@s"
	app.composer_caret = 2
	app.composer_anchor = app.composer_caret
	refresh_composer_autocomplete(app)
	testing.expect_value(t, app.ac_count, 1)
	ac_lbl := strings.trim_right(string(app.ac_labels[0][:]), "\x00")
	testing.expect(t, strings.contains(ac_lbl, "[AI]"), "mention autocomplete should include [AI]")
	testing.expect(t, strings.contains(ac_lbl, "Triages alerts"), "mention autocomplete should include role summary line")

	app.composer_text = "@tr"
	app.composer_caret = 3
	app.composer_anchor = app.composer_caret
	refresh_composer_autocomplete(app)
	testing.expect_value(t, app.ac_count, 1)
	ac_paused := strings.trim_right(string(app.ac_labels[0][:]), "\x00")
	testing.expect(t, strings.contains(ac_paused, "[Paused]"), "paused agent mention should show [Paused]")

	// 1b. Hover Profile Card for agent message shows owner, autonomy, client_name, and Profile button
	msgs := make([dynamic]protocol.Message)
	append(&msgs, protocol.Message{id = "m_ag", seq = 1, channel_id = "ch1", author_id = "ag1", body = "Checking now.", created_at = 100})
	app.client_state.messages_by_channel["ch1"] = msgs
	_ = build_canvas(app)
	open_profile_card_for_slot(app, 0, app.msg_pill.vis_author_el_ids[0], pinned_click = true)
	canvas_hov := build_canvas(app)
	ag_check_unique_ids(t, canvas_hov.elements, "agent_hover_profile_card")
	m2_el, has_m2 := ag_find_el(canvas_hov.elements, ID_PROFILE_CARD_META_2)
	testing.expect(t, has_m2 && strings.contains(m2_el.text, "Runs on Claude Code"), "hover profile card should show Runs on Claude Code")
	testing.expect(t, on_handle(app, ID_PROFILE_CARD_VIEW_BTN, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Agent_Profile)
	app.right_panel = .None

	// 2. Channel Details groups members into PEOPLE and AGENTS with working/paused state
	client.state_apply_ws_frame(&app.client_state, `{"op":"ephemeral","type":"agent.status","channel_id":"ch1","actor_id":"ag1","state":"searching"}`)
	ag_seed_members(app, "ch1", {
		{actor = app.client_state.me, role = "owner"},
		{actor = app.client_state.actors[1], role = "member"}, // ag1 (working)
		{actor = app.client_state.actors[2], role = "member"}, // ag2 (paused)
	})
	open_channel_details_panel(app)
	canvas_cd := build_canvas(app)
	ag_check_unique_ids(t, canvas_cd.elements, "channel_details_agents_group")

	phdr, has_p := ag_find_el(canvas_cd.elements, ID_CH_DET_PEOPLE_HDR)
	ahdr, has_a := ag_find_el(canvas_cd.elements, ID_CH_DET_AGENTS_HDR)
	testing.expect(t, has_p && has_a, "expected PEOPLE and AGENTS group headers in Channel Details")
	testing.expect_value(t, phdr.text, "PEOPLE (1)")
	testing.expect_value(t, ahdr.text, "AGENTS (2)")

	m1, _ := ag_find_el(canvas_cd.elements, ID_CH_DET_MEM_META_BASE + 1)
	m2, _ := ag_find_el(canvas_cd.elements, ID_CH_DET_MEM_META_BASE + 2)
	testing.expect(t, strings.contains(m1.text, "Working (searching)"), "expected working state for Scout in Agents group")
	testing.expect(t, strings.contains(m2.text, "Paused"), "expected Paused state for Triage Bot in Agents group")

	// Clicking agent in Channel Details opens Agent Profile panel
	testing.expect(t, on_handle(app, ID_CH_DET_AGENT_INSPECT_BASE, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Agent_Profile)
	testing.expect_value(t, app.agents.profile_actor_id, "ag1")

	canvas_prof := build_canvas(app)
	ag_check_unique_ids(t, canvas_prof.elements, "agent_profile_panel")
	rt_el, has_rt := ag_find_el(canvas_prof.elements, ID_AG_PROF_META_RUNTIME)
	testing.expect(t, has_rt)
	testing.expect(t, strings.contains(rt_el.text, "Runs on Claude Code"), "agent profile should show external client_name")
	owner_el, has_own := ag_find_el(canvas_prof.elements, ID_AG_PROF_META_OWNER)
	testing.expect(t, has_own && strings.contains(owner_el.text, "Alice"))
	_, has_set_btn := ag_find_el(canvas_prof.elements, ID_AG_PROF_SETTINGS_BTN)
	testing.expect(t, has_set_btn, "owner/admin should see Agent Settings button on Agent Profile")
}

@(test)
test_spawn_agent_extended_form_and_settings_panel :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := ag_make_test_app()
	defer ag_destroy_test_app(app)

	// 1. Open Spawn Agent full panel from Admin -> Agents tab
	open_admin_panel(app, .Agents)
	canvas_adm := build_canvas(app)
	ag_check_unique_ids(t, canvas_adm.elements, "admin_agents_with_settings_btn")
	_, has_full_btn := ag_find_el(canvas_adm.elements, ID_SPAWN_OPEN_FULL_BTN)
	testing.expect(t, has_full_btn)

	testing.expect(t, on_handle(app, ID_SPAWN_OPEN_FULL_BTN, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Spawn_Agent)
	testing.expect_value(t, app.agents.spawn_ch_count, 2)
	testing.expect(t, app.agents.spawn_ch_selected[0], "active channel should be pre-selected")

	// Fill fields, toggle #ops, select Suggest + Post directly, and submit
	testing.expect(t, on_text_commit(app, ID_AGENT_HANDLE_FLD, "helper"))
	testing.expect(t, on_text_commit(app, ID_AGENT_NAME_FLD, "Helper Agent"))
	testing.expect(t, on_text_commit(app, ID_SPAWN_INSTR_FLD, "Answer team questions."))
	testing.expect(t, on_handle(app, ID_SPAWN_AUTO_SUG_BTN, .Activate))
	testing.expect(t, on_handle(app, ID_SPAWN_SEND_DIRECT_BTN, .Activate))
	testing.expect(t, on_handle(app, ID_SPAWN_CH_BTN_BASE + 1, .Activate)) // toggle #ops on

	canvas_sp := build_canvas(app)
	ag_check_unique_ids(t, canvas_sp.elements, "spawn_agent_panel")

	jobs_n := len(app.jobs)
	testing.expect(t, on_handle(app, ID_AGENT_SPAWN_BTN, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_n + 1)
	sp_job := app.jobs[jobs_n]
	testing.expect_value(t, sp_job.kind, Net_Job_Kind.Create_Agent_Full)
	testing.expect_value(t, sp_job.str1, "helper")
	testing.expect_value(t, sp_job.str2, "Helper Agent")
	testing.expect_value(t, sp_job.str3, "Answer team questions.")
	testing.expect_value(t, sp_job.att_ids[0], "suggest")
	testing.expect_value(t, sp_job.att_ids[1], "direct")
	testing.expect_value(t, sp_job.att_ids[2], "ch1,ch2")

	// 2. Agent Settings panel: Profile, Tools, Pause/Resume, Revoke confirm, Automations
	open_agent_settings_panel(app, "ag1", .Profile)
	canvas_s1 := build_canvas(app)
	ag_check_unique_ids(t, canvas_s1.elements, "agent_settings_profile")
	testing.expect_value(t, app.agents.set_model_text, "anthropic/claude-opus-5-5")
	testing.expect_value(t, app.agents.set_autonomy, "suggest")

	// Edit profile and save
	testing.expect(t, on_text_commit(app, ID_AG_SET_INSTR_FLD, "Updated instructions"))
	testing.expect(t, on_handle(app, ID_AG_SET_AUTO_ACT, .Activate))
	testing.expect(t, on_text_commit(app, ID_AG_SET_BUDGET_FLD, "25"))
	jobs_n = len(app.jobs)
	testing.expect(t, on_handle(app, ID_AG_SET_SAVE_BTN, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_n + 1)
	testing.expect_value(t, app.jobs[jobs_n].kind, Net_Job_Kind.Update_Agent_Profile)
	testing.expect_value(t, app.jobs[jobs_n].num, i64(0))
	testing.expect_value(t, app.jobs[jobs_n].str2, "Updated instructions")
	testing.expect_value(t, app.jobs[jobs_n].att_ids[0], "act")
	testing.expect_value(t, app.jobs[jobs_n].att_ids[3], "25")

	// Pause button enqueues pause-only Update_Agent_Profile (num=2, flag=false)
	jobs_n = len(app.jobs)
	testing.expect(t, on_handle(app, ID_AG_SET_PAUSE_BTN, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_n + 1)
	testing.expect_value(t, app.jobs[jobs_n].kind, Net_Job_Kind.Update_Agent_Profile)
	testing.expect_value(t, app.jobs[jobs_n].num, i64(2))
	testing.expect(t, !app.jobs[jobs_n].flag)

	// Revoke requires 2-step confirmation
	testing.expect(t, on_handle(app, ID_AG_SET_REVOKE_BTN, .Activate))
	testing.expect(t, app.agents.settings_confirm_rev)
	canvas_rev := build_canvas(app)
	ag_check_unique_ids(t, canvas_rev.elements, "agent_settings_revoke_confirm")
	jobs_n = len(app.jobs)
	testing.expect(t, on_handle(app, ID_AG_SET_REVOKE_CONFIRM_BTN, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_n + 1)
	testing.expect_value(t, app.jobs[jobs_n].kind, Net_Job_Kind.Revoke_Actor)
	testing.expect_value(t, app.jobs[jobs_n].str1, "ag1")

	// Tools tab: toggle post_message on -> custom tools; save enqueues Update_Agent_Profile (num=1)
	testing.expect(t, on_handle(app, ID_AG_SET_TAB_TOOLS, .Activate))
	canvas_tl := build_canvas(app)
	ag_check_unique_ids(t, canvas_tl.elements, "agent_settings_tools")
	testing.expect(t, app.agents.set_use_def_tools)
	testing.expect(t, on_handle(app, ID_AG_SET_TOOL_BTN_BASE + 11, .Activate)) // post_message
	testing.expect(t, !app.agents.set_use_def_tools)
	jobs_n = len(app.jobs)
	testing.expect(t, on_handle(app, ID_AG_SET_TOOLS_SAVE_BTN, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_n + 1)
	testing.expect_value(t, app.jobs[jobs_n].kind, Net_Job_Kind.Update_Agent_Profile)
	testing.expect_value(t, app.jobs[jobs_n].num, i64(1))
	testing.expect(t, !app.jobs[jobs_n].flag)
	testing.expect(t, strings.contains(app.jobs[jobs_n].str2, "post_message"))

	// Safe defaults button resets to null (flag=true)
	testing.expect(t, on_handle(app, ID_AG_SET_TOOLS_DEF_BTN, .Activate))
	testing.expect(t, app.agents.set_use_def_tools)

	// Automations tab: seed 1 automation + create form + Run now / Delete
	append(&app.agents.automations, client.clone_agent_automation(protocol.Agent_Automation{
		id             = "auto1",
		workspace_id   = "ws1",
		agent_actor_id = "ag1",
		schedule       = "0 9 * * 1-5",
		timezone       = "UTC",
		channel_id     = "ch1",
		prompt         = "Morning digest",
		enabled        = true,
	}))
	testing.expect(t, on_handle(app, ID_AG_SET_TAB_AUTOS, .Activate))
	testing.expect(t, on_handle(app, ID_AG_SET_AUTO_NEW_BTN, .Activate))
	canvas_au := build_canvas(app)
	ag_check_unique_ids(t, canvas_au.elements, "agent_settings_automations")
	testing.expect_value(t, app.agents.auto_vis_count, 1)

	testing.expect(t, on_text_commit(app, ID_AG_SET_AUTO_SCHED_FLD, "@daily"))
	testing.expect(t, on_text_commit(app, ID_AG_SET_AUTO_PROMPT_FLD, "Daily recap"))
	jobs_n = len(app.jobs)
	testing.expect(t, on_handle(app, ID_AG_SET_AUTO_SAVE_BTN, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_n + 1)
	testing.expect_value(t, app.jobs[jobs_n].kind, Net_Job_Kind.Create_Agent_Automation)
	testing.expect_value(t, app.jobs[jobs_n].str2, "@daily")
	testing.expect_value(t, app.jobs[jobs_n].str3, "Daily recap")

	jobs_n = len(app.jobs)
	testing.expect(t, on_handle(app, ID_AG_SET_AUTO_RUN_BASE, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_n + 1)
	testing.expect_value(t, app.jobs[jobs_n].kind, Net_Job_Kind.Run_Agent_Automation)
	testing.expect_value(t, app.jobs[jobs_n].str1, "auto1")

	jobs_n = len(app.jobs)
	testing.expect(t, on_handle(app, ID_AG_SET_AUTO_DEL_BASE, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_n + 1)
	testing.expect_value(t, app.jobs[jobs_n].kind, Net_Job_Kind.Delete_Agent_Automation)
	testing.expect_value(t, app.jobs[jobs_n].str1, "auto1")
}

@(test)
test_thread_draft_edit_unique_ids_and_channel_switch_clears_edit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := ag_make_test_app()
	defer ag_destroy_test_app(app)

	msgs := make([dynamic]protocol.Message)
	append(&msgs, protocol.Message{id = "m_root", seq = 1, channel_id = "ch1", author_id = "u1", body = "Root message", created_at = 100})
	app.client_state.messages_by_channel["ch1"] = msgs
	app.client_state.active_thread_root_id = "m_root"
	app.right_panel = .Thread

	// Thread-scoped draft visible in both main channel and open Thread panel
	client.state_apply_ws_frame(&app.client_state, `{"op":"event","event":{"seq":20,"id":"e20","workspace_id":"ws1","channel_id":"ch1","actor_id":"ag1","type":"agent.draft","payload_json":"{\"id\":\"dr_th\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"thread_root_id\":\"m_root\",\"agent_actor_id\":\"ag1\",\"body\":\"Thread draft reply\",\"state\":\"pending\",\"created_at\":400}","created_at":400}}`)

	cv0 := build_canvas(app)
	ag_check_unique_ids(t, cv0.elements, "thread_draft_both_surfaces")
	testing.expect_value(t, app.agents.draft_count, 2)
	testing.expect(t, !app.agents.draft_slots[0].in_thread)
	testing.expect(t, app.agents.draft_slots[1].in_thread)

	// Click Edit in main channel (slot 0) -> only main channel renders inline editor; 0 duplicate IDs
	testing.expect(t, on_handle(app, ID_DRAFT_CARD_EDIT_BTN_BASE + 0, .Activate))
	testing.expect_value(t, app.agents.editing_draft_id, "dr_th")
	testing.expect(t, !app.agents.editing_draft_in_thread)
	cv_main_edit := build_canvas(app)
	ag_audit_canvas(t, app, cv_main_edit.elements, "thread_draft_edit_in_main", 0, DEFAULT_WIN_W)

	// Cancel and click Edit inside open Thread panel (slot 1) -> only Thread panel renders inline editor; 0 duplicate IDs
	testing.expect(t, on_handle(app, ID_DRAFT_EDIT_CANCEL_BTN, .Activate))
	_ = build_canvas(app)
	testing.expect(t, on_handle(app, ID_DRAFT_CARD_EDIT_BTN_BASE + 1, .Activate))
	testing.expect_value(t, app.agents.editing_draft_id, "dr_th")
	testing.expect(t, app.agents.editing_draft_in_thread)
	cv_th_edit := build_canvas(app)
	ag_audit_canvas(t, app, cv_th_edit.elements, "thread_draft_edit_in_thread", 0, DEFAULT_WIN_W)

	// Switching active channel clears editing_draft_id & editing_draft_in_thread
	app.client_state.active_channel_id = "ch2"
	_ = build_canvas(app)
	testing.expect_value(t, app.agents.editing_draft_id, "")
	testing.expect(t, !app.agents.editing_draft_in_thread)
}

@(test)
test_agent_cards_and_panels_hit_test_audit_and_short_window :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := ag_make_test_app()
	defer ag_destroy_test_app(app)

	msgs := make([dynamic]protocol.Message)
	append(&msgs, protocol.Message{id = "m1", seq = 1, channel_id = "ch1", author_id = "ag1", body = "Hello team", created_at = 100})
	app.client_state.messages_by_channel["ch1"] = msgs

	client.state_apply_ws_frame(&app.client_state, `{"op":"event","event":{"seq":10,"id":"e10","workspace_id":"ws1","channel_id":"ch1","actor_id":"ag1","type":"agent.draft","payload_json":"{\"id\":\"dr1\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"thread_root_id\":\"m1\",\"agent_actor_id\":\"ag1\",\"body\":\"Proposed answer for #general\",\"state\":\"pending\",\"created_at\":300}","created_at":300}}`)
	client.state_apply_ws_frame(&app.client_state, `{"op":"event","event":{"seq":11,"id":"e11","workspace_id":"ws1","channel_id":"ch1","actor_id":"ag1","type":"agent.suggestion","payload_json":"{\"id\":\"sg1\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"thread_root_id\":\"m1\",\"agent_actor_id\":\"ag1\",\"summary\":\"Summarize outage timeline\",\"proposed_action\":\"Post a 5-bullet timeline in #general\",\"state\":\"pending\",\"created_at\":305}","created_at":305}}`)

	// 1. Draft & Suggestion cards hit-test audit (normal + editing + thread panel)
	cv_cards := build_canvas(app)
	ag_audit_canvas(t, app, cv_cards.elements, "draft_and_sug_cards_820", 0, DEFAULT_WIN_W)

	// Verify Draft body does NOT overlap header buttons or action buttons
	ag_btn, has_ag_btn := ag_find_el(cv_cards.elements, ID_DRAFT_CARD_AGENT_BTN_BASE)
	th_btn, has_th_btn := ag_find_el(cv_cards.elements, ID_DRAFT_CARD_THREAD_BTN_BASE)
	body_el, has_body := ag_find_el(cv_cards.elements, ID_DRAFT_CARD_BODY_BASE)
	send_btn, has_send := ag_find_el(cv_cards.elements, ID_DRAFT_CARD_SEND_BTN_BASE)
	testing.expect(t, has_ag_btn && has_th_btn && has_body && has_send)
	testing.expect(t, !ag_rects_overlap(ag_btn.bounds, body_el.bounds), "draft body must not overlap agent button")
	testing.expect(t, !ag_rects_overlap(th_btn.bounds, body_el.bounds), "draft body must not overlap In thread button")
	testing.expect(t, !ag_rects_overlap(send_btn.bounds, body_el.bounds), "draft body must not overlap Send button")

	// Verify Suggestion summary, action, and Do it button do not overlap
	sug_sum, has_sum := ag_find_el(cv_cards.elements, ID_SUG_CARD_SUMMARY_BASE)
	sug_act, has_act := ag_find_el(cv_cards.elements, ID_SUG_CARD_ACTION_BASE)
	sug_acc, has_acc := ag_find_el(cv_cards.elements, ID_SUG_CARD_ACCEPT_BTN_BASE)
	testing.expect(t, has_sum && has_act && has_acc)
	testing.expect(t, !ag_rects_overlap(sug_sum.bounds, sug_act.bounds), "suggestion summary and action must not overlap")
	testing.expect(t, !ag_rects_overlap(sug_act.bounds, sug_acc.bounds), "suggestion action and Do it button must not overlap")

	// Guard: compute_channel_agent_cards_height returns 0 when available height cannot fit a card
	testing.expect_value(t, compute_channel_agent_cards_height(app, "ch1", 600, 60), f32(0))

	// 2. Audit .Spawn_Agent, .Agent_Profile, .Agent_Settings across default (820px) and short (560px) windows
	heights := [2]f32{820, 560}
	for wh in heights {
		app.hdr.test_win_w = 1280
		app.hdr.test_win_h = wh

		// Spawn_Agent with minted token card visible
		open_spawn_agent_panel(app)
		sync.mutex_lock(&app.job_mu)
		app.minted_agent_token = "awen_agt_test_token_123456"
		app.minted_agent_handle = "scout"
		_ = copy(app.agents.spawn_joined_summary[:], "Joined: #general, #ops")
		sync.mutex_unlock(&app.job_mu)
		cv_sp := build_canvas(app)
		ag_audit_canvas(t, app, cv_sp.elements, "spawn_agent_with_token", 0, 1280)
		sp_btn, has_sp := ag_find_el(cv_sp.elements, ID_AGENT_SPAWN_BTN)
		testing.expect(t, has_sp)
		testing.expectf(t, sp_btn.bounds.y + sp_btn.bounds.height <= wh, "Spawn Agent button overflows %.0fpx window (bottom=%.1f)", wh, sp_btn.bounds.y + sp_btn.bounds.height)

		// Agent_Profile
		open_agent_profile_panel(app, "ag1")
		cv_pr := build_canvas(app)
		ag_audit_canvas(t, app, cv_pr.elements, "agent_profile", 0, 1280)

		// Agent_Settings -> Profile (normal and with revoke confirmation expanded)
		open_agent_settings_panel(app, "ag1", .Profile)
		for rev_open in ([2]bool{false, true}) {
			app.agents.settings_confirm_rev = rev_open
			cv_set := build_canvas(app)
			ag_audit_canvas(t, app, cv_set.elements, "agent_settings_profile", 0, 1280)
			bud_el, has_bud := ag_find_el(cv_set.elements, ID_AG_SET_BUDGET_FLD)
			sav_el, has_sav := ag_find_el(cv_set.elements, ID_AG_SET_SAVE_BTN)
			testing.expect(t, has_bud && has_sav)
			testing.expectf(t, !ag_rects_overlap(bud_el.bounds, sav_el.bounds), "Save Profile overlaps Budget field at h=%.0f rev=%v", wh, rev_open)
			testing.expectf(t, sav_el.bounds.y + sav_el.bounds.height <= wh, "Save Profile overflows %.0fpx window", wh)
		}
		app.agents.settings_confirm_rev = false

		// Agent_Settings -> Tools
		app.agents.settings_tab = .Tools
		cv_tl := build_canvas(app)
		ag_audit_canvas(t, app, cv_tl.elements, "agent_settings_tools", 0, 1280)

		// Agent_Settings -> Automations
		app.agents.settings_tab = .Automations
		app.agents.auto_form_open = true
		cv_au := build_canvas(app)
		ag_audit_canvas(t, app, cv_au.elements, "agent_settings_automations", 0, 1280)
	}
	app.hdr.test_win_w = 0
	app.hdr.test_win_h = 0
}

@(test)
test_long_instructions_preserved_utf8_safe_unknown_tools_and_reset :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := ag_make_test_app()
	defer ag_destroy_test_app(app)

	// 1. Seed >8 KiB instructions containing multi-byte UTF-8 runes crossing the 8192-byte boundary
	//    AND an unknown future tool alongside known tools.
	b := strings.builder_make(0, 9000, context.temp_allocator)
	for _ in 0 ..< 2200 {
		strings.write_string(&b, "🚀") // 4 bytes each -> 8800 bytes total
	}
	long_instr := strings.to_string(b)
	custom_tools := []string{"read_messages", "read_sync_transcript", "future_super_tool"}
	client.state_set_agent_profile(&app.client_state, protocol.Agent_Profile{
		actor_id      = "ag1",
		workspace_id  = "ws1",
		instructions  = long_instr,
		autonomy      = "suggest",
		send_mode     = "draft",
		runtime       = "hosted",
		enabled       = true,
		allowed_tools = custom_tools,
		updated_at    = 99,
	})

	open_agent_settings_panel(app, "ag1", .Profile)
	testing.expect(t, app.agents.set_instr_truncated, "expected set_instr_truncated for >8 KiB instructions")
	testing.expect(t, !app.agents.set_instr_dirty, "instructions must not be marked dirty on load")
	testing.expect(t, utf8.valid_string(app.agents.set_instr_text), "truncated instructions must remain valid UTF-8")
	testing.expect_value(t, app.agents.set_extra_tool_count, 1)

	// Saving autonomy without editing instructions MUST set flag=false (does NOT clobber server instructions)
	testing.expect(t, on_handle(app, ID_AG_SET_AUTO_ACT, .Activate))
	jobs_n := len(app.jobs)
	testing.expect(t, on_handle(app, ID_AG_SET_SAVE_BTN, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_n + 1)
	testing.expect_value(t, app.jobs[jobs_n].kind, Net_Job_Kind.Update_Agent_Profile)
	testing.expect(t, !app.jobs[jobs_n].flag, "saving non-instruction fields must NOT send has_instructions=true")

	// Committing identical text still keeps dirty=false
	testing.expect(t, on_text_commit(app, ID_AG_SET_INSTR_FLD, app.agents.set_instr_text))
	testing.expect(t, !app.agents.set_instr_dirty)

	// Explicitly editing instructions sets dirty=true -> Save sends flag=true
	testing.expect(t, on_text_commit(app, ID_AG_SET_INSTR_FLD, "Concise new instructions"))
	testing.expect(t, app.agents.set_instr_dirty)
	jobs_n = len(app.jobs)
	testing.expect(t, on_handle(app, ID_AG_SET_SAVE_BTN, .Activate))
	testing.expect(t, app.jobs[jobs_n].flag, "explicit instruction edit must send has_instructions=true")
	testing.expect_value(t, app.jobs[jobs_n].str2, "Concise new instructions")

	// 2. Saving allowed tools preserves unknown future tools alongside toggled known tools
	testing.expect(t, on_handle(app, ID_AG_SET_TAB_TOOLS, .Activate))
	testing.expect(t, on_handle(app, ID_AG_SET_TOOL_BTN_BASE + 11, .Activate)) // toggle post_message on
	jobs_n = len(app.jobs)
	testing.expect(t, on_handle(app, ID_AG_SET_TOOLS_SAVE_BTN, .Activate))
	testing.expect(t, strings.contains(app.jobs[jobs_n].str2, "read_messages"))
	testing.expect(t, strings.contains(app.jobs[jobs_n].str2, "read_sync_transcript"))
	testing.expect(t, strings.contains(app.jobs[jobs_n].str2, "post_message"))
	testing.expect(t, strings.contains(app.jobs[jobs_n].str2, "future_super_tool"))

	// 3. Escape dismisses settings_confirm_rev and auto_form_open
	app.agents.settings_confirm_rev = true
	testing.expect(t, on_key(app, .Escape, {}, false))
	testing.expect(t, !app.agents.settings_confirm_rev)

	app.agents.auto_form_open = true
	testing.expect(t, on_key(app, .Escape, {}, false))
	testing.expect(t, !app.agents.auto_form_open)

	// 4. submit_spawn_agent_full returns false on invalid/empty handle (preserves field on Enter)
	open_spawn_agent_panel(app)
	app.agent_handle_text = ""
	testing.expect(t, !submit_spawn_agent_full(app))

	// 5. Worker-safe reset flag drains cleanly on next build_canvas
	app.agents.profile_actor_id = "ag1"
	request_agents_ui_reset_for_workspace(app)
	testing.expect(t, app.agents.reset_pending)
	_ = build_canvas(app)
	testing.expect(t, !app.agents.reset_pending)
	testing.expect_value(t, app.agents.profile_actor_id, "")
}
