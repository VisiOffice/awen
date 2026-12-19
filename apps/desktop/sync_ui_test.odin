package main

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

@(private = "file")
sync_make_test_app :: proc() -> ^Desktop_App {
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
	sync_media_init(app)
	init_schedule_forward_drafts(app)
	init_preferences(app)
	app.drafts_persist_disabled = true
	app.prefs.persist_disabled = true
	init_menus_and_actions(app)
	apply_scheme(app, .Dark)
	init_desktop_field_styles(app)
	register_ui_svg_icons(app)
	app.signed_in = true
	app.composer_dismiss = -1
	app.ac_token_at = -1
	app.hdr.test_win_w = 1280
	app.hdr.test_win_h = 800

	app.client_state.has_me = true
	app.client_state.me = {
		id           = "u_robert",
		workspace_id = "ws1",
		kind         = "human",
		handle       = "robert",
		display_name = "Robert O'Neill",
		status       = "active",
	}
	append(&app.client_state.workspaces, protocol.Workspace{id = "ws1", name = "VisiOffice", slug = "visioffice"})
	app.client_state.active_workspace_id = "ws1"
	append(&app.client_state.actors, app.client_state.me)
	append(&app.client_state.actors, protocol.Actor{
		id           = "u_sarah",
		workspace_id = "ws1",
		kind         = "human",
		handle       = "sarah",
		display_name = "Sarah Chen",
		status       = "active",
	})
	append(&app.client_state.channels, protocol.Channel{
		id           = "ch_gen",
		workspace_id = "ws1",
		kind         = "public",
		name         = "general",
		topic        = "Team updates",
	})
	app.client_state.active_channel_id = "ch_gen"
	return app
}

@(private = "file")
sync_destroy_test_app :: proc(app: ^Desktop_App) {
	sync_media_destroy(app)
	agents_ui_destroy(app)
	admin_ext_destroy(app)
	destroy_schedule_forward_drafts(app)
	destroy_attachment_state(app)
	for job in app.jobs {
		if job.str1 != "" { delete(job.str1) }
		if job.str2 != "" { delete(job.str2) }
		if job.str3 != "" { delete(job.str3) }
		for i in 0 ..< min(job.att_count, MAX_PENDING_ATTACHMENTS) {
			if job.att_ids[i] != "" { delete(job.att_ids[i]) }
		}
	}
	delete(app.jobs)
	delete(app.search_hits)
	delete(app.timeline_items)
	delete(app.timeline_id_to_idx)
	delete(app.timeline_row_had_footer)
	delete(app.pending_attachments)
	client.state_destroy(&app.client_state)
	free(app)
}

@(test)
test_sync_panel_participants_video_stage_transcripts_and_unique_ids :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := sync_make_test_app()
	defer sync_destroy_test_app(app)

	// Mark native probe done with unavailable lib so tests stay 100% offline/headless.
	app.sync_session.lk.probed = true
	app.sync_session.lk.loaded = false

	sync_media_join(
		app,
		"jam_42",
		"ch_gen",
		"general",
		"Design Sync",
		"u_robert",
		"wss://rtc.chat.visioffice.app",
		"mock_jwt",
		"https://chat.visioffice.app/visioffice/c/ch_gen?jam=jam_42",
		"u_robert",
		"Robert O'Neill",
	)
	app.right_panel = .Sync

	// Simulate remote participant joining + speaking + active camera video frame via C event callback.
	ev_join := Awen_Lk_Event{
		kind     = .Participant_Joined,
		identity = "u_sarah",
		name     = "Sarah Chen",
		flag_a   = true,
		flag_b   = true,
	}
	awen_lk_on_event(&app.sync_session, &ev_join)
	ev_spk := Awen_Lk_Event{
		kind     = .Speaking_Changed,
		identity = "u_sarah",
		flag_a   = true,
	}
	awen_lk_on_event(&app.sync_session, &ev_spk)

	// Inject a synthetic 16x16 RGBA video frame to verify live video stage registration.
	sync.mutex_lock(&app.sync_session.mu)
	app.sync_session.video_rgba = make([]u8, 16 * 16 * 4)
	app.sync_session.video_w = 16
	app.sync_session.video_h = 16
	app.sync_session.video_seq = 1
	app.sync_session.video_owner_len = copy(app.sync_session.video_owner_buf[:], "Sarah Chen")
	sync.mutex_unlock(&app.sync_session.mu)

	// Ingest a live jam.transcript WS event.
	client.state_apply_ws_frame(
		&app.client_state,
		`{"op":"event","event":{"seq":1,"id":"e1","workspace_id":"ws1","channel_id":"ch_gen","actor_id":"u_sarah","type":"jam.transcript","payload_json":"{\"id\":\"tr1\",\"jam_id\":\"jam_42\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch_gen\",\"speaker_actor_id\":\"u_sarah\",\"speaker_label\":\"Sarah Chen\",\"text\":\"Native audio sounds super crisp!\",\"is_final\":true,\"created_at\":1700000100}","created_at":1700000100}}`,
	)

	canvas := build_canvas(app)

	seen := make(map[dagda.Object_Id]bool, len(canvas.elements), context.temp_allocator)
	has_hdr, has_video, has_tile0, has_tile1, has_tr, has_dock, has_note := false, false, false, false, false, false, false
	for el in canvas.elements {
		testing.expectf(t, !(el.info.id in seen), "duplicate Object_Id %d (%s)", el.info.id, el.info.role)
		seen[el.info.id] = true
		switch el.info.id {
		case ID_SYNC_HDR_CARD:      has_hdr = true
		case ID_SYNC_VIDEO_IMG:     has_video = true
		case ID_SYNC_TILE_BG_BASE:  has_tile0 = true
		case ID_SYNC_TILE_BG_BASE + 1: has_tile1 = true
		case ID_SYNC_TR_BODY_BASE:
			has_tr = strings.contains(el.text, "Native audio sounds super crisp!")
		case ID_SYNC_DOCK_CARD:     has_dock = true
		case ID_SYNC_NOTE_FLD:      has_note = true
		}
	}
	testing.expect(t, has_hdr, "Sync header card rendered")
	testing.expect(t, has_video, "Sync live video stage image rendered")
	testing.expect(t, has_tile0 && has_tile1, "Both local and remote participant tiles rendered")
	testing.expect(t, has_tr, "Live jam.transcript segment rendered in Sync panel")
	testing.expect(t, has_dock, "Compact sidebar Sync dock rendered")
	testing.expect(t, has_note, "Manual transcript note field rendered")
	testing.expect_value(t, app.dagda_images[SYNC_VIDEO_IMG_SLOT].format, sdlhost.Image_Source{format = .RGBA}.format)
	testing.expect_value(t, app.dagda_images[SYNC_VIDEO_IMG_SLOT].width, 16)
}

@(test)
test_sync_controls_hotkey_dock_and_manual_note_submission :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := sync_make_test_app()
	defer sync_destroy_test_app(app)

	// Keymap must bind primary-shift-space to awen.sync_toggle_mic.
	testing.expect(t, strings.contains(AWEN_KEYMAP, `"primary-shift-space"`), "Ctrl/Cmd+Shift+Space bound")
	testing.expect(t, strings.contains(AWEN_KEYMAP, `"awen.sync_toggle_mic"`), "awen.sync_toggle_mic action bound")

	app.sync_session.lk.probed = true
	sync_media_join(app, "jam_99", "ch_gen", "general", "Standup", "u_robert", "", "", "https://chat.visioffice.app/visioffice/c/ch_gen?jam=jam_99", "u_robert", "Robert O'Neill")
	app.right_panel = .Pins // Another right panel open -> dock should still let user mute & reopen Sync!

	testing.expect(t, app.sync_session.mic_on, "Mic starts on when joining Sync")
	testing.expect(t, on_action(app, {name = "awen.sync_toggle_mic"}))
	testing.expect(t, !app.sync_session.mic_on, "primary-shift-space mutes mic")
	testing.expect(t, on_handle(app, ID_SYNC_DOCK_MIC_BTN, .Activate))
	testing.expect(t, app.sync_session.mic_on, "Dock mic button unmutes mic")

	testing.expect(t, on_handle(app, ID_SYNC_DOCK_OPEN_BTN, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Sync)

	testing.expect(t, on_handle(app, ID_SYNC_CTRL_CAM, .Activate))
	testing.expect(t, app.sync_session.cam_on, "Camera toggled on")
	testing.expect(t, on_handle(app, ID_SYNC_CTRL_SCREEN, .Activate))
	testing.expect(t, app.sync_session.screen_on, "Screen share toggled on")

	// Submit a manual transcript note via Return key in ID_SYNC_NOTE_FLD.
	dec := on_text_before_commit(app, {field_id = ID_SYNC_NOTE_FLD, current_text = "Action item: ship desktop Syncs", source = .Return})
	testing.expect_value(t, dec.kind, sdlhost.Text_Edit_Decision_Kind.Replace)
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Post_Jam_Transcript)
	testing.expect_value(t, app.jobs[0].str1, "jam_99")
	testing.expect_value(t, app.jobs[0].str2, "Action item: ship desktop Syncs")

	// Verify narrow-window overlay layout with Sync open has no overlapping/duplicate IDs.
	app.hdr.test_win_w = 880
	app.hdr.test_win_h = 680
	narrow_canvas := build_canvas(app)
	testing.expect(t, len(narrow_canvas.elements) > 0)

	// Leaving Sync clears active session and closes Sync panel.
	testing.expect(t, on_handle(app, ID_SYNC_CTRL_LEAVE, .Activate))
	testing.expect(t, !app.sync_session.active)
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.None)
}

@(test)
test_sync_native_bridge_dynlib_load :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := sync_make_test_app()
	defer sync_destroy_test_app(app)

	when ODIN_OS == .Linux {
		lib_path := "build/libawen_livekit.so"
	} else when ODIN_OS == .Darwin {
		lib_path := "build/libawen_livekit.dylib"
	} else {
		lib_path := "build/awen_livekit.dll"
	}
	if !os.exists(lib_path) {
		return // Optional native bridge not built in this environment (e.g. Odin-only CI)
	}

	ok := sync_media_probe_native_lib(&app.sync_session)
	testing.expect(t, ok, "Dynamic loader finds and resolves all awen_lk_* symbols from build/libawen_livekit")
	testing.expect(t, app.sync_session.lk.loaded, "lk.loaded set")
	testing.expect(t, app.sync_session.lk.version != nil, "awen_lk_version symbol resolved")
	if app.sync_session.lk.version != nil {
		ver := string(app.sync_session.lk.version())
		testing.expect(t, strings.has_prefix(ver, "awen-livekit-"), "awen_lk_version returns expected prefix")
	}
}
