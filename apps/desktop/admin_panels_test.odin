#+test
package main

import "core:strings"
import "core:testing"
import "dagda:dagda"

import "awen:client"
import "awen:protocol"

@(test)
test_admin_helpers_and_sanitization :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Token preview truncation & short passthrough
	buf: [64]u8
	testing.expect_value(t, format_token_preview(buf[:], "awen_short_123"), "awen_short_123")
	long_tok := "awen_ag_0123456789abcdef0123456789abcdef99887766"
	prev := format_token_preview(buf[:], long_tok)
	testing.expect(t, strings.has_prefix(prev, "awen_ag_01234567"))
	testing.expect(t, strings.has_suffix(prev, "99887766"))
	testing.expect(t, len(prev) < len(long_tok))

	// RBAC admin check parity with web
	human := protocol.Actor{id = "u1", kind = "human", status = "active"}
	agent := protocol.Actor{id = "a1", kind = "agent", status = "active"}
	testing.expect(t, is_workspace_admin_for(human, true, {role = "owner"}))
	testing.expect(t, is_workspace_admin_for(human, true, {role = "admin"}))
	testing.expect(t, is_workspace_admin_for(human, true, {role = ""}))
	testing.expect(t, !is_workspace_admin_for(human, true, {role = "member"}))
	testing.expect(t, !is_workspace_admin_for(agent, true, {role = "owner"}))
	testing.expect(t, !is_workspace_admin_for(human, false, {role = "owner"}))

	// Channel name normalization
	testing.expect_value(t, sanitize_channel_name_input(" #Release Prep! "), "release-prep")
	testing.expect_value(t, sanitize_channel_name_input("ops_team"), "ops_team")
	testing.expect_value(t, sanitize_channel_name_input("  ###  "), "")
}

@(test)
test_dm_candidates_and_agent_sorting :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	actors := []protocol.Actor{
		{id = "me", kind = "human", handle = "alice", display_name = "Alice", status = "active"},
		{id = "u2", kind = "human", handle = "zoe", display_name = "Zoe", status = "active"},
		{id = "u3", kind = "human", handle = "bob", display_name = "Bob", status = "active"},
		{id = "ag1", kind = "agent", handle = "scout", display_name = "Scout Bot", status = "active", created_at = 100},
		{id = "ag2", kind = "agent", handle = "oldbot", display_name = "Old Bot", status = "revoked", created_at = 200},
		{id = "ag3", kind = "agent", handle = "codex", display_name = "Codex", status = "active", created_at = 300},
	}
	online := make(map[string]bool)
	defer delete(online)
	online["u2"] = true
	online["ag1"] = true

	// Online first (humans before agents), then offline (humans before agents), excluding me & revoked.
	cands := collect_dm_candidates(actors, "me", online, "")
	testing.expect_value(t, len(cands), 4)
	testing.expect_value(t, cands[0].id, "u2")  // online human
	testing.expect_value(t, cands[1].id, "ag1") // online agent
	testing.expect_value(t, cands[2].id, "u3")  // offline human
	testing.expect_value(t, cands[3].id, "ag3") // offline agent

	// Filter query strips leading @ and matches handle or display_name
	filtered := collect_dm_candidates(actors, "me", online, "@cod")
	testing.expect_value(t, len(filtered), 1)
	testing.expect_value(t, filtered[0].handle, "codex")

	// Agent sorting: active first (newest first), then revoked
	agents := collect_workspace_agents(actors)
	testing.expect_value(t, len(agents), 3)
	testing.expect_value(t, agents[0].id, "ag3")
	testing.expect_value(t, agents[1].id, "ag1")
	testing.expect_value(t, agents[2].id, "ag2")
}

@(test)
test_dm_selection_and_token_wipe :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := new(Desktop_App)
	defer free(app)

	testing.expect(t, new_dm_toggle_selected(app, "u2"))
	testing.expect(t, new_dm_toggle_selected(app, "ag1"))
	testing.expect_value(t, app.new_dm_selected_count, 2)
	testing.expect(t, new_dm_is_selected(app, "u2"))
	testing.expect(t, new_dm_is_selected(app, "ag1"))

	testing.expect(t, new_dm_toggle_selected(app, "u2"))
	testing.expect_value(t, app.new_dm_selected_count, 1)
	testing.expect(t, !new_dm_is_selected(app, "u2"))
	testing.expect(t, new_dm_is_selected(app, "ag1"))

	new_dm_clear_selected(app)
	testing.expect_value(t, app.new_dm_selected_count, 0)

	// Minted token wipe zeros underlying bytes
	tok := "awen_ag_secret_token_value"
	copy(app.minted_agent_token_buf[:len(tok)], tok)
	app.minted_agent_token = string(app.minted_agent_token_buf[:len(tok)])
	app.minted_token_copied = true
	clear_minted_agent_token(app)
	testing.expect_value(t, app.minted_agent_token, "")
	testing.expect(t, !app.minted_token_copied)
	for b in app.minted_agent_token_buf {
		testing.expect_value(t, b, u8(0))
	}
}

@(test)
test_new_panels_and_dropdown_canvas_invariants :: proc(t: ^testing.T) {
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
	defer {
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
	append(&app.client_state.workspaces, protocol.Workspace{id = "ws1", slug = "regatlas", name = "RegAtlas, LLC", role = "owner"})
	append(&app.client_state.actors, app.client_state.me)
	append(&app.client_state.actors, protocol.Actor{id = "u2", kind = "human", handle = "bob", display_name = "Bob", status = "active"})
	append(&app.client_state.actors, protocol.Actor{id = "ag1", kind = "agent", handle = "codex-bot", display_name = "Codex Bot", owner_actor_id = "u1", status = "active"})
	append(&app.client_state.channels, protocol.Channel{id = "ch1", workspace_id = "ws1", kind = "public", name = "general"})
	app.client_state.active_channel_id = "ch1"

	check_unique_ids :: proc(t: ^testing.T, elements: []dagda.Canvas_Element, label: string) {
		seen := make(map[dagda.Object_Id]bool, len(elements), context.temp_allocator)
		for el in elements {
			testing.expectf(t, !(el.info.id in seen), "%s: duplicate Object_Id %d (%s)", label, el.info.id, el.info.role)
			seen[el.info.id] = true
		}
	}

	// 1. Workspace dropdown open (even with 1 workspace!)
	app.ws_picker_open = true
	canvas_dd := build_canvas(app)
	check_unique_ids(t, canvas_dd.elements, "dropdown")
	testing.expect_value(t, app.popovers[2].info.id, ID_WS_POP)
	testing.expect_value(t, len(app.popovers[2].items), 4) // 1 workspace + Admin + Invite + Preferences
	testing.expect_value(t, app.popovers[2].items[1], ID_WS_POP_ADMIN)
	testing.expect_value(t, app.popovers[2].items[2], ID_WS_POP_INVITE)
	testing.expect_value(t, app.popovers[2].items[3], ID_PREFS_WS_POP_ITEM)

	// 2. Admin Agents tab with minted token card
	app.ws_picker_open = false
	tok := "awen_ag_0123456789abcdef0123456789abcdef"
	copy(app.minted_agent_token_buf[:len(tok)], tok)
	app.minted_agent_token = string(app.minted_agent_token_buf[:len(tok)])
	copy(app.minted_agent_handle_buf[:9], "codex-bot")
	app.minted_agent_handle = string(app.minted_agent_handle_buf[:9])
	open_admin_panel(app, .Agents)
	canvas_ag := build_canvas(app)
	check_unique_ids(t, canvas_ag.elements, "admin.agents")
	testing.expect_value(t, app.admin_agent_count, 1)

	// 3. Admin Settings tab
	open_admin_panel(app, .Settings)
	canvas_st := build_canvas(app)
	check_unique_ids(t, canvas_st.elements, "admin.settings")
	testing.expect_value(t, app.ws_rename_text, "RegAtlas, LLC")

	// 4. Create Channel panel
	open_new_channel_panel(app)
	canvas_ch := build_canvas(app)
	check_unique_ids(t, canvas_ch.elements, "new_channel")

	// 5. New DM panel
	open_new_dm_panel(app)
	canvas_dm := build_canvas(app)
	check_unique_ids(t, canvas_dm.elements, "new_dm")
	testing.expect_value(t, app.new_dm_row_count, 2) // Bob + Codex Bot
}
