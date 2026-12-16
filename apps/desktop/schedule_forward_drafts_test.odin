#+test
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "dagda:dagda"

import "awen:client"
import "awen:protocol"

@(private = "file")
sfd_test_free_jobs :: proc(app: ^Desktop_App) {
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
sfd_rects_overlap :: proc(a, b: dagda.Rect) -> bool {
	return a.x < b.x + b.width && a.x + a.width > b.x && a.y < b.y + b.height && a.y + a.height > b.y
}

@(test)
test_search_filter_chips_toggle_and_active :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Toggle on/off while preserving free text
	q := toggle_search_filter_token("deploy", "in:#general")
	testing.expect_value(t, q, "deploy in:#general")
	testing.expect(t, search_query_has_filter_token(q, "in:#general"))
	testing.expect(t, search_query_has_filter_token(q, "in:general"))

	q = toggle_search_filter_token(q, "has:link")
	testing.expect_value(t, q, "deploy in:#general has:link")
	testing.expect(t, search_query_has_filter_token(q, "has:link"))

	// Toggling same token again removes it cleanly
	q = toggle_search_filter_token(q, "in:#general")
	testing.expect_value(t, q, "deploy has:link")
	testing.expect(t, !search_query_has_filter_token(q, "in:#general"))

	// has:attachment canonicalizes to has:file
	testing.expect(t, search_query_has_filter_token("report has:attachment", "has:file"))
	q2 := toggle_search_filter_token("report has:attachment", "has:file")
	testing.expect_value(t, q2, "report")

	// Chip click handler updates search_text and enqueues search
	app := new(Desktop_App)
	defer free(app)
	client.state_init(&app.client_state)
	defer client.state_destroy(&app.client_state)
	app.jobs = make([dynamic]Net_Job)
	app.search_hits = make([dynamic]protocol.Search_Hit)
	init_schedule_forward_drafts(app)
	defer {
		sfd_test_free_jobs(app)
		destroy_schedule_forward_drafts(app)
		delete(app.jobs)
		delete(app.search_hits)
	}

	app.client_state.has_me = true
	app.client_state.me = {id = "u1", handle = "alice", display_name = "Alice"}
	append(&app.client_state.channels, protocol.Channel{id = "ch1", name = "engineering", kind = "public"})
	app.client_state.active_channel_id = "ch1"

	testing.expect(t, handle_search_chip_click(app, ID_SEARCH_CHIP_IN))
	testing.expect_value(t, app.search_text, "in:#engineering")
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Run_Search)

	testing.expect(t, handle_search_chip_click(app, ID_SEARCH_CHIP_FROM))
	testing.expect_value(t, app.search_text, "in:#engineering from:@alice")
	testing.expect(t, handle_search_chip_click(app, ID_SEARCH_CHIP_FILE))
	testing.expect_value(t, app.search_text, "in:#engineering from:@alice has:file")
	testing.expect(t, handle_search_chip_click(app, ID_SEARCH_CHIP_LINK))
	testing.expect_value(t, app.search_text, "in:#engineering from:@alice has:file has:link")

	testing.expect(t, handle_search_chip_click(app, ID_SEARCH_CHIP_CLEAR))
	testing.expect_value(t, app.search_text, "")
}

@(test)
test_scheduled_time_math_and_formatting :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 2026-12-16 12:00:00 UTC
	now_ts: i64 = 1797422400
	t30, e30 := compute_scheduled_send_at(.In_30m, "", now_ts)
	testing.expect_value(t, e30, "")
	testing.expect_value(t, t30, now_ts + 1800)

	t2h, e2h := compute_scheduled_send_at(.In_2h, "", now_ts)
	testing.expect_value(t, e2h, "")
	testing.expect_value(t, t2h, now_ts + 7200)

	tom, etom := compute_scheduled_send_at(.Tomorrow_9am, "", now_ts)
	testing.expect_value(t, etom, "")
	testing.expect(t, tom > now_ts)
	testing.expect_value(t, tom % 86400, i64(9 * 3600))

	tc, ec := compute_scheduled_send_at(.Custom_Minutes, "45", now_ts)
	testing.expect_value(t, ec, "")
	testing.expect_value(t, tc, now_ts + 45 * 60)

	_, bad1 := compute_scheduled_send_at(.Custom_Minutes, "0", now_ts)
	testing.expect(t, bad1 != "")
	_, bad2 := compute_scheduled_send_at(.Custom_Minutes, "abc", now_ts)
	testing.expect(t, bad2 != "")
	_, bad3 := compute_scheduled_send_at(.Custom_Minutes, "99999", now_ts)
	testing.expect(t, bad3 != "")

	buf: [32]u8
	fmt_s := format_scheduled_time(buf[:], now_ts)
	testing.expect_value(t, fmt_s, "Dec 16 12:00")

	// Opening Scheduled panel pre-fills from composer_text
	app := new(Desktop_App)
	defer free(app)
	app.jobs = make([dynamic]Net_Job)
	init_schedule_forward_drafts(app)
	defer {
		sfd_test_free_jobs(app)
		destroy_schedule_forward_drafts(app)
		delete(app.jobs)
	}
	copy(app.composer_buf[:18], "Ship release notes")
	app.composer_text = string(app.composer_buf[:18])
	open_scheduled_panel(app)
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Scheduled)
	testing.expect_value(t, app.sched_body_text, "Ship release notes")
}

@(test)
test_copy_link_and_forward_quote_formatting :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	url := build_message_link_url("https://chat.visioffice.app/", "acme", "ch_123", "msg_456")
	testing.expect_value(t, url, "https://chat.visioffice.app/acme/channels/ch_123/messages/msg_456")

	url_fb := build_message_link_url("", "", "ch_1", "msg_2")
	testing.expect_value(t, url_fb, "https://chat.visioffice.app/workspace/channels/ch_1/messages/msg_2")

	// Forwarded message with note, multiline body, and attachments
	fwd := build_forwarded_message_body("Alice", "#general", "Line one\nLine two", "spec.pdf, diagram.png", "FYI team")
	testing.expect_value(t, fwd, "FYI team\n\n> **Alice** · #general\n> Line one\n> Line two\n> 📎 spec.pdf, diagram.png")

	// Forwarded message without note or attachments
	fwd_plain := build_forwarded_message_body("Bob", "Carol", "Heads up!", "", "   ")
	testing.expect_value(t, fwd_plain, "> **Bob** · Carol\n> Heads up!")
}

@(test)
test_drafts_channel_thread_switch_and_disk_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tmp_path := fmt.tprintf("/tmp/awen_drafts_test_%d.json", protocol.now_unix())
	defer _ = os.remove(tmp_path)

	app := new(Desktop_App)
	defer free(app)
	init_schedule_forward_drafts(app)
	app.drafts_path_override = tmp_path
	defer destroy_schedule_forward_drafts(app)

	// Start in ch1, type a draft
	sync_drafts_for_active_context(app, "ch1", "")
	copy(app.composer_buf[:17], "Draft for general")
	app.composer_text = string(app.composer_buf[:17])
	set_channel_draft(app, "ch1", app.composer_text)

	// Switch to ch2 -> ch1 draft preserved, ch2 composer empty
	sync_drafts_for_active_context(app, "ch2", "msg_root_1")
	testing.expect_value(t, app.composer_text, "")
	testing.expect(t, has_channel_draft(app, "ch1"))
	testing.expect(t, !has_channel_draft(app, "ch2"))

	// Type draft in ch2 and thread msg_root_1
	copy(app.composer_buf[:13], "Draft for ops")
	app.composer_text = string(app.composer_buf[:13])
	set_channel_draft(app, "ch2", app.composer_text)
	copy(app.thread_buf[:16], "Thread reply WIP")
	app.thread_text = string(app.thread_buf[:16])
	set_thread_draft(app, "msg_root_1", app.thread_text)

	// Switch back to ch1 and a different thread -> ch1 draft restored, new thread empty
	sync_drafts_for_active_context(app, "ch1", "msg_root_2")
	testing.expect_value(t, app.composer_text, "Draft for general")
	testing.expect_value(t, app.thread_text, "")

	// Switch back to msg_root_1 -> thread draft restored
	sync_drafts_for_active_context(app, "ch1", "msg_root_1")
	testing.expect_value(t, app.thread_text, "Thread reply WIP")

	// Blank draft prunes entry cleanly
	set_channel_draft(app, "ch2", "   ")
	testing.expect(t, !has_channel_draft(app, "ch2"))

	// Reload into a brand-new Desktop_App from disk JSON
	app2 := new(Desktop_App)
	defer free(app2)
	init_schedule_forward_drafts(app2)
	app2.drafts_path_override = tmp_path
	defer destroy_schedule_forward_drafts(app2)

	testing.expect(t, load_drafts_from_disk(app2))
	testing.expect_value(t, get_channel_draft(app2, "ch1"), "Draft for general")
	testing.expect_value(t, get_channel_draft(app2, "ch2"), "")
	testing.expect_value(t, get_thread_draft(app2, "msg_root_1"), "Thread reply WIP")
}

@(test)
test_sfd_panels_canvas_invariants_and_no_overlaps :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := new(Desktop_App)
	defer free(app)
	client.state_init(&app.client_state)
	defer client.state_destroy(&app.client_state)
	app.jobs = make([dynamic]Net_Job)
	app.search_hits = make([dynamic]protocol.Search_Hit)
	app.timeline_items = make([dynamic]Timeline_Item)
	app.timeline_id_to_idx = make(map[dagda.Object_Id]int)
	app.timeline_row_had_footer = make(map[dagda.Object_Id]bool)
	app.pending_attachments = make([dynamic]Pending_Attachment)
	init_schedule_forward_drafts(app)
	defer {
		sfd_test_free_jobs(app)
		destroy_schedule_forward_drafts(app)
		destroy_attachment_state(app)
		delete(app.jobs)
		delete(app.search_hits)
		delete(app.timeline_items)
		delete(app.timeline_id_to_idx)
		delete(app.timeline_row_had_footer)
	}

	app.theme = awen_dark_theme()
	app.signed_in = true
	app.client_state.has_me = true
	app.client_state.me = {id = "u1", kind = "human", handle = "alice", display_name = "Alice Johnson", status = "active"}
	app.client_state.active_workspace_id = "ws1"
	append(&app.client_state.workspaces, protocol.Workspace{id = "ws1", slug = "acme", name = "Acme Corp", role = "owner"})
	append(&app.client_state.actors, app.client_state.me)
	append(&app.client_state.actors, protocol.Actor{id = "u2", kind = "human", handle = "bob", display_name = "Bob Smith", status = "active"})
	append(&app.client_state.channels, protocol.Channel{id = "ch1", workspace_id = "ws1", kind = "public", name = "general"})
	append(&app.client_state.channels, protocol.Channel{id = "ch2", workspace_id = "ws1", kind = "public", name = "engineering"})
	append(&app.client_state.channels, protocol.Channel{id = "dm1", workspace_id = "ws1", kind = "dm", name = "Bob Smith"})
	app.client_state.active_channel_id = "ch1"

	// Add an own message and a peer message to ch1
	msgs := make([dynamic]protocol.Message)
	append(&msgs, protocol.Message{
		id         = "msg1",
		channel_id = "ch1",
		author_id  = "u1",
		body       = "Hello world from Alice!",
		created_at = 1797422400,
	})
	append(&msgs, protocol.Message{
		id         = "msg2",
		channel_id = "ch1",
		author_id  = "u2",
		body       = "Check out https://visioffice.app for details",
		created_at = 1797422500,
	})
	app.client_state.messages_by_channel["ch1"] = msgs

	// Seed a draft in ch2 so sidebar draft indicator is exercised too
	set_channel_draft(app, "ch2", "WIP engineering update", persist = false)

	check_invariants :: proc(t: ^testing.T, elements: []dagda.Canvas_Element, label: string) {
		seen := make(map[dagda.Object_Id]bool, len(elements), context.temp_allocator)
		for el in elements {
			testing.expectf(t, !(el.info.id in seen), "%s: duplicate Object_Id %d (%s)", label, el.info.id, el.info.role)
			seen[el.info.id] = true
		}
		// Critical Dagda rule: NO .Label placed on top of any #34 panel/chip/composer .Button (3_400..3_699)
		for btn in elements {
			if btn.kind != .Button {
				continue
			}
			if btn.info.id >= 3_400 && btn.info.id <= 3_699 {
				for lbl in elements {
					if lbl.kind != .Label || strings.has_prefix(lbl.info.role, "message.") || strings.has_prefix(lbl.info.role, "timeline.") {
						continue
					}
					testing.expectf(
						t,
						!sfd_rects_overlap(btn.bounds, lbl.bounds),
						"%s: label %s (%d) overlaps button %s (%d)",
						label, lbl.info.role, lbl.info.id, btn.info.role, btn.info.id,
					)
				}
			}
			// Per-row Fwd/Link buttons (12_400..12_699) must never overlap message author or timestamp meta labels
			if btn.info.id >= 12_400 && btn.info.id <= 12_699 {
				for lbl in elements {
					if lbl.kind != .Label || (lbl.info.role != "message.author" && lbl.info.role != "message.meta") {
						continue
					}
					testing.expectf(
						t,
						!sfd_rects_overlap(btn.bounds, lbl.bounds),
						"%s: header label %s (%d) overlaps row button %s (%d)",
						label, lbl.info.role, lbl.info.id, btn.info.role, btn.info.id,
					)
				}
			}
		}
	}

	// 1. Search panel with filter chips
	app.right_panel = .Search
	c_search := build_canvas(app)
	check_invariants(t, c_search.elements, "search_chips")
	found_in_chip := false
	found_clear_chip := false
	for el in c_search.elements {
		if el.info.id == ID_SEARCH_CHIP_IN    { found_in_chip = true }
		if el.info.id == ID_SEARCH_CHIP_CLEAR { found_clear_chip = true }
	}
	testing.expect(t, found_in_chip)
	testing.expect(t, found_clear_chip)

	// 2. Scheduled Messages panel with 1 pending scheduled message
	append(&app.scheduled_messages, protocol.Scheduled_Message{
		id         = strings.clone("sch_1"),
		channel_id = strings.clone("ch1"),
		author_id  = strings.clone("u1"),
		body       = strings.clone("Reminder: standup in 10 mins"),
		send_at    = 1797426000,
	})
	open_scheduled_panel(app)
	c_sched := build_canvas(app)
	check_invariants(t, c_sched.elements, "scheduled_panel")
	testing.expect_value(t, app.sched_item_count, 1)

	// 3. Forward Message panel
	testing.expect(t, open_forward_panel(app, "ch1", "msg1"))
	c_fwd := build_canvas(app)
	check_invariants(t, c_fwd.elements, "forward_panel")
	testing.expect_value(t, app.fwd_dest_count, 3)

	// 4. Verify message_actions_reserve keeps author/meta clear of action buttons at 1280 and 960
	for row_w in ([]f32{712, 658, 412}) {
		for is_own in ([]bool{true, false}) {
			res := message_actions_reserve(row_w, is_own)
			tight := row_w < 500
			// Compute actual leftmost action x from layout_ui formula
			ax := row_w - 10
			ax -= (tight ? f32(24) : f32(26)) + 2 // React
			ax -= (tight ? f32(28) : f32(34)) + 2 // Link
			ax -= (tight ? f32(28) : f32(34)) + 2 // Fwd
			ax -= (tight ? f32(32) : f32(42)) + 2 // Save
			ax -= (tight ? f32(26) : f32(42)) + 2 // Pin
			ax -= (tight ? f32(28) : f32(48)) + 2 // Thread/Rep
			if is_own {
				ax -= (tight ? f32(24) : f32(30)) + 2 // Del
				ax -= (tight ? f32(24) : f32(34)) + 2 // Edit/Ed
			}
			header_right := row_w - res
			testing.expectf(
				t,
				header_right <= ax - 4,
				"row_w=%.0f own=%v: header_right=%.1f overlaps leftmost action ax=%.1f",
				row_w, is_own, header_right, ax,
			)
		}
	}
}
