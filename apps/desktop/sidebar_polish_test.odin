#+test
package main

import "core:strings"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

@(private = "file")
sp_free_jobs :: proc(app: ^Desktop_App) {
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
sp_rects_overlap :: proc(a, b: dagda.Rect) -> bool {
	return a.x < b.x + b.width && a.x + a.width > b.x && a.y < b.y + b.height && a.y + a.height > b.y
}

@(private = "file")
sp_make_test_app :: proc() -> ^Desktop_App {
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
	init_menus_and_actions(app)
	apply_preferences_to_app(app, skip_theme = true)
	app.theme = awen_dark_theme()
	app.signed_in = true

	app.client_state.has_me = true
	app.client_state.me = {
		id           = "u1",
		kind         = "human",
		handle       = "alice",
		display_name = "Alice Chen",
		status       = "active",
		status_emoji = "💻",
		status_text  = "Deep work",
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
	append(&app.client_state.actors, protocol.Actor{
		id           = "ag1",
		kind         = "agent",
		handle       = "codex",
		display_name = "Codex Bot",
		status       = "active",
		created_at   = 300,
	})
	append(&app.client_state.actors, protocol.Actor{
		id           = "ag2",
		kind         = "agent",
		handle       = "triage",
		display_name = "Triage Helper",
		status       = "active",
		created_at   = 200,
	})
	append(&app.client_state.actors, protocol.Actor{
		id           = "ag_rev",
		kind         = "agent",
		handle       = "retired-bot",
		display_name = "Retired Bot",
		status       = "revoked",
		created_at   = 100,
	})
	app.client_state.online_actor_ids["u1"] = true
	app.client_state.online_actor_ids["u2"] = true
	app.client_state.online_actor_ids["ag1"] = true

	append(&app.client_state.channels, protocol.Channel{
		id = "ch_star", workspace_id = "ws1", kind = "public", name = "announcements",
	})
	append(&app.client_state.channels, protocol.Channel{
		id = "ch_pub", workspace_id = "ws1", kind = "public", name = "general",
	})
	append(&app.client_state.channels, protocol.Channel{
		id = "ch_priv", workspace_id = "ws1", kind = "private", name = "ops-secret",
	})
	append(&app.client_state.channels, protocol.Channel{
		id = "ch_muted", workspace_id = "ws1", kind = "public", name = "random",
	})
	append(&app.client_state.channels, protocol.Channel{
		id = "dm_1", workspace_id = "ws1", kind = "dm", name = "Bob Rivera",
	})
	append(&app.client_state.channels, protocol.Channel{
		id = "dm_grp", workspace_id = "ws1", kind = "group_dm", name = "Alice, Bob, Codex",
	})

	app.client_state.starred_channel_ids["ch_star"] = true
	app.client_state.unread_by_channel["ch_priv"] = 3
	app.client_state.notif_level_by_channel["ch_muted"] = "muted"
	app.client_state.active_channel_id = "ch_pub"

	msgs := make([dynamic]protocol.Message)
	append(&msgs, protocol.Message{
		id          = "m1",
		channel_id  = "ch_pub",
		author_id   = "u2",
		body        = "Shipped sidebar polish & loading skeletons!",
		reply_count = 3,
		created_at  = 1797422400,
		seq         = 1,
	})
	app.client_state.messages_by_channel["ch_pub"] = msgs

	rx := make([dynamic]protocol.Reaction)
	append(&rx, protocol.Reaction{message_id = "m1", actor_id = "u1", emoji = "🚀"})
	append(&rx, protocol.Reaction{message_id = "m1", actor_id = "u2", emoji = "🚀"})
	append(&rx, protocol.Reaction{message_id = "m1", actor_id = "u2", emoji = "👀"})
	app.client_state.reactions_by_msg["m1"] = rx

	return app
}

@(private = "file")
sp_destroy_test_app :: proc(app: ^Desktop_App) {
	sp_free_jobs(app)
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
sp_find_graphic :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> (sdlhost.Graphic, bool) {
	for g in app.graphics {
		if g.id == id {
			return g, true
		}
	}
	return {}, false
}

@(test)
test_sidebar_collapsible_sections_icons_and_theme :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := sp_make_test_app()
	defer sp_destroy_test_app(app)

	// 1. Verify reserved SVG icons 22..24 are registered at base + 13..15.
	base := MAX_CACHED_IMAGES
	testing.expect_value(t, app.dagda_images[base + 13].id, IMG_ICON_CHEVRON_RIGHT)
	testing.expect_value(t, app.dagda_images[base + 14].id, IMG_ICON_HASH)
	testing.expect_value(t, app.dagda_images[base + 15].id, IMG_ICON_USERS)

	// 2. Verify subtle indigo tint on bg_sidebar/bg_rail in both dark and light themes.
	dark := awen_dark_theme()
	light := awen_light_theme()
	testing.expect(t, dark.bg_sidebar.b > dark.bg_sidebar.r && dark.bg_sidebar != dark.bg_main)
	testing.expect(t, dark.bg_rail.b > dark.bg_rail.r && dark.bg_rail.r < dark.bg_sidebar.r)
	testing.expect(t, light.bg_sidebar.b > light.bg_sidebar.r && light.bg_sidebar != light.bg_main)
	testing.expect(t, light.bg_rail.b > light.bg_rail.r)

	// 3. Expanded state renders all 6 channels/DMs + 2 active AI agents + bold 16px workspace header.
	canvas := build_canvas(app)
	testing.expect_value(t, app.sidebar_ch_count, 6)
	testing.expect_value(t, app.side.agent_count, 2)

	found_ws_bold := false
	found_hash := false
	found_lock := false
	found_users := false
	found_bot := false
	found_unread_bold := false
	found_hairline := false
	for el in canvas.elements {
		if el.info.id == ID_SIDE_WS_TITLE_LBL {
			found_ws_bold = true
		}
		if el.info.id == ID_SIDE_ME_HAIRLINE {
			found_hairline = true
		}
		if el.info.id == ID_SIDEBAR_CH_TXT_BASE + 2 { // slot 2 is unread private ch_priv
			found_unread_bold = true
		}
		if el.kind == .Image {
			if gr, ok := sp_find_graphic(app, el.info.id); ok {
				if gr.image_id == IMG_ICON_HASH { found_hash = true }
				if gr.image_id == IMG_ICON_LOCK { found_lock = true }
				if gr.image_id == IMG_ICON_USERS { found_users = true }
				if gr.image_id == IMG_ICON_BOT { found_bot = true }
			}
		}
	}
	testing.expect(t, found_ws_bold, "16px bold workspace header label must be emitted")
	testing.expect(t, found_hash, "public channels must use IMG_ICON_HASH SVG icon")
	testing.expect(t, found_lock, "private channels must use IMG_ICON_LOCK SVG icon")
	testing.expect(t, found_users, "group DMs must use IMG_ICON_USERS SVG icon")
	testing.expect(t, found_bot, "AI Agents rows must use IMG_ICON_BOT SVG icon")
	testing.expect(t, found_unread_bold, "unread channel must use bold rich label for unmistakable contrast")
	testing.expect(t, found_hairline, "quieter bottom account footer must emit 1px top hairline")

	// 4. Toggle CHANNELS section collapse -> hides the 3 non-starred channels & swaps chevron to right arrow.
	testing.expect(t, on_handle(app, ID_SIDE_SEC_CHANNELS_BTN, .Activate))
	testing.expect(t, app.sidebar_collapse_channels)
	_ = build_canvas(app)
	testing.expect_value(t, app.sidebar_ch_count, 3) // 1 starred + 2 DMs
	if gr, ok := sp_find_graphic(app, ID_SIDE_SEC_CHANNELS_CHEV); ok {
		testing.expect_value(t, gr.image_id, IMG_ICON_CHEVRON_RIGHT)
	} else {
		testing.fail_now(t, "missing channels collapse chevron graphic")
	}

	// 5. Toggle DIRECT MESSAGES section collapse -> hides the 2 DMs & swaps chevron.
	testing.expect(t, on_handle(app, ID_SIDE_SEC_DMS_BTN, .Activate))
	testing.expect(t, app.sidebar_collapse_dms)
	_ = build_canvas(app)
	testing.expect_value(t, app.sidebar_ch_count, 1) // 1 starred only
	if gr, ok := sp_find_graphic(app, ID_SIDE_SEC_DMS_CHEV); ok {
		testing.expect_value(t, gr.image_id, IMG_ICON_CHEVRON_RIGHT)
	} else {
		testing.fail_now(t, "missing dms collapse chevron graphic")
	}

	// 6. Toggle AI AGENTS section collapse -> hides the 2 agents & swaps chevron.
	testing.expect(t, on_handle(app, ID_SIDE_SEC_AGENTS_BTN, .Activate))
	testing.expect(t, app.sidebar_collapse_agents)
	_ = build_canvas(app)
	testing.expect_value(t, app.side.agent_count, 0)
	if gr, ok := sp_find_graphic(app, ID_SIDE_SEC_AGENTS_CHEV); ok {
		testing.expect_value(t, gr.image_id, IMG_ICON_CHEVRON_RIGHT)
	} else {
		testing.fail_now(t, "missing agents collapse chevron graphic")
	}

	// 7. Toggle STARRED section collapse -> hides starred channel too.
	testing.expect(t, on_handle(app, ID_SIDE_SEC_STARRED_BTN, .Activate))
	testing.expect(t, app.sidebar_collapse_starred)
	_ = build_canvas(app)
	testing.expect_value(t, app.sidebar_ch_count, 0)

	// 8. Re-expanding all restores full list and down chevrons.
	testing.expect(t, on_handle(app, ID_SIDE_SEC_STARRED_BTN, .Activate))
	testing.expect(t, on_handle(app, ID_SIDE_SEC_CHANNELS_BTN, .Activate))
	testing.expect(t, on_handle(app, ID_SIDE_SEC_DMS_BTN, .Activate))
	testing.expect(t, on_handle(app, ID_SIDE_SEC_AGENTS_BTN, .Activate))
	_ = build_canvas(app)
	testing.expect_value(t, app.sidebar_ch_count, 6)
	testing.expect_value(t, app.side.agent_count, 2)
	if gr, ok := sp_find_graphic(app, ID_SIDE_SEC_CHANNELS_CHEV); ok {
		testing.expect_value(t, gr.image_id, IMG_ICON_CHEVRON)
	}
}

@(test)
test_sidebar_ai_agents_dm_and_admin_plus :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := sp_make_test_app()
	defer sp_destroy_test_app(app)

	canvas := build_canvas(app)
	testing.expect_value(t, app.side.agent_count, 2)

	// Redundant top-nav ID_NAV_AGENTS row is no longer emitted, while shortcut routing still works.
	for el in canvas.elements {
		testing.expectf(t, el.info.id != ID_NAV_AGENTS, "redundant top nav ID_NAV_AGENTS should not be emitted")
	}
	testing.expect(t, on_handle(app, ID_NAV_AGENTS, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Admin)
	testing.expect_value(t, app.admin_tab, Admin_Tab.Agents)
	testing.expect(t, on_handle(app, ID_NAV_AGENTS, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.None)

	// Clicking AI AGENTS "+" button opens Workspace & Agents admin panel on Agents tab.
	testing.expect(t, on_handle(app, ID_SIDE_BTN_NEW_AGENT, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Admin)
	testing.expect_value(t, app.admin_tab, Admin_Tab.Agents)

	// Clicking an AI Agent row dispatches Create_DM for that agent's ID (sorted newest first -> ag1).
	sp_free_jobs(app)
	testing.expect(t, on_handle(app, ID_SIDE_AGENT_BTN_BASE + 0, .Activate))
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Create_DM)
	testing.expect_value(t, app.jobs[0].str1, "ag1")

	// Clicking second active agent row dispatches Create_DM for ag2.
	sp_free_jobs(app)
	testing.expect(t, on_handle(app, ID_SIDE_AGENT_BTN_BASE + 1, .Activate))
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Create_DM)
	testing.expect_value(t, app.jobs[0].str1, "ag2")
}

@(test)
test_loading_skeletons_render_while_loading_and_vanish :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := sp_make_test_app()
	defer sp_destroy_test_app(app)

	// Empty the active channel so 0 messages are present.
	clear(&app.client_state.messages_by_channel["ch_pub"])

	// 1. loading_history=true -> renders 5 skeleton rows, NO empty state label.
	app.loading_history = true
	canvas_load := build_canvas(app)
	skel_avatars := 0
	found_empty := false
	for el in canvas_load.elements {
		if el.info.id >= ID_SKEL_AVATAR_BASE && el.info.id < ID_SKEL_AVATAR_BASE + SKEL_ROW_COUNT {
			skel_avatars += 1
		}
		if el.info.id == ID_EMPTY_STATE {
			found_empty = true
		}
	}
	testing.expect_value(t, skel_avatars, SKEL_ROW_COUNT)
	testing.expect(t, !found_empty, "must not flash empty state while loading_history is active")

	// 2. switching_workspace=true -> also renders 5 skeleton rows, NO empty state.
	app.loading_history = false
	app.switching_workspace = true
	canvas_sw := build_canvas(app)
	skel_avatars = 0
	found_empty = false
	for el in canvas_sw.elements {
		if el.info.id >= ID_SKEL_AVATAR_BASE && el.info.id < ID_SKEL_AVATAR_BASE + SKEL_ROW_COUNT {
			skel_avatars += 1
		}
		if el.info.id == ID_EMPTY_STATE {
			found_empty = true
		}
	}
	testing.expect_value(t, skel_avatars, SKEL_ROW_COUNT)
	testing.expect(t, !found_empty, "must not flash empty state while switching_workspace is active")

	// 3. Loading finished with 0 messages -> skeletons vanish and empty state appears.
	app.switching_workspace = false
	canvas_empty := build_canvas(app)
	skel_avatars = 0
	found_empty = false
	for el in canvas_empty.elements {
		if el.info.id >= ID_SKEL_AVATAR_BASE && el.info.id < ID_SKEL_AVATAR_BASE + SKEL_ROW_COUNT {
			skel_avatars += 1
		}
		if el.info.id == ID_EMPTY_STATE {
			found_empty = true
		}
	}
	testing.expect_value(t, skel_avatars, 0)
	testing.expect(t, found_empty, "empty state should appear once loading finishes with 0 messages")

	// 4. Once messages arrive (even if flag were still set), skeletons vanish immediately.
	app.loading_history = true
	append(&app.client_state.messages_by_channel["ch_pub"], protocol.Message{
		id = "m_arrived", channel_id = "ch_pub", author_id = "u1", body = "Hello!", seq = 1,
	})
	canvas_loaded := build_canvas(app)
	for el in canvas_loaded.elements {
		testing.expectf(
			t,
			!(el.info.id >= ID_SKEL_AVATAR_BASE && el.info.id < ID_SKEL_LINE2_BASE + SKEL_ROW_COUNT),
			"skeleton element %d must vanish once messages arrive",
			el.info.id,
		)
	}
}

@(test)
test_expressive_reactions_thread_bar_and_scroll_stability :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := sp_make_test_app()
	defer sp_destroy_test_app(app)

	canvas := build_canvas(app)

	rx0_idx := -1
	th_icon_idx := -1
	th_cue_idx := -1
	th_btn_idx := -1
	for el, idx in canvas.elements {
		if el.info.id == ID_RX_PILL_BASE {
			rx0_idx = idx
			testing.expect_value(t, el.kind, dagda.Element_Kind.Button)
			testing.expect_value(t, el.bounds.height, f32(26))
		}
		if el.info.id == ID_SIDE_TH_ICON_BASE { th_icon_idx = idx }
		if el.info.id == ID_SIDE_TH_CUE_BASE  { th_cue_idx = idx }
		if el.info.id == ID_THREAD_PILL_BASE  { th_btn_idx = idx }
	}
	testing.expect(t, rx0_idx >= 0, "reaction chip must render at 26px height")
	testing.expect(t, th_icon_idx >= 0 && th_cue_idx >= 0 && th_btn_idx >= 0, "thread preview bar must render icon, rich cue, and button")
	testing.expect(t, th_icon_idx < th_btn_idx, "thread icon must precede clickable thread bar button")
	testing.expect(t, th_cue_idx < th_btn_idx, "thread rich cue label must precede clickable thread bar button")
	testing.expect(t, strings.contains(canvas.elements[th_cue_idx].text, "3 replies"))
	testing.expect(t, strings.contains(canvas.elements[th_cue_idx].text, "View thread"))

	// Clicking thread preview bar opens Thread panel and enqueues Load_Thread.
	sp_free_jobs(app)
	testing.expect(t, on_handle(app, ID_THREAD_PILL_BASE, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Thread)
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Load_Thread)

	// Scroll stability: prepending older messages while unpinned must NOT increment unread_below!
	app.right_panel = .None
	update_timeline_unread_below(app, pinned = true, channel_changed = false)
	testing.expect_value(t, app.unread_below, 0)

	// Prepend 2 older messages before m1 (m1 remains the tail message).
	list := app.client_state.messages_by_channel["ch_pub"]
	prepended := make([dynamic]protocol.Message, 0, len(list) + 2)
	append(&prepended, protocol.Message{id = "m_old1", channel_id = "ch_pub", author_id = "u2", body = "Older 1", seq = 0})
	append(&prepended, protocol.Message{id = "m_old2", channel_id = "ch_pub", author_id = "u2", body = "Older 2", seq = 0})
	for m in list {
		append(&prepended, m)
	}
	delete(list)
	app.client_state.messages_by_channel["ch_pub"] = prepended
	_ = build_canvas(app)
	update_timeline_unread_below(app, pinned = false, channel_changed = false)
	testing.expect_value(t, app.unread_below, 0)

	// Appending 2 new messages at the tail while unpinned DOES increment unread_below by 2.
	append(&app.client_state.messages_by_channel["ch_pub"], protocol.Message{id = "m_new1", channel_id = "ch_pub", author_id = "u2", body = "New 1", seq = 2})
	append(&app.client_state.messages_by_channel["ch_pub"], protocol.Message{id = "m_new2", channel_id = "ch_pub", author_id = "u2", body = "New 2", seq = 3})
	// Refresh snapshot only so build_canvas doesn't reset via pinned=true in headless test.
	append(&app.timeline_items, Timeline_Item{msg = {id = "m_new1"}})
	append(&app.timeline_items, Timeline_Item{msg = {id = "m_new2"}})
	update_timeline_unread_below(app, pinned = false, channel_changed = false)
	testing.expect_value(t, app.unread_below, 2)
}

@(test)
test_hit_target_audit_zero_overlays_on_sidebar_and_panel_buttons :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := sp_make_test_app()
	defer sp_destroy_test_app(app)

	audit_canvas :: proc(t: ^testing.T, app: ^Desktop_App, elements: []dagda.Canvas_Element, label: string, min_x, max_x: f32) {
		seen := make(map[dagda.Object_Id]bool, len(elements), context.temp_allocator)
		for el in elements {
			testing.expectf(t, !(el.info.id in seen), "%s: duplicate Object_Id %d (%s)", label, el.info.id, el.info.role)
			seen[el.info.id] = true
		}

		// Separate scroll-container children (scroll-local coords) from canvas-global elements.
		scroll_set := make(map[dagda.Object_Id]bool, len(app.scroll_containers[0].child_ids), context.temp_allocator)
		for cid in app.scroll_containers[0].child_ids {
			scroll_set[cid] = true
		}

		// Every .Button inside [min_x, max_x] (within its coordinate space) must have ZERO
		// non-button decorative elements (.Image, .Label, .Rectangle) drawn AFTER it overlapping its bounds.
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
				// Ignore timeline message author avatar online dot (outside #43/#44 scope).
				if d.info.role == "message.presence" {
					continue
				}
				// Ignore message.body rich-text 16px horizontal padding overlapping avatar button to its left.
				if b.info.role == "message.avatar" && d.info.role == "message.body" {
					continue
				}
				if sp_rects_overlap(b.bounds, d.bounds) {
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

	// 1. Audit entire Sidebar (single workspace + multi-workspace rail) & Timeline footers.
	canvas_single := build_canvas(app)
	audit_canvas(t, app, canvas_single.elements, "sidebar_single_ws", 0, SIDEBAR_W)
	audit_canvas(t, app, canvas_single.elements, "timeline_footers", SIDEBAR_W, DEFAULT_WIN_W)

	// Multi-workspace rail active too.
	append(&app.client_state.workspaces, protocol.Workspace{id = "ws2", slug = "beta", name = "Beta Labs", role = "member"})
	canvas_multi := build_canvas(app)
	audit_canvas(t, app, canvas_multi.elements, "rail_and_sidebar_multi_ws", 0, RAIL_W + SIDEBAR_W)

	// 2. Audit every Right Panel mode for hit-target hygiene.
	panels := [?]Right_Panel_Mode{
		.Thread, .Pins, .Threads, .Activity, .Later, .Search,
		.Admin, .New_Channel, .New_DM, .Channel_Details,
		.Status, .Reminders, .Scheduled, .Forward,
	}
	for mode in panels {
		app.right_panel = mode
		if mode == .Thread {
			app.client_state.active_thread_root_id = "m1"
		}
		cv := build_canvas(app)
		audit_canvas(t, app, cv.elements, "right_panel", DEFAULT_WIN_W - RIGHT_PANEL_W, DEFAULT_WIN_W)
	}
}
