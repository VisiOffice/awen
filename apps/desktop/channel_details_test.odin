#+test
package main

import "core:strings"
import "core:testing"
import "dagda:dagda"

import "awen:client"
import "awen:protocol"

@(private = "file")
make_test_ch_det_app :: proc() -> ^Desktop_App {
	app := new(Desktop_App)
	client.state_init(&app.client_state)
	app.jobs = make([dynamic]Net_Job)
	app.search_hits = make([dynamic]protocol.Search_Hit)
	app.timeline_items = make([dynamic]Timeline_Item)
	app.timeline_id_to_idx = make(map[dagda.Object_Id]int)
	app.timeline_row_had_footer = make(map[dagda.Object_Id]bool)
	app.pending_attachments = make([dynamic]Pending_Attachment)
	app.theme = awen_dark_theme()
	app.signed_in = true
	app.client_state.has_me = true
	app.client_state.me = {id = "u1", kind = "human", handle = "alice", display_name = "Alice", status = "active"}
	app.client_state.active_workspace_id = "ws1"
	append(&app.client_state.workspaces, protocol.Workspace{id = "ws1", slug = "regatlas", name = "RegAtlas, LLC", role = "owner"})
	append(&app.client_state.actors, app.client_state.me)
	append(&app.client_state.actors, protocol.Actor{id = "u2", kind = "human", handle = "bob", display_name = "Bob", status = "active"})
	append(&app.client_state.actors, protocol.Actor{id = "ag1", kind = "agent", handle = "codex-bot", display_name = "Codex Bot", owner_actor_id = "u1", status = "active"})
	append(&app.client_state.actors, protocol.Actor{id = "ag2", kind = "agent", handle = "revoked-bot", display_name = "Revoked Bot", status = "revoked"})
	app.client_state.online_actor_ids["u1"] = true
	app.client_state.online_actor_ids["ag1"] = true
	return app
}

@(private = "file")
destroy_test_ch_det_app :: proc(app: ^Desktop_App) {
	// Free any cloned strings inside queued Net_Job items before deleting app.jobs.
	for &j in app.jobs {
		if j.str1 != "" { delete(j.str1) }
		if j.str2 != "" { delete(j.str2) }
		if j.str3 != "" { delete(j.str3) }
		for i in 0 ..< min(j.att_count, MAX_PENDING_ATTACHMENTS) {
			if j.att_ids[i] != "" { delete(j.att_ids[i]) }
		}
	}
	for k in app.client_state.notif_level_by_channel {
		delete(k)
	}
	clear(&app.client_state.notif_level_by_channel)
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
seed_test_members :: proc(app: ^Desktop_App, ch_id: string, entries: []protocol.Channel_Member_Info) {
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
test_channel_details_helpers_and_rbac :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Notification level normalization & labels.
	testing.expect_value(t, normalize_notif_level(""), "all")
	testing.expect_value(t, normalize_notif_level("all"), "all")
	testing.expect_value(t, normalize_notif_level("mentions"), "mentions")
	testing.expect_value(t, normalize_notif_level("muted"), "muted")
	testing.expect_value(t, normalize_notif_level("unknown"), "all")
	testing.expect_value(t, notif_level_header_label("all"), "Notifs")
	testing.expect_value(t, notif_level_header_label("mentions"), "@ Only")
	testing.expect_value(t, notif_level_header_label("muted"), "Muted")

	// Member removal RBAC parity with server/store_pins.odin.
	me := protocol.Actor{id = "u1", kind = "human", status = "active"}
	testing.expect(t, !can_remove_channel_member("public", "u2", me, true, true, "owner"))
	testing.expect(t, !can_remove_channel_member("dm", "u2", me, true, true, "owner"))
	testing.expect(t, can_remove_channel_member("private", "u1", me, true, false, "member")) // self-leave
	testing.expect(t, can_remove_channel_member("private", "u2", me, true, true, "member"))  // workspace admin
	testing.expect(t, can_remove_channel_member("private", "u2", me, true, false, "owner"))  // channel owner
	testing.expect(t, !can_remove_channel_member("private", "u2", me, true, false, "member"))

	// Non-member candidate filtering & sorting.
	actors := []protocol.Actor{
		{id = "u1", kind = "human", handle = "alice", display_name = "Alice", status = "active"},
		{id = "u2", kind = "human", handle = "bob", display_name = "Bob", status = "active"},
		{id = "u3", kind = "human", handle = "carol", display_name = "Carol", status = "active"},
		{id = "ag1", kind = "agent", handle = "codex", display_name = "Codex", status = "active"},
		{id = "ag2", kind = "agent", handle = "old", display_name = "Old", status = "revoked"},
	}
	members := make(map[string]bool)
	defer delete(members)
	members["u1"] = true

	online := make(map[string]bool)
	defer delete(online)
	online["ag1"] = true
	online["u3"] = true

	cands := collect_non_member_candidates(actors, members, online)
	testing.expect_value(t, len(cands), 3)
	testing.expect_value(t, cands[0].id, "u3")  // online human
	testing.expect_value(t, cands[1].id, "ag1") // online agent
	testing.expect_value(t, cands[2].id, "u2")  // offline human
}

@(test)
test_channel_details_canvas_and_interactions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := make_test_ch_det_app()
	defer destroy_test_ch_det_app(app)

	append(&app.client_state.channels, protocol.Channel{
		id           = "ch_gen",
		workspace_id = "ws1",
		kind         = "public",
		name         = "general",
		topic        = "Company updates",
	})
	append(&app.client_state.channels, protocol.Channel{
		id           = "ch_priv",
		workspace_id = "ws1",
		kind         = "private",
		name         = "ops-secret",
		topic        = "Incident runbooks",
	})
	append(&app.client_state.channels, protocol.Channel{
		id           = "ch_dm",
		workspace_id = "ws1",
		kind         = "dm",
		name         = "Bob",
	})
	app.client_state.active_channel_id = "ch_priv"

	seed_test_members(app, "ch_priv", {
		{actor = app.client_state.me, role = "owner", joined_at = 10},
		{actor = app.client_state.actors[2], role = "member", joined_at = 20}, // codex-bot
	})

	check_invariants :: proc(t: ^testing.T, elements: []dagda.Canvas_Element, label: string) {
		seen := make(map[dagda.Object_Id]bool, len(elements), context.temp_allocator)
		for el in elements {
			testing.expectf(t, !(el.info.id in seen), "%s: duplicate Object_Id %d (%s)", label, el.info.id, el.info.role)
			seen[el.info.id] = true
		}
		// Verify no .Label is overlaid on top of any .Button in the 3_000..3_199 range.
		for a in elements {
			if a.kind != .Button || a.info.id < 3_000 || a.info.id > 3_199 {
				continue
			}
			for b in elements {
				if b.kind != .Label {
					continue
				}
				overlap := a.bounds.x < b.bounds.x + b.bounds.width &&
					a.bounds.x + a.bounds.width > b.bounds.x &&
					a.bounds.y < b.bounds.y + b.bounds.height &&
					a.bounds.y + a.bounds.height > b.bounds.y
				testing.expectf(t, !overlap, "%s: label %s (%d) overlaps button %s (%d)", label, b.info.role, b.info.id, a.info.role, a.info.id)
			}
		}
	}

	// 1. Open Channel Details via header Details button.
	testing.expect(t, on_handle(app, ID_CH_DET_HDR_BTN, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Channel_Details)
	testing.expect_value(t, app.ch_det.name_text, "ops-secret")
	testing.expect_value(t, app.ch_det.topic_text, "Incident runbooks")

	// Open Add Member inline picker too.
	testing.expect(t, on_handle(app, ID_CH_DET_ADD_TOGGLE_BTN, .Activate))
	testing.expect(t, app.ch_det.add_member_open)

	canvas_priv := build_canvas(app)
	check_invariants(t, canvas_priv.elements, "private_channel_details")
	testing.expect_value(t, app.ch_det.vis_count, 2)     // Alice + Codex Bot
	testing.expect_value(t, app.ch_det.add_row_count, 1) // Bob is non-member (revoked-bot excluded)

	// 2. Rename & Edit Topic -> Save Changes enqueues Update_Channel_Details.
	testing.expect(t, on_text_commit(app, ID_CH_DET_NAME_FLD, "Ops Core"))
	testing.expect(t, on_text_commit(app, ID_CH_DET_TOPIC_FLD, "On-call & deploys"))
	jobs_before := len(app.jobs)
	testing.expect(t, on_handle(app, ID_CH_DET_SAVE_BTN, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_before + 1)
	last_job := app.jobs[len(app.jobs) - 1]
	testing.expect_value(t, last_job.kind, Net_Job_Kind.Update_Channel_Details)
	testing.expect_value(t, last_job.str1, "ch_priv")
	testing.expect_value(t, last_job.str2, "ops-core")
	testing.expect_value(t, last_job.str3, "On-call & deploys")
	testing.expect(t, last_job.flag)
	testing.expect_value(t, last_job.num, i64(1))

	// 3. One-click Add Member button enqueues Add_Channel_Member for Bob.
	jobs_before = len(app.jobs)
	testing.expect(t, on_handle(app, ID_CH_DET_ADD_BTN_BASE, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_before + 1)
	testing.expect_value(t, app.jobs[len(app.jobs) - 1].kind, Net_Job_Kind.Add_Channel_Member)
	testing.expect_value(t, app.jobs[len(app.jobs) - 1].str2, "u2")

	// 4. Remove member button enqueues Remove_Channel_Member.
	jobs_before = len(app.jobs)
	testing.expect(t, on_handle(app, ID_CH_DET_MEM_REMOVE_BASE + 1, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_before + 1)
	testing.expect_value(t, app.jobs[len(app.jobs) - 1].kind, Net_Job_Kind.Remove_Channel_Member)
	testing.expect_value(t, app.jobs[len(app.jobs) - 1].str2, "ag1")

	// 5. Header Notification Menu popover open + select Muted -> updates state & sidebar.
	testing.expect(t, on_handle(app, ID_CH_DET_NOTIF_BTN, .Activate))
	testing.expect(t, app.ch_det.notif_menu_open)
	canvas_pop := build_canvas(app)
	check_invariants(t, canvas_pop.elements, "notif_popover")
	testing.expect_value(t, app.popovers[3].info.id, ID_CH_DET_NOTIF_POP)
	testing.expect_value(t, len(app.popovers[3].items), 3)

	testing.expect(t, on_popover(app, {popover_id = ID_CH_DET_NOTIF_POP, kind = .Accept, item_id = ID_CH_DET_NOTIF_OPT_MUT}))
	testing.expect(t, !app.ch_det.notif_menu_open)
	testing.expect_value(t, app.client_state.notif_level_by_channel["ch_priv"], "muted")

	// 6. Archive button & Undo Unarchive card on #general.
	jobs_before = len(app.jobs)
	testing.expect(t, on_handle(app, ID_CH_DET_ARCHIVE_BTN, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_before + 1)
	testing.expect_value(t, app.jobs[len(app.jobs) - 1].kind, Net_Job_Kind.Archive_Channel)

	ch_det_record_archived(app, "ch_priv", "ops-secret")
	app.client_state.active_channel_id = "ch_gen"
	seed_test_members(app, "ch_gen", {{actor = app.client_state.me, role = "owner"}})
	canvas_gen := build_canvas(app)
	check_invariants(t, canvas_gen.elements, "general_with_undo_unarchive")

	jobs_before = len(app.jobs)
	testing.expect(t, on_handle(app, ID_CH_DET_UNARCHIVE_UNDO_BTN, .Activate))
	testing.expect_value(t, len(app.jobs), jobs_before + 1)
	testing.expect_value(t, app.jobs[len(app.jobs) - 1].kind, Net_Job_Kind.Unarchive_Channel)
	testing.expect_value(t, app.jobs[len(app.jobs) - 1].str1, "ch_priv")

	// 7. DM channel details & Command Palette action toggle.
	app.client_state.active_channel_id = "ch_dm"
	seed_test_members(app, "ch_dm", {{actor = app.client_state.me, role = "member"}})
	canvas_dm := build_canvas(app)
	check_invariants(t, canvas_dm.elements, "dm_channel_details")

	testing.expect(t, on_action(app, {name = "awen.channel_details"}))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.None)
	testing.expect(t, on_action(app, {name = "awen.channel_details"}))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Channel_Details)
}
