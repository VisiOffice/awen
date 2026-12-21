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
		theme_mode               = .Light,
		density                  = .Compact,
		show_fmt_toolbar         = false,
		show_menu_bar            = true,
		name_display             = .Handle,
		time_format              = .Hour_24,
		show_image_previews      = false,
		show_link_previews       = false,
		enter_sends_message      = false,
		mute_all_notifs          = true,
		flash_on_mention         = false,
		notif_default_rule       = .Nothing,
		notif_thread_replies     = false,
		notif_new_jams           = false,
		notif_keywords           = "outage, invoice, deploy",
		notif_include_preview    = false,
		notif_mute_sounds        = true,
		notif_schedule_enabled   = true,
		notif_schedule_days      = .Weekdays,
		notif_schedule_start_min = 9 * 60 + 30,
		notif_schedule_end_min   = 17 * 60,
		read_behavior            = .Manual_Esc,
		close_to_tray            = false,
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
	testing.expect_value(t, app2.prefs.data.notif_default_rule, Prefs_Notif_Rule.Nothing)
	testing.expect_value(t, app2.prefs.data.notif_thread_replies, false)
	testing.expect_value(t, app2.prefs.data.notif_new_jams, false)
	testing.expect_value(t, app2.prefs.data.notif_keywords, "outage, invoice, deploy")
	testing.expect_value(t, app2.prefs.data.notif_include_preview, false)
	testing.expect_value(t, app2.prefs.data.notif_mute_sounds, true)
	testing.expect_value(t, app2.prefs.data.notif_schedule_enabled, true)
	testing.expect_value(t, app2.prefs.data.notif_schedule_days, Prefs_Notif_Schedule_Days.Weekdays)
	testing.expect_value(t, app2.prefs.data.notif_schedule_start_min, 9 * 60 + 30)
	testing.expect_value(t, app2.prefs.data.notif_schedule_end_min, 17 * 60)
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
	testing.expect_value(t, app2.prefs.data.notif_default_rule, Prefs_Notif_Rule.All)
	testing.expect_value(t, app2.prefs.data.notif_thread_replies, true)
	testing.expect_value(t, app2.prefs.data.notif_new_jams, true)
	testing.expect_value(t, app2.prefs.data.notif_keywords, "")
	testing.expect_value(t, app2.prefs.data.notif_include_preview, true)
	testing.expect_value(t, app2.prefs.data.notif_mute_sounds, false)
	testing.expect_value(t, app2.prefs.data.notif_schedule_enabled, false)
	testing.expect_value(t, app2.prefs.data.notif_schedule_days, Prefs_Notif_Schedule_Days.Every_Day)
	testing.expect_value(t, app2.prefs.data.notif_schedule_start_min, 8 * 60)
	testing.expect_value(t, app2.prefs.data.notif_schedule_end_min, 18 * 60)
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

	// Detailed timestamp tooltip formatting (Today, Yesterday, same year, prior year)
	testing.expect_value(t, format_clock_hms(buf[:], 14, 54, 31, .Hour_12), "2:54:31 PM")
	testing.expect_value(t, format_clock_hms(buf[:], 14, 54, 31, .Hour_24), "14:54:31")
	testing.expect_value(t, format_clock_hms(buf[:], 0, 5, 9, .Hour_12), "12:05:09 AM")

	det_buf: [96]u8
	today_tip := format_unix_local_detailed_time(det_buf[:], ts, ts + 30, .Hour_12)
	testing.expect(t, strings.has_prefix(today_tip, "Today at "), "same-day tooltip should start with 'Today at '")
	testing.expect(t, strings.has_suffix(today_tip, " AM") || strings.has_suffix(today_tip, " PM"), "12h detailed tooltip should end with AM/PM")

	yest_tip := format_unix_local_detailed_time(det_buf[:], ts - 86400, ts, .Hour_24)
	testing.expect(t, strings.has_prefix(yest_tip, "Yesterday at "), "prior-day tooltip should start with 'Yesterday at '")
	testing.expect(t, !strings.has_suffix(yest_tip, " AM") && !strings.has_suffix(yest_tip, " PM"), "24h detailed tooltip should omit AM/PM")

	same_yr_tip := format_unix_local_detailed_time(det_buf[:], ts - 3 * 86400, ts, .Hour_12)
	testing.expect(t, strings.contains(same_yr_tip, " at "), "same-year tooltip should contain ' at '")
	testing.expect(t, !strings.contains(same_yr_tip, ", "), "same-year tooltip should omit year")

	prior_yr_tip := format_unix_local_detailed_time(det_buf[:], ts - 400 * 86400, ts, .Hour_12)
	testing.expect(t, strings.contains(prior_yr_tip, ", ") && strings.contains(prior_yr_tip, " at "), "prior-year tooltip should include year and time")
	testing.expect_value(t, format_unix_local_detailed_time(det_buf[:], 0, ts, .Hour_12), "")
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

// ============================================================================
// #45 Notifications Preferences v2 Unit Tests
// ============================================================================

@(test)
test_notif_v2_keywords_matching :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Empty inputs never match.
	testing.expect(t, !message_matches_keywords("", "outage, deploy"))
	testing.expect(t, !message_matches_keywords("outage right now", ""))
	testing.expect(t, !message_matches_keywords("outage right now", " , ,   "))

	// Case-insensitive, whitespace-trimmed CSV tokens.
	testing.expect(t, message_matches_keywords("URGENT: Outage in us-west!", " outage , invoice , deploy "))
	testing.expect(t, message_matches_keywords("Please pay Invoice #42 today.", "outage, invoice, deploy"))
	testing.expect(t, message_matches_keywords("Ready to DEPLOY?", "outage,,deploy,"))

	// Word-boundary precision: avoid false positives inside longer words, while still finding a later valid match.
	testing.expect(t, !message_matches_keywords("We are redeploying the service", "deploy"))
	testing.expect(t, !message_matches_keywords("Deployment finished cleanly", "deploy"))
	testing.expect(t, message_matches_keywords("Redeploying before final deploy!", "deploy"))

	// Multi-word phrases & non-alphanumeric prefixes.
	testing.expect(t, message_matches_keywords("Heads up: prod outage on EU node", "prod outage, p0"))
	testing.expect(t, message_matches_keywords("Ticket #sev1 opened", "#sev1"))
	testing.expect(t, !message_matches_keywords("Nothing to see here", "outage, invoice, deploy"))
}

@(test)
test_notif_v2_schedule_windows :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	p := default_preferences()

	// Disabled schedule always allows notifications regardless of day or hour.
	p.notif_schedule_enabled = false
	testing.expect(t, is_within_notification_schedule(p, 0, 3, 15))
	testing.expect(t, is_within_notification_schedule(p, 6, 23, 59))

	// Daytime window Every_Day: 08:00 .. 18:00 (inclusive start, exclusive end).
	p.notif_schedule_enabled = true
	p.notif_schedule_days = .Every_Day
	p.notif_schedule_start_min = 8 * 60
	p.notif_schedule_end_min = 18 * 60
	testing.expect(t, !is_within_notification_schedule(p, 1, 7, 59))
	testing.expect(t, is_within_notification_schedule(p, 1, 8, 0))
	testing.expect(t, is_within_notification_schedule(p, 0, 12, 30)) // Sunday allowed on Every_Day
	testing.expect(t, is_within_notification_schedule(p, 6, 17, 59)) // Saturday allowed on Every_Day
	testing.expect(t, !is_within_notification_schedule(p, 1, 18, 0))
	testing.expect(t, !is_within_notification_schedule(p, 3, 22, 0))

	// Weekdays (Mon=1 .. Fri=5) blocks Sun=0 and Sat=6 even during daytime hours.
	p.notif_schedule_days = .Weekdays
	testing.expect(t, !is_within_notification_schedule(p, 0, 10, 0)) // Sunday
	testing.expect(t, is_within_notification_schedule(p, 1, 10, 0))  // Monday
	testing.expect(t, is_within_notification_schedule(p, 5, 17, 30)) // Friday
	testing.expect(t, !is_within_notification_schedule(p, 6, 10, 0)) // Saturday

	// Overnight wraparound window: 22:00 .. 06:00.
	p.notif_schedule_days = .Every_Day
	p.notif_schedule_start_min = 22 * 60
	p.notif_schedule_end_min = 6 * 60
	testing.expect(t, !is_within_notification_schedule(p, 2, 21, 59))
	testing.expect(t, is_within_notification_schedule(p, 2, 22, 0))
	testing.expect(t, is_within_notification_schedule(p, 2, 23, 45))
	testing.expect(t, is_within_notification_schedule(p, 3, 0, 0))
	testing.expect(t, is_within_notification_schedule(p, 3, 5, 59))
	testing.expect(t, !is_within_notification_schedule(p, 3, 6, 0))
	testing.expect(t, !is_within_notification_schedule(p, 3, 14, 0))

	// Equal start == end acts as an unrestricted 24h window.
	p.notif_schedule_start_min = 9 * 60
	p.notif_schedule_end_min = 9 * 60
	testing.expect(t, is_within_notification_schedule(p, 3, 3, 0))
}

@(test)
test_notif_v2_should_notify_desktop_matrix :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := make_prefs_test_app()
	defer destroy_prefs_test_app(app)

	now_work := Local_Clock{unix_ts = 1_700_000_000, wday = 3, hour = 11, minute = 0} // Wed 11:00
	now_late := Local_Clock{unix_ts = 1_700_040_000, wday = 3, hour = 21, minute = 30} // Wed 21:30

	app.prefs.data.notif_default_rule = .Mentions_And_DMs
	// 1. Default rule = Mentions_And_DMs: normal channel msg suppressed; mention & DM allowed.
	n, att, prev := should_notify_desktop(app, "ch1", false, false, false, false, "Hello team", "", now_work, author_name = "Alice")
	testing.expect(t, !n && !att && prev == "")

	n, att, prev = should_notify_desktop(app, "ch1", false, true, false, false, "Hey @robert check this", "", now_work, author_name = "Alice")
	testing.expect(t, n && att)
	testing.expect_value(t, prev, "Hey @robert check this")

	n, att, prev = should_notify_desktop(app, "ch_dm", true, false, false, false, "Secret DM", "", now_work, author_name = "Alice")
	testing.expect(t, n && att)
	testing.expect_value(t, prev, "Secret DM")

	// 2. Default rule = All: normal channel message notifies.
	app.prefs.data.notif_default_rule = .All
	n, att, prev = should_notify_desktop(app, "ch1", false, false, false, false, "Regular update", "", now_work, author_name = "Alice")
	testing.expect(t, n && att)
	testing.expect_value(t, prev, "Regular update")

	// 3. Default rule = Nothing: suppresses normal, mention, DM, thread reply, and Sync (unless channel override).
	app.prefs.data.notif_default_rule = .Nothing
	n, _, _ = should_notify_desktop(app, "ch1", true, true, true, false, "Hey @robert", "", now_work, author_name = "Alice")
	testing.expect(t, !n)
	n, _, _ = should_notify_desktop(app, "ch1", false, false, false, true, "Standup Sync", "", now_work, author_name = "Alice")
	testing.expect(t, !n)
	// Explicit channel override "all" overrides default Nothing.
	n, _, _ = should_notify_desktop(app, "ch1", false, false, false, false, "Alert", "all", now_work, author_name = "Alice")
	testing.expect(t, n)

	// 4. Thread replies & New Syncs individual toggles under default Mentions_And_DMs.
	app.prefs.data.notif_default_rule = .Mentions_And_DMs
	app.prefs.data.notif_thread_replies = true
	n, _, _ = should_notify_desktop(app, "ch1", false, false, true, false, "Follow-up reply", "", now_work, author_name = "Alice")
	testing.expect(t, n)
	app.prefs.data.notif_thread_replies = false
	n, _, _ = should_notify_desktop(app, "ch1", false, false, true, false, "Follow-up reply", "", now_work, author_name = "Alice")
	testing.expect(t, !n)
	app.prefs.data.notif_thread_replies = true

	app.prefs.data.notif_new_jams = true
	n, _, _ = should_notify_desktop(app, "ch1", false, false, false, true, "Design Sync", "", now_work, author_name = "Alice")
	testing.expect(t, n)
	app.prefs.data.notif_new_jams = false
	n, _, _ = should_notify_desktop(app, "ch1", false, false, false, true, "Design Sync", "", now_work, author_name = "Alice")
	testing.expect(t, !n)
	app.prefs.data.notif_new_jams = true

	// 5. Channel keywords trigger desktop notification + attention just like @mention!
	prefs_set_keywords(app, "outage, invoice, deploy")
	n, att, prev = should_notify_desktop(app, "ch1", false, false, false, false, "Production OUTAGE detected!", "", now_work, author_name = "Alice")
	testing.expect(t, n && att)
	testing.expect_value(t, prev, "Production OUTAGE detected!")
	// Also works on a channel overridden to "mentions", but NEVER on a "muted" channel.
	n, att, _ = should_notify_desktop(app, "ch1", false, false, false, false, "Please approve invoice #9", "mentions", now_work, author_name = "Alice")
	testing.expect(t, n && att)
	n, att, _ = should_notify_desktop(app, "ch1", false, true, false, false, "OUTAGE @robert", "muted", now_work, author_name = "Alice")
	testing.expect(t, !n && !att)

	// 6. Quiet hours schedule suppresses outside working hours, allows inside.
	app.prefs.data.notif_schedule_enabled = true
	app.prefs.data.notif_schedule_days = .Weekdays
	app.prefs.data.notif_schedule_start_min = 8 * 60
	app.prefs.data.notif_schedule_end_min = 18 * 60
	n, att, _ = should_notify_desktop(app, "ch1", true, true, false, false, "Late DM", "", now_late, author_name = "Alice")
	testing.expect(t, !n && !att)
	n, att, _ = should_notify_desktop(app, "ch1", true, true, false, false, "Workday DM", "", now_work, author_name = "Alice")
	testing.expect(t, n && att)
	app.prefs.data.notif_schedule_enabled = false

	// 7. Message preview privacy redaction hides message body cleanly.
	app.prefs.data.notif_include_preview = false
	n, _, prev = should_notify_desktop(app, "ch1", false, true, false, false, "Top secret salary $500k", "", now_work, author_name = "Alice")
	testing.expect(t, n)
	testing.expect(t, !strings.contains(prev, "salary"))
	testing.expect_value(t, prev, "New message from Alice in #general")

	n, _, prev = should_notify_desktop(app, "ch_dm", true, false, false, false, "Confidential DM", "", now_work, author_name = "Alice")
	testing.expect(t, n)
	testing.expect(t, !strings.contains(prev, "Confidential"))
	testing.expect_value(t, prev, "New direct message from Alice")

	n, _, prev = should_notify_desktop(app, "ch1", false, false, false, true, "Private Sync", "", now_work, author_name = "Alice")
	testing.expect(t, n)
	testing.expect_value(t, prev, "New Sync started in #general")
	app.prefs.data.notif_include_preview = true

	// 8. Flash taskbar / bounce dock toggle controls attention return value.
	app.prefs.data.flash_on_mention = false
	n, att, _ = should_notify_desktop(app, "ch1", true, false, false, false, "Ping", "", now_work, author_name = "Alice")
	testing.expect(t, n && !att)
	app.prefs.data.flash_on_mention = true

	// 9. DND & Global Mute suppression (and Reminder bypasses DND but not Global Mute).
	app.client_state.dnd_until = now_work.unix_ts + 3600
	n, _, _ = should_notify_desktop(app, "ch1", true, true, false, false, "During DND", "", now_work, author_name = "Alice")
	testing.expect(t, !n)
	n, _, prev = should_notify_desktop(app, "ch1", false, true, false, false, "Call client", "", now_work, is_reminder = true)
	testing.expect(t, n)
	testing.expect_value(t, prev, "Call client")

	app.muted_global = true
	n, _, _ = should_notify_desktop(app, "ch1", false, true, false, false, "Call client", "", now_work, is_reminder = true)
	testing.expect(t, !n)
}

@(test)
test_notif_v2_exceptions_reset_and_test_notification :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := make_prefs_test_app()
	defer destroy_prefs_test_app(app)

	app.prefs.data.notif_default_rule = .Mentions_And_DMs
	// Add 2 more channels and configure per-channel overrides.
	append(&app.client_state.channels, protocol.Channel{id = "ch2", workspace_id = "ws1", kind = "public", name = "engineering"})
	append(&app.client_state.channels, protocol.Channel{id = "ch3", workspace_id = "ws1", kind = "public", name = "random"})
	app.client_state.notif_level_by_channel["ch1"] = "muted"
	app.client_state.notif_level_by_channel["ch2"] = "all"
	app.client_state.notif_level_by_channel["ch3"] = "mentions" // matches default Mentions_And_DMs -> NOT an exception

	exs := collect_channel_notif_exceptions(app)
	testing.expect_value(t, len(exs), 2)
	testing.expect_value(t, exs[0].channel_id, "ch1")
	testing.expect_value(t, exs[0].level, "muted")
	testing.expect_value(t, exs[1].channel_id, "ch2")
	testing.expect_value(t, exs[1].level, "all")

	// Open Notifications → Schedule & Exceptions subtab and build canvas to bind exception row buttons.
	open_preferences_modal(app, .Notifications)
	testing.expect(t, on_handle(app, ID_PREFS_NOTIF_SUB_SCHEDULE, .Activate))
	testing.expect_value(t, app.prefs.notif_subtab, Prefs_Notif_Subtab.Schedule)
	_ = build_canvas(app)
	testing.expect_value(t, app.prefs.notif_ex_count, 2)

	// Click single-row reset button on first exception (#general · Muted).
	prefs_test_free_jobs(app)
	testing.expect(t, on_handle(app, ID_PREFS_NOTIF_EX_RESET_BASE, .Activate))
	testing.expect_value(t, app.client_state.notif_level_by_channel["ch1"], "mentions")
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Set_Notif_Level)
	testing.expect_value(t, app.jobs[0].str1, "ch1")
	testing.expect_value(t, app.jobs[0].str2, "mentions")

	// Remaining exception count is 1; Reset All clears it.
	exs2 := collect_channel_notif_exceptions(app)
	testing.expect_value(t, len(exs2), 1)
	prefs_test_free_jobs(app)
	testing.expect(t, on_handle(app, ID_PREFS_NOTIF_EX_RESET_ALL, .Activate))
	testing.expect_value(t, app.client_state.notif_level_by_channel["ch2"], "mentions")
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].str1, "ch2")
	testing.expect_value(t, len(collect_channel_notif_exceptions(app)), 0)

	// Schedule controls & 30-min steppers.
	testing.expect(t, on_handle(app, ID_PREFS_NOTIF_SCHED_TOGGLE, .Activate))
	testing.expect(t, app.prefs.data.notif_schedule_enabled)
	testing.expect(t, on_handle(app, ID_PREFS_NOTIF_SCHED_WEEKDAYS, .Activate))
	testing.expect_value(t, app.prefs.data.notif_schedule_days, Prefs_Notif_Schedule_Days.Weekdays)
	testing.expect(t, on_handle(app, ID_PREFS_NOTIF_SCHED_START_INC, .Activate))
	testing.expect_value(t, app.prefs.data.notif_schedule_start_min, 8 * 60 + 30)
	testing.expect(t, on_handle(app, ID_PREFS_NOTIF_SCHED_END_DEC, .Activate))
	testing.expect_value(t, app.prefs.data.notif_schedule_end_min, 17 * 60 + 30)

	// Switch back to General subtab: test keywords commit, toggles & Send Test Notification (preview ON & OFF).
	testing.expect(t, on_handle(app, ID_PREFS_NOTIF_SUB_GENERAL, .Activate))
	testing.expect(t, on_text_commit(app, ID_PREFS_NOTIF_KEYWORDS_FLD, "outage, deploy"))
	testing.expect_value(t, app.prefs.data.notif_keywords, "outage, deploy")
	testing.expect(t, on_handle(app, ID_PREFS_NOTIF_SOUND_TOGGLE, .Activate))
	testing.expect(t, app.prefs.data.notif_mute_sounds)

	testing.expect(t, on_handle(app, ID_PREFS_NOTIF_TEST_BTN, .Activate))
	testing.expect_value(t, app.prefs.test_notif_seq, u64(1))
	testing.expect(t, strings.contains(string(app.prefs.last_test_notif_buf[:app.prefs.last_test_notif_len]), "Test notification"))
	testing.expect_value(t, app.status_banner, "Test notification sent")

	testing.expect(t, on_handle(app, ID_PREFS_NOTIF_PREV_TOGGLE, .Activate))
	testing.expect(t, !app.prefs.data.notif_include_preview)
	testing.expect(t, on_handle(app, ID_PREFS_NOTIF_TEST_BTN, .Activate))
	testing.expect_value(t, app.prefs.test_notif_seq, u64(2))
	testing.expect_value(t, string(app.prefs.last_test_notif_buf[:app.prefs.last_test_notif_len]), "New message from Alice in #general")
}

@(test)
test_notif_v2_all_subtabs_no_overlap_and_no_clipping :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := make_prefs_test_app()
	defer destroy_prefs_test_app(app)

	// Seed 4 overridden channels to exercise overflow caption too.
	append(&app.client_state.channels, protocol.Channel{id = "ch2", workspace_id = "ws1", kind = "public", name = "engineering"})
	append(&app.client_state.channels, protocol.Channel{id = "ch3", workspace_id = "ws1", kind = "public", name = "random"})
	append(&app.client_state.channels, protocol.Channel{id = "ch4", workspace_id = "ws1", kind = "dm", name = "Maya Chen"})
	app.client_state.notif_level_by_channel["ch1"] = "muted"
	app.client_state.notif_level_by_channel["ch2"] = "all"
	app.client_state.notif_level_by_channel["ch3"] = "muted"
	app.client_state.notif_level_by_channel["ch4"] = "all"

	open_preferences_modal(app, .Notifications)
	prefs_set_keywords(app, "outage, invoice, deploy")

	Scenario :: struct {
		name:     string,
		subtab:   Prefs_Notif_Subtab,
		sched_on: bool,
		with_ex:  bool,
		light:    bool,
	}
	scenarios := [6]Scenario{
		{"General Dark",                    .General,  false, true,  false},
		{"General Light",                   .General,  false, true,  true},
		{"Schedule ON + 4 Exceptions Dark", .Schedule, true,  true,  false},
		{"Schedule ON + 4 Exceptions Light",.Schedule, true,  true,  true},
		{"Schedule OFF + 4 Exceptions Dark",.Schedule, false, true,  false},
		{"Schedule OFF + 0 Exceptions Dark",.Schedule, false, false, false},
	}

	for sc in scenarios {
		app.prefs.notif_subtab = sc.subtab
		app.prefs.data.notif_schedule_enabled = sc.sched_on
		app.theme = awen_light_theme() if sc.light else awen_dark_theme()
		if sc.with_ex {
			app.client_state.notif_level_by_channel["ch1"] = "muted"
			app.client_state.notif_level_by_channel["ch2"] = "all"
			app.client_state.notif_level_by_channel["ch3"] = "muted"
			app.client_state.notif_level_by_channel["ch4"] = "all"
		} else {
			app.client_state.notif_level_by_channel["ch1"] = "mentions"
			app.client_state.notif_level_by_channel["ch2"] = "mentions"
			app.client_state.notif_level_by_channel["ch3"] = "mentions"
			app.client_state.notif_level_by_channel["ch4"] = "mentions"
		}

		canvas := build_canvas(app)
		seen := make(map[dagda.Object_Id]bool, len(canvas.elements), context.temp_allocator)
		modal_start := -1
		card_bounds: dagda.Rect
		for el, i in canvas.elements {
			testing.expectf(t, !(el.info.id in seen), "%s: duplicate Object_Id %d (%s)", sc.name, el.info.id, el.info.role)
			seen[el.info.id] = true
			if el.info.id == ID_PREFS_SCRIM {
				modal_start = i
			}
			if el.info.id == ID_PREFS_CARD {
				card_bounds = el.bounds
			}
		}
		testing.expect(t, modal_start >= 0)
		testing.expect(t, card_bounds.width > 0 && card_bounds.height > 0)

		modal_els := canvas.elements[modal_start:]
		for bi := 0; bi < len(modal_els); bi += 1 {
			el := modal_els[bi]
			// Verify IDs stay within reserved Preferences range 4_200..4_499.
			testing.expectf(
				t,
				el.info.id >= dagda.Object_Id(4_200) && el.info.id <= dagda.Object_Id(4_499),
				"%s: out-of-range id %d (%s)", sc.name, el.info.id, el.info.role,
			)
			// Verify zero clipping outside the modal card (skip full-window scrim & backdrop buttons).
			if el.info.id > ID_PREFS_CARD {
				testing.expectf(
					t,
					el.bounds.x >= card_bounds.x &&
					el.bounds.y >= card_bounds.y &&
					el.bounds.x + el.bounds.width <= card_bounds.x + card_bounds.width + 0.5 &&
					el.bounds.y + el.bounds.height <= card_bounds.y + card_bounds.height + 0.5,
					"%s: element %s (%d) clips outside modal card (%v vs %v)",
					sc.name, el.info.role, el.info.id, el.bounds, card_bounds,
				)
			}
			if el.kind != .Button {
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
						!prefs_rects_overlap(el.bounds, o.bounds),
						"%s: Label %s (%d) overlaps Button %s (%d)",
						sc.name, o.info.role, o.info.id, el.info.role, el.info.id,
					)
				}
				if oi > bi && (o.kind == .Rectangle || o.kind == .Image || o.kind == .Label) {
					testing.expectf(
						t,
						!prefs_rects_overlap(el.bounds, o.bounds),
						"%s: %v %s (%d) drawn on top of Button %s (%d)",
						sc.name, o.kind, o.info.role, o.info.id, el.info.role, el.info.id,
					)
				}
			}
		}
	}
}

@(test)
test_message_already_in_view :: proc(t: ^testing.T) {
	// The open channel in the focused window is already on screen.
	testing.expect(t, message_already_in_view(true, "ch1", "ch1", false, false, false, false))

	// Another channel, or a window in the background or hidden in the tray, notifies.
	testing.expect(t, !message_already_in_view(true, "ch1", "ch2", false, false, false, false))
	testing.expect(t, !message_already_in_view(false, "ch1", "ch1", false, false, false, false))
	testing.expect(t, !message_already_in_view(true, "", "", false, false, false, false))

	// Mentions, thread replies, Syncs and reminders always notify.
	testing.expect(t, !message_already_in_view(true, "ch1", "ch1", true, false, false, false))
	testing.expect(t, !message_already_in_view(true, "ch1", "ch1", false, true, false, false))
	testing.expect(t, !message_already_in_view(true, "ch1", "ch1", false, false, true, false))
	testing.expect(t, !message_already_in_view(true, "ch1", "ch1", false, false, false, true))
}

@(test)
test_effective_channel_notif_level_follows_default_rule :: proc(t: ^testing.T) {
	app := make_prefs_test_app()
	defer destroy_prefs_test_app(app)

	// A channel with no setting shows what the default rule really does.
	testing.expect_value(t, effective_channel_notif_level(app, ""), "all")
	app.prefs.data.notif_default_rule = .Mentions_And_DMs
	testing.expect_value(t, effective_channel_notif_level(app, ""), "mentions")
	app.prefs.data.notif_default_rule = .Nothing
	testing.expect_value(t, effective_channel_notif_level(app, ""), "muted")

	// The channel's own setting wins.
	testing.expect_value(t, effective_channel_notif_level(app, "all"), "all")
}

// Drawing must not consume a pending notification: Dagda refuses to post while
// the canvas is being built, so it would be lost.
@(test)
test_canvas_build_leaves_notification_pending :: proc(t: ^testing.T) {
	app := make_prefs_test_app()
	defer destroy_prefs_test_app(app)

	app.client_state.notification_seq = app.last_notif_seq + 1
	_ = build_canvas(app)
	testing.expect(t, app.last_notif_seq < app.client_state.notification_seq)

	post_pending_notifications(app, false)
	testing.expect_value(t, app.last_notif_seq, app.client_state.notification_seq)
}
