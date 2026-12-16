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
prefs_test_free_jobs :: proc(app: ^Desktop_App) {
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
prefs_rects_overlap :: proc(a, b: dagda.Rect) -> bool {
	return a.x < b.x + b.width && a.x + a.width > b.x && a.y < b.y + b.height && a.y + a.height > b.y
}

@(private = "file")
make_prefs_test_app :: proc() -> ^Desktop_App {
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
	init_menus_and_actions(app)
	apply_preferences_to_app(app, skip_theme = true)
	app.theme = awen_dark_theme()
	app.signed_in = true
	app.server_url = "https://chat.visioffice.app"
	app.client_state.has_me = true
	app.client_state.me = {
		id           = "u1",
		kind         = "human",
		handle       = "robert",
		display_name = "Robert",
		status       = "active",
	}
	app.client_state.active_workspace_id = "ws1"
	append(&app.client_state.workspaces, protocol.Workspace{id = "ws1", slug = "acme", name = "Acme", role = "owner"})
	append(&app.client_state.actors, app.client_state.me)
	append(&app.client_state.actors, protocol.Actor{
		id           = "u2",
		kind         = "human",
		handle       = "maya",
		display_name = "Maya Chen",
		status       = "active",
	})
	append(&app.client_state.channels, protocol.Channel{
		id               = "ch1",
		workspace_id     = "ws1",
		kind             = "public",
		name             = "general",
		last_message_seq = 5,
	})
	app.client_state.active_channel_id = "ch1"
	return app
}

@(private = "file")
destroy_prefs_test_app :: proc(app: ^Desktop_App) {
	prefs_test_free_jobs(app)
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

@(test)
test_preferences_json_roundtrip_and_reset :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	tmp_path := fmt.tprintf("/tmp/awen_prefs_test_%d.json", protocol.now_unix())
	defer _ = os.remove(tmp_path)

	app := make_prefs_test_app()
	defer destroy_prefs_test_app(app)
	app.prefs.path_override = tmp_path

	// Customize every field away from default and save to disk.
	app.prefs.data = {
		theme_mode          = .Light,
		density             = .Compact,
		show_fmt_toolbar    = false,
		show_menu_bar       = true,
		name_display        = .Handle,
		time_format         = .Hour_24,
		show_image_previews = false,
		show_link_previews  = false,
		enter_sends_message = false,
		mute_all_notifs     = true,
		flash_on_mention    = false,
		read_behavior       = .Manual_Esc,
		close_to_tray       = false,
	}
	testing.expect(t, save_preferences_to_disk(app))
	testing.expect(t, os.exists(tmp_path))

	// Load into a brand-new Desktop_App and verify exact round-trip.
	app2 := make_prefs_test_app()
	defer destroy_prefs_test_app(app2)
	app2.prefs.path_override = tmp_path
	testing.expect(t, load_preferences_from_disk(app2))
	testing.expect_value(t, app2.prefs.data.theme_mode, Prefs_Theme_Mode.Light)
	testing.expect_value(t, app2.prefs.data.density, Prefs_Density.Compact)
	testing.expect_value(t, app2.prefs.data.show_fmt_toolbar, false)
	testing.expect_value(t, app2.prefs.data.show_menu_bar, true)
	testing.expect_value(t, app2.prefs.data.name_display, Prefs_Name_Display.Handle)
	testing.expect_value(t, app2.prefs.data.time_format, Prefs_Time_Format.Hour_24)
	testing.expect_value(t, app2.prefs.data.show_image_previews, false)
	testing.expect_value(t, app2.prefs.data.show_link_previews, false)
	testing.expect_value(t, app2.prefs.data.enter_sends_message, false)
	testing.expect_value(t, app2.prefs.data.mute_all_notifs, true)
	testing.expect_value(t, app2.prefs.data.flash_on_mention, false)
	testing.expect_value(t, app2.prefs.data.read_behavior, Prefs_Read_Behavior.Manual_Esc)
	testing.expect_value(t, app2.prefs.data.close_to_tray, false)

	// Apply live and verify app state synced.
	apply_preferences_to_app(app2)
	testing.expect(t, !app2.theme.is_dark)
	testing.expect(t, app2.muted_global)
	testing.expect(t, !app2.close_to_tray)
	testing.expect(t, !app2.tray.close_to_tray)

	// Reset to defaults restores every field and persists cleanly.
	reset_preferences_to_defaults(app2)
	testing.expect_value(t, app2.prefs.data.theme_mode, Prefs_Theme_Mode.System)
	testing.expect_value(t, app2.prefs.data.density, Prefs_Density.Clean)
	testing.expect_value(t, app2.prefs.data.show_fmt_toolbar, true)
	testing.expect_value(t, app2.prefs.data.name_display, Prefs_Name_Display.Display_Name)
	testing.expect_value(t, app2.prefs.data.time_format, Prefs_Time_Format.Hour_12)
	testing.expect_value(t, app2.prefs.data.enter_sends_message, true)
	testing.expect_value(t, app2.prefs.data.read_behavior, Prefs_Read_Behavior.Immediate)
	testing.expect_value(t, app2.prefs.data.close_to_tray, true)
	testing.expect(t, !app2.muted_global)
	testing.expect(t, app2.close_to_tray)
}

@(test)
test_preferences_12h_24h_time_formatting :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	buf: [24]u8
	// 12-hour edge cases
	testing.expect_value(t, format_clock_hm(buf[:], 0, 0, .Hour_12), "12:00 AM")
	testing.expect_value(t, format_clock_hm(buf[:], 6, 21, .Hour_12), "6:21 AM")
	testing.expect_value(t, format_clock_hm(buf[:], 12, 5, .Hour_12), "12:05 PM")
	testing.expect_value(t, format_clock_hm(buf[:], 15, 45, .Hour_12), "3:45 PM")
	testing.expect_value(t, format_clock_hm(buf[:], 23, 59, .Hour_12), "11:59 PM")

	// 24-hour edge cases
	testing.expect_value(t, format_clock_hm(buf[:], 0, 0, .Hour_24), "00:00")
	testing.expect_value(t, format_clock_hm(buf[:], 6, 21, .Hour_24), "06:21")
	testing.expect_value(t, format_clock_hm(buf[:], 12, 5, .Hour_24), "12:05")
	testing.expect_value(t, format_clock_hm(buf[:], 15, 45, .Hour_24), "15:45")
	testing.expect_value(t, format_clock_hm(buf[:], 23, 59, .Hour_24), "23:59")

	// Local timezone unix timestamp formatting
	ts: i64 = 1797422400 // 2026-12-16 12:00:00 UTC
	s12 := format_unix_local_time(buf[:], ts, .Hour_12)
	testing.expect(t, strings.has_suffix(s12, " AM") || strings.has_suffix(s12, " PM"), "12h format must include AM/PM")
	buf2: [24]u8
	s24 := format_unix_local_time(buf2[:], ts, .Hour_24)
	testing.expect_value(t, len(s24), 5)
	testing.expect_value(t, s24[2], u8(':'))
	testing.expect_value(t, format_unix_local_time(buf[:], 0, .Hour_12), "")
}

@(test)
test_preferences_compact_density_row_measurement :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := make_prefs_test_app()
	defer destroy_prefs_test_app(app)

	now_ts := protocol.now_unix()
	msgs := make([dynamic]protocol.Message)
	// Row 0 carries the "Today" date divider; Row 1 is a single-line message; Row 2 is 3 lines.
	append(&msgs, protocol.Message{
		id         = "m0",
		channel_id = "ch1",
		author_id  = "u1",
		body       = "Morning!",
		created_at = now_ts,
		seq        = 1,
	})
	append(&msgs, protocol.Message{
		id         = "m1",
		channel_id = "ch1",
		author_id  = "u2",
		body       = "Feeling great!",
		created_at = now_ts + 5,
		seq        = 2,
	})
	append(&msgs, protocol.Message{
		id         = "m2",
		channel_id = "ch1",
		author_id  = "u1",
		body       = "Line one\nLine two\nLine three",
		created_at = now_ts + 10,
		seq        = 3,
	})
	app.client_state.messages_by_channel["ch1"] = msgs

	// Build timeline in Clean mode and measure row 1 (no date divider).
	app.prefs.data.density = .Clean
	_ = build_canvas(app)
	clean_h1, ok1 := vlist_measure_row(app, 1, app.timeline_items[1].row_id)
	testing.expect(t, ok1)
	testing.expect(t, clean_h1 >= 70, "Clean single-line row should include avatar/header height (>=70pt)")

	// Switch to Compact mode and measure row 1 (single-line) and row 2 (3-line).
	app.prefs.data.density = .Compact
	_ = build_canvas(app)
	compact_h1, okc1 := vlist_measure_row(app, 1, app.timeline_items[1].row_id)
	compact_h2, okc2 := vlist_measure_row(app, 2, app.timeline_items[2].row_id)
	testing.expect(t, okc1 && okc2)
	testing.expect(t, compact_h1 >= 28 && compact_h1 <= 40, "Compact single-line row should be tight (28..40pt)")
	testing.expect(t, compact_h1 < clean_h1 - 25, "Compact row must be substantially denser than Clean row")
	testing.expect(t, compact_h2 > compact_h1 + 25, "Multiline Compact row must grow to fit all lines")
}

@(test)
test_preferences_keymap_primary_comma_lookup :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	km: dagda.Keymap
	defer dagda.keymap_destroy(&km)
	err, ok := dagda.keymap_parse(&km, AWEN_KEYMAP, .App, context.temp_allocator)
	testing.expect(t, ok, "AWEN_KEYMAP must parse cleanly")
	testing.expect_value(t, err.message, "")

	idx: dagda.Keymap_Index
	defer dagda.keymap_index_destroy(&idx)
	maps := [1]^dagda.Keymap{&km}
	dagda.keymap_index_build(&idx, maps[:])

	ks := dagda.Keystroke{mods = {dagda.primary_key_modifier()}, key = "comma"}
	seq := [1]dagda.Keystroke{ks}
	m := dagda.keymap_lookup(&idx, nil, seq[:])
	testing.expect(t, m.exact, "primary-comma must exact-match")
	testing.expect_value(t, m.binding.action, "awen.preferences")

	// Also verify primary-enter in composer context resolves cleanly.
	ks_ent := dagda.Keystroke{mods = {dagda.primary_key_modifier()}, key = "enter"}
	seq_ent := [1]dagda.Keystroke{ks_ent}
	ctx := [1]string{"composer"}
	m_ent := dagda.keymap_lookup(&idx, ctx[:], seq_ent[:])
	testing.expect(t, m_ent.exact, "primary-enter in composer must exact-match")
	testing.expect_value(t, m_ent.binding.action, "awen.send_message")
	testing.expect_value(t, m_ent.binding.arg, "force")
}

@(test)
test_preferences_modal_all_tabs_unique_ids_and_no_label_over_button :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := make_prefs_test_app()
	defer destroy_prefs_test_app(app)

	open_preferences_modal(app, .Appearance)
	testing.expect(t, app.prefs.open)

	tabs := [5]Prefs_Tab{.Appearance, .Messages, .Notifications, .Mark_As_Read, .Advanced}
	for tab in tabs {
		app.prefs.tab = tab
		// Check both Clean and Compact previews on Appearance, and Light/Dark themes.
		for variant in 0 ..< 2 {
			if tab == .Appearance {
				app.prefs.data.density = .Compact if variant == 1 else .Clean
			}
			app.theme = awen_light_theme() if variant == 1 else awen_dark_theme()

			canvas := build_canvas(app)

			// 1. Every Object_Id on the entire canvas must be strictly unique.
			seen := make(map[dagda.Object_Id]bool, len(canvas.elements), context.temp_allocator)
			modal_start := -1
			for el, i in canvas.elements {
				testing.expectf(t, !(el.info.id in seen), "tab %v: duplicate Object_Id %d (%s)", tab, el.info.id, el.info.role)
				seen[el.info.id] = true
				if el.info.id == ID_PREFS_SCRIM {
					modal_start = i
				}
			}
			testing.expect(t, modal_start >= 0, "Preferences scrim must be rendered")

			// 2. Modal elements must sit LAST in build_canvas and all use IDs in 4_200..4_499.
			modal_els := canvas.elements[modal_start:]
			for el in modal_els {
				testing.expectf(
					t,
					el.info.id >= dagda.Object_Id(4_200) && el.info.id <= dagda.Object_Id(4_499),
					"tab %v: modal element %s has out-of-range id %d",
					tab, el.info.role, el.info.id,
				)
			}

			// 3. ZERO .Label over .Button overlap AND zero non-button drawn AFTER/over a .Button
			//    anywhere inside the Preferences modal (guarantees 100% real mouse clickability).
			for bi := 0; bi < len(modal_els); bi += 1 {
				b := modal_els[bi]
				if b.kind != .Button {
					continue
				}
				for oi := 0; oi < len(modal_els); oi += 1 {
					if oi == bi {
						continue
					}
					o := modal_els[oi]
					if o.kind == .Label {
						testing.expectf(
							t,
							!prefs_rects_overlap(b.bounds, o.bounds),
							"tab %v: Label %s (%d) overlaps Button %s (%d)",
							tab, o.info.role, o.info.id, b.info.role, b.info.id,
						)
					}
					if oi > bi && (o.kind == .Rectangle || o.kind == .Image || o.kind == .Label) {
						testing.expectf(
							t,
							!prefs_rects_overlap(b.bounds, o.bounds),
							"tab %v: %v %s (%d) drawn on top of Button %s (%d)",
							tab, o.kind, o.info.role, o.info.id, b.info.role, b.info.id,
						)
					}
				}
			}
		}
	}
}

@(test)
test_preferences_live_interactions_names_sending_and_mark_read :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := make_prefs_test_app()
	defer destroy_prefs_test_app(app)

	// 1. Open via awen.preferences action, close via Esc, reopen via profile gear, close via backdrop.
	testing.expect(t, on_action(app, {name = "awen.preferences"}))
	testing.expect(t, app.prefs.open)
	testing.expect(t, on_action(app, {name = "awen.cancel_edit"}))
	testing.expect(t, !app.prefs.open)
	testing.expect(t, on_handle(app, ID_PREFS_ME_GEAR_BTN, .Activate))
	testing.expect(t, app.prefs.open)
	testing.expect(t, on_handle(app, ID_PREFS_SCRIM_TOP, .Activate))
	testing.expect(t, !app.prefs.open)

	// 2. Open via Status panel button and toggle Light/Dark + fmt toolbar.
	testing.expect(t, on_handle(app, ID_PREFS_STATUS_BTN, .Activate))
	testing.expect(t, app.prefs.open)
	testing.expect(t, on_handle(app, ID_PREFS_THEME_LIGHT, .Activate))
	testing.expect(t, !app.theme.is_dark)
	testing.expect(t, on_handle(app, ID_PREFS_THEME_DARK, .Activate))
	testing.expect(t, app.theme.is_dark)

	testing.expect(t, on_handle(app, ID_PREFS_FMT_TOGGLE, .Activate))
	testing.expect(t, !prefs_show_fmt_toolbar(app))
	canvas_nofmt := build_canvas(app)
	has_bold_btn := false
	for el in canvas_nofmt.elements {
		if el.info.id == ID_FMT_BOLD {
			has_bold_btn = true
		}
	}
	testing.expect(t, !has_bold_btn, "Formatting toolbar must hide when toggled off")

	// 3. Display names vs @handles live switching on mentions and authors.
	rb: Msg_Row_Buf
	link_n := 0
	app.prefs.data.name_display = .Display_Name
	app.inline_target_n = 0
	app.prefs.mention_handle_n = 0
	rendered_disp := format_and_parse_message_body(app, dagda.Object_Id(999), "Hi @maya!", &rb, &link_n)
	testing.expect_value(t, rendered_disp, "Hi @Maya Chen!")
	testing.expect_value(t, link_n, 1)
	testing.expect_value(t, app.inline_targets[0].value, "maya")

	testing.expect(t, on_handle(app, ID_PREFS_NAME_HANDLE, .Activate))
	link_n = 0
	app.inline_target_n = 0
	rendered_hdl := format_and_parse_message_body(app, dagda.Object_Id(999), "Hi @maya!", &rb, &link_n)
	testing.expect_value(t, rendered_hdl, "Hi @maya!")
	testing.expect_value(t, app.inline_targets[0].value, "maya")

	// 4. Enter sends message toggle (when off, Enter inserts newline, primary-enter force sends).
	testing.expect(t, on_handle(app, ID_PREFS_CLOSE, .Activate))
	testing.expect(t, !app.prefs.open)
	app.prefs.data.enter_sends_message = false
	copy(app.composer_buf[:5], "Hello")
	app.composer_text = string(app.composer_buf[:5])
	app.composer_anchor = 5
	app.composer_caret = 5
	prefs_test_free_jobs(app)
	testing.expect(t, on_action(app, {name = "awen.send_message"}))
	testing.expect_value(t, app.composer_text, "Hello\n")
	testing.expect_value(t, len(app.jobs), 0)

	testing.expect(t, on_action(app, {name = "awen.send_message", arg = "force"}))
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Send_Message)

	// 5. Notifications tab: Mute syncs + Open Status & DND button switches to Status panel.
	open_preferences_modal(app, .Notifications)
	testing.expect(t, on_handle(app, ID_PREFS_MUTE_TOGGLE, .Activate))
	testing.expect(t, app.muted_global)
	testing.expect(t, on_handle(app, ID_PREFS_OPEN_STATUS_BTN, .Activate))
	testing.expect(t, !app.prefs.open)
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Status)

	// 6. Mark as Read tab + Esc marks active unread channel read.
	open_preferences_modal(app, .Mark_As_Read)
	testing.expect(t, on_handle(app, ID_PREFS_READ_MANUAL, .Activate))
	testing.expect(t, !prefs_mark_read_immediately(app))
	testing.expect(t, on_handle(app, ID_PREFS_CLOSE, .Activate))

	app.client_state.unread_by_channel["ch1"] = 3
	prefs_test_free_jobs(app)
	testing.expect(t, on_action(app, {name = "awen.cancel_edit"}))
	testing.expect_value(t, app.client_state.unread_by_channel["ch1"], 0)
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Mark_All_Read)
	testing.expect_value(t, app.jobs[0].str1, "ch1=5")

	// 7. Advanced tab: Close to tray toggle + Sign Out button.
	open_preferences_modal(app, .Advanced)
	testing.expect(t, on_handle(app, ID_PREFS_TRAY_TOGGLE, .Activate))
	testing.expect(t, !app.close_to_tray)
	testing.expect(t, !app.tray.close_to_tray)
	prefs_test_free_jobs(app)
	testing.expect(t, on_handle(app, ID_PREFS_SIGNOUT_BTN, .Activate))
	testing.expect(t, !app.prefs.open)
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Sign_Out)
}
