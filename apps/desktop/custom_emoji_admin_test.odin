#+test
package main

import "core:strings"
import "core:testing"
import "dagda:dagda"

import "awen:client"
import "awen:protocol"

// Minimal 1x1 red PNG for testing data URL decode & Dagda image caching.
TEST_PNG_DATA_URL :: "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

@(test)
test_cemoji_shortcode_and_audit_helpers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Shortcode normalization
	s1, ok1 := normalize_emoji_shortcode("  :Ship_It:  ")
	testing.expect(t, ok1)
	testing.expect_value(t, s1, "ship_it")

	s2, ok2 := normalize_emoji_shortcode("party-parrot-2")
	testing.expect(t, ok2)
	testing.expect_value(t, s2, "party-parrot-2")

	_, bad1 := normalize_emoji_shortcode("a")
	testing.expect(t, !bad1)
	_, bad2 := normalize_emoji_shortcode("bad emoji!")
	testing.expect(t, !bad2)
	_, bad3 := normalize_emoji_shortcode("dot.name")
	testing.expect(t, !bad3)

	// Filename suggestion
	testing.expect_value(t, suggest_emoji_shortcode_from_filename("/tmp/Ship It!!.PNG"), "ship_it")
	testing.expect_value(t, suggest_emoji_shortcode_from_filename("party-parrot.gif"), "party-parrot")

	// Audit action labels & tones
	lbl1, tone1 := audit_action_meta("agent.created")
	testing.expect_value(t, lbl1, "Agent Spawned")
	testing.expect_value(t, tone1, Audit_Tone.Ok)

	lbl2, tone2 := audit_action_meta("actor.revoked")
	testing.expect_value(t, lbl2, "Actor Revoked")
	testing.expect_value(t, tone2, Audit_Tone.Danger)

	lbl3, tone3 := audit_action_meta("channel.archived")
	testing.expect_value(t, lbl3, "Channel Archived")
	testing.expect_value(t, tone3, Audit_Tone.Warn)

	lbl4, tone4 := audit_action_meta("channel.unarchived")
	testing.expect_value(t, lbl4, "Channel Restored")
	testing.expect_value(t, tone4, Audit_Tone.Ok)

	// Relative / HH:MM formatting
	buf: [32]u8
	now: i64 = 1_700_000_000
	testing.expect_value(t, format_relative_or_hhmm(buf[:], now - 15, now), "just now")
	testing.expect_value(t, format_relative_or_hhmm(buf[:], now - 300, now), "5m ago")
	hhmm := format_relative_or_hhmm(buf[:], now - 7200, now)
	testing.expect_value(t, len(hhmm), 5)
	testing.expect(t, strings.contains(hhmm, ":"))

	// Data URL decode & round-trip
	raw, img_fmt, dok := decode_data_url_image(TEST_PNG_DATA_URL, context.temp_allocator)
	testing.expect(t, dok)
	testing.expect_value(t, img_fmt, Image_Source_Format.PNG)
	testing.expect(t, len(raw) > 20)
	re_enc := encode_image_data_url(raw, "image/png", context.temp_allocator)
	testing.expect_value(t, re_enc, TEST_PNG_DATA_URL)

	// Reject SVG & non-base64 data URIs
	_, _, bad_svg := decode_data_url_image("data:image/svg+xml;base64,PHN2Zz48L3N2Zz4=", context.temp_allocator)
	testing.expect(t, !bad_svg)
	_, _, bad_http := decode_data_url_image("https://example.com/a.png", context.temp_allocator)
	testing.expect(t, !bad_http)
}

@(test)
test_cemoji_inline_rendering_and_autocomplete :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := new(Desktop_App)
	defer free(app)
	client.state_init(&app.client_state)
	defer client.state_destroy(&app.client_state)
	admin_ext_init(app)
	defer admin_ext_destroy(app)

	app.theme = awen_dark_theme()
	app.signed_in = true
	app.composer_focused = true
	app.composer_dismiss = -1

	app.client_state.custom_emoji["ship_it"] = {
		id           = "emj_1",
		workspace_id = "ws1",
		shortcode    = "ship_it",
		image_url    = TEST_PNG_DATA_URL,
		created_by   = "u1",
	}
	app.client_state.custom_emoji["party_parrot"] = {
		id           = "emj_2",
		workspace_id = "ws1",
		shortcode    = "party_parrot",
		image_url    = TEST_PNG_DATA_URL,
		created_by   = "u1",
	}

	// Inline :slug: highlight alongside **bold**; unknown :nope: is not styled.
	rb: Msg_Row_Buf
	link_n := 0
	out := format_and_parse_message_body(app, dagda.Object_Id(999), "Ready **now** :ship_it: and :nope:!", &rb, &link_n)
	testing.expect_value(t, out, "Ready now :ship_it: and :nope:!")
	testing.expect_value(t, rb.span_count, 2)
	testing.expect_value(t, out[rb.spans[0].start:rb.spans[0].end], "now")
	testing.expect_value(t, out[rb.spans[1].start:rb.spans[1].end], ":ship_it:")
	testing.expect(t, rb.spans[0].start < rb.spans[1].start)

	// Composer :slug autocomplete
	kind, at, q := detect_composer_token("great work :shi", len("great work :shi"))
	testing.expect_value(t, kind, Autocomplete_Kind.Emoji)
	testing.expect_value(t, at, 11)
	testing.expect_value(t, q, "shi")

	copy(app.composer_buf[:], "great work :shi")
	app.composer_text = string(app.composer_buf[:len("great work :shi")])
	app.composer_caret = len(app.composer_text)
	app.composer_anchor = app.composer_caret
	refresh_composer_autocomplete(app)
	testing.expect_value(t, app.ac_kind, Autocomplete_Kind.Emoji)
	testing.expect_value(t, app.ac_count, 1)
	testing.expect_value(t, strings.trim_right(string(app.ac_inserts[0][:]), "\x00"), ":ship_it: ")
}

@(test)
test_admin_tabs_and_custom_emoji_canvas_invariants :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := new(Desktop_App)
	defer free(app)
	client.state_init(&app.client_state)
	defer client.state_destroy(&app.client_state)
	admin_ext_init(app)
	app.jobs = make([dynamic]Net_Job)
	app.search_hits = make([dynamic]protocol.Search_Hit)
	app.timeline_items = make([dynamic]Timeline_Item)
	app.timeline_id_to_idx = make(map[dagda.Object_Id]int)
	app.timeline_row_had_footer = make(map[dagda.Object_Id]bool)
	app.pending_attachments = make([dynamic]Pending_Attachment)
	defer {
		admin_ext_destroy(app)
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
	app.client_state.me = {id = "u1", kind = "human", handle = "alice", display_name = "Alice", status = "active"}
	app.client_state.active_workspace_id = "ws1"
	append(&app.client_state.workspaces, protocol.Workspace{id = "ws1", slug = "acme", name = "Acme Corp", role = "owner"})
	append(&app.client_state.actors, app.client_state.me)
	append(&app.client_state.channels, protocol.Channel{id = "ch1", workspace_id = "ws1", kind = "public", name = "general"})
	app.client_state.active_channel_id = "ch1"
	app.client_state.custom_emoji["ship_it"] = {
		id           = "emj_1",
		workspace_id = "ws1",
		shortcode    = "ship_it",
		image_url    = TEST_PNG_DATA_URL,
		created_by   = "u1",
		created_at   = 1_700_000_000,
	}

	// Populate archived channel & audit logs cleanly (cloning strings because admin_ext_destroy frees them).
	append(&app.admin_ext.archived_channels, protocol.Channel{
		id           = strings.clone("ch_arch1"),
		workspace_id = strings.clone("ws1"),
		kind         = strings.clone("public"),
		name         = strings.clone("legacy-ops"),
		topic        = strings.clone("Old migration notes"),
		archived_at  = 1_700_000_000,
	})
	append(&app.admin_ext.audit_logs, protocol.Audit_Log_Entry{
		id           = strings.clone("aud_1"),
		workspace_id = strings.clone("ws1"),
		actor_id     = strings.clone("u1"),
		action       = strings.clone("channel.archived"),
		target_id    = strings.clone("ch_arch1"),
		detail       = strings.clone("Archived #legacy-ops"),
		created_at   = 1_700_000_000,
	})

	check_invariants :: proc(t: ^testing.T, elements: []dagda.Canvas_Element, label: string) {
		seen := make(map[dagda.Object_Id]bool, len(elements), context.temp_allocator)
		for el in elements {
			testing.expectf(t, !(el.info.id in seen), "%s: duplicate Object_Id %d (%s)", label, el.info.id, el.info.role)
			seen[el.info.id] = true
		}
		// Verify no .Label is placed on top of any .Button in the admin/emoji range.
		for a in elements {
			if a.kind != .Button || a.info.id < 500 {
				continue
			}
			for b in elements {
				if b.kind != .Label || b.info.id < 3_800 || b.info.id > 3_999 {
					continue
				}
				ov_x := a.bounds.x < b.bounds.x + b.bounds.width && a.bounds.x + a.bounds.width > b.bounds.x
				ov_y := a.bounds.y < b.bounds.y + b.bounds.height && a.bounds.y + a.bounds.height > b.bounds.y
				testing.expectf(t, !(ov_x && ov_y), "%s: label %s overlaps button %s", label, b.info.role, a.info.role)
			}
		}
	}

	// 1. Archived tab
	app.right_panel = .Admin
	app.admin_tab = .Archived
	c_arch := build_canvas(app)
	check_invariants(t, c_arch.elements, "admin.archived")
	testing.expect_value(t, app.admin_ext.archived_row_count, 1)
	found_restore := false
	for el in c_arch.elements {
		if el.info.id == ID_ARCH_RESTORE_BASE {
			found_restore = true
			testing.expect_value(t, el.kind, dagda.Element_Kind.Button)
			testing.expect_value(t, el.text, "Restore")
		}
	}
	testing.expect(t, found_restore)

	// 2. Audit tab (admin)
	app.admin_tab = .Audit
	c_aud := build_canvas(app)
	check_invariants(t, c_aud.elements, "admin.audit")
	found_audit_card := false
	for el in c_aud.elements {
		if el.info.id == ID_AUDIT_CARD_BASE {
			found_audit_card = true
		}
	}
	testing.expect(t, found_audit_card)

	// 3. Audit tab (non-admin member shows forbidden card)
	app.client_state.workspaces[0].role = "member"
	c_aud_forb := build_canvas(app)
	check_invariants(t, c_aud_forb.elements, "admin.audit.forbidden")
	found_forb := false
	for el in c_aud_forb.elements {
		if el.info.id == ID_AUDIT_FORB_CARD {
			found_forb = true
		}
	}
	testing.expect(t, found_forb)
	app.client_state.workspaces[0].role = "owner"

	// 4. Custom Emoji tab (shows decoded thumbnail + :ship_it: + Delete)
	app.admin_tab = .Emoji
	c_emj := build_canvas(app)
	check_invariants(t, c_emj.elements, "admin.emoji")
	testing.expect_value(t, app.admin_ext.emoji_row_count, 1)
	found_thumb_img := false
	found_del_btn := false
	for el in c_emj.elements {
		if el.info.id == ID_CEMOJI_THUMB_BASE {
			found_thumb_img = (el.kind == .Image)
		}
		if el.info.id == ID_CEMOJI_DEL_BASE {
			found_del_btn = (el.kind == .Button && el.text == "Delete")
		}
	}
	testing.expect(t, found_thumb_img)
	testing.expect(t, found_del_btn)
}
