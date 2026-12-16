#+test
package main

import "core:strings"
import "core:testing"
import "core:time"
import "dagda:dagda"

import "awen:client"
import "awen:protocol"

@(private = "file")
sr_test_free_jobs :: proc(jobs: ^[dynamic]Net_Job) {
	for &j in jobs^ {
		if j.str1 != "" { delete(j.str1) }
		if j.str2 != "" { delete(j.str2) }
		if j.str3 != "" { delete(j.str3) }
		for i in 0 ..< min(j.att_count, MAX_PENDING_ATTACHMENTS) {
			if j.att_ids[i] != "" { delete(j.att_ids[i]) }
		}
	}
	clear(jobs)
}

@(test)
test_status_dnd_and_reminder_formatting :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Fixed timestamp: 2026-12-16 14:00:00 UTC
	now_t, ok := time.components_to_time(2026, 12, 16, 14, 0, 0)
	testing.expect(t, ok)
	now_ts := time.to_unix_seconds(now_t)

	// Tomorrow morning 09:00 UTC -> 2026-12-17 09:00:00 UTC
	tom_ts := compute_tomorrow_morning_unix(now_ts)
	testing.expect(t, tom_ts > now_ts)
	ty, tmon, td := time.date(time.unix(tom_ts, 0))
	th, tm, _ := time.clock_from_time(time.unix(tom_ts, 0))
	testing.expect_value(t, ty, 2026)
	testing.expect_value(t, int(tmon), 12)
	testing.expect_value(t, td, 17)
	testing.expect_value(t, th, 9)
	testing.expect_value(t, tm, 0)

	// Reminder presets
	testing.expect_value(t, compute_reminder_preset_unix(.Min_15, now_ts), now_ts + 900)
	testing.expect_value(t, compute_reminder_preset_unix(.Hour_1, now_ts), now_ts + 3600)
	testing.expect_value(t, compute_reminder_preset_unix(.Hour_3, now_ts), now_ts + 10800)
	testing.expect_value(t, compute_reminder_preset_unix(.Tomorrow, now_ts), tom_ts)

	// DND badge formatting
	buf: [64]u8
	lbl_off, act_off := format_dnd_status(buf[:], 0, now_ts)
	testing.expect(t, !act_off)
	testing.expect_value(t, lbl_off, "Notifications active")

	lbl_today, act_today := format_dnd_status(buf[:], now_ts + 3600, now_ts)
	testing.expect(t, act_today)
	testing.expect_value(t, lbl_today, "🌙 DND active until 15:00")

	lbl_tom, act_tom := format_dnd_status(buf[:], tom_ts, now_ts)
	testing.expect(t, act_tom)
	testing.expect_value(t, lbl_tom, "🌙 DND active until tomorrow 09:00")

	// Me card status formatting
	me_buf: [128]u8
	testing.expect_value(t, format_me_card_status(me_buf[:], "", "", 0, now_ts), "Online")
	testing.expect_value(t, format_me_card_status(me_buf[:], "🎧", "Deep focus", 0, now_ts), "🎧 Deep focus")
	testing.expect_value(t, format_me_card_status(me_buf[:], "", "", now_ts + 1800, now_ts), "🌙 DND until 14:30")
	testing.expect_value(t, format_me_card_status(me_buf[:], "🎧", "Deep focus", now_ts + 1800, now_ts), "🌙 DND · 🎧 Deep focus")

	// Reminder due formatting
	due_buf: [64]u8
	testing.expect_value(t, format_reminder_due(due_buf[:], now_ts - 5, now_ts), "Due now · 13:59")
	testing.expect_value(t, format_reminder_due(due_buf[:], now_ts + 42 * 60, now_ts), "in 42m · 14:42")
	testing.expect_value(t, format_reminder_due(due_buf[:], now_ts + 90 * 60, now_ts), "in 1h 30m · 15:30")
	testing.expect_value(t, format_reminder_due(due_buf[:], tom_ts, now_ts), "Tomorrow · 09:00")

	// Sorted reminder upsert
	rems := make([dynamic]protocol.Reminder)
	defer delete(rems)
	upsert_reminder_sorted(&rems, {id = "r2", text = "Later", remind_at = now_ts + 7200})
	upsert_reminder_sorted(&rems, {id = "r1", text = "Soon", remind_at = now_ts + 900})
	upsert_reminder_sorted(&rems, {id = "r2", text = "Later updated", remind_at = now_ts + 3600})
	testing.expect_value(t, len(rems), 2)
	testing.expect_value(t, rems[0].id, "r1")
	testing.expect_value(t, rems[1].id, "r2")
	testing.expect_value(t, rems[1].text, "Later updated")
}

@(test)
test_status_and_reminders_canvas_and_interactions :: proc(t: ^testing.T) {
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
		sr_test_free_jobs(&app.jobs)
		destroy_attachment_state(app)
		delete(app.jobs)
		delete(app.search_hits)
		delete(app.timeline_items)
		delete(app.timeline_id_to_idx)
		delete(app.timeline_row_had_footer)
	}

	app.theme = awen_dark_theme()
	init_menus_and_actions(app)
	app.signed_in = true
	app.client_state.has_me = true
	app.client_state.me = {
		id           = "u1",
		kind         = "human",
		handle       = "alice",
		display_name = "Alice",
		status       = "active",
		status_emoji = "🎧",
		status_text  = "Deep focus",
	}
	now_ts := protocol.now_unix()
	app.client_state.dnd_until = now_ts + 3600
	app.client_state.active_workspace_id = "ws1"
	append(&app.client_state.workspaces, protocol.Workspace{id = "ws1", slug = "demo", name = "Demo", role = "owner"})
	append(&app.client_state.actors, app.client_state.me)
	append(&app.client_state.channels, protocol.Channel{id = "ch1", workspace_id = "ws1", kind = "public", name = "general"})
	app.client_state.active_channel_id = "ch1"
	append(&app.client_state.reminders, protocol.Reminder{
		id         = "rem_abc",
		channel_id = "ch1",
		actor_id   = "u1",
		text       = "Ship desktop release",
		remind_at  = now_ts + 2520,
		created_at = now_ts,
	})

	// Verify clock icon is registered at IMG_ICON_CLOCK (u64(9)).
	testing.expect_value(t, app.dagda_images[MAX_CACHED_IMAGES + 8].id, IMG_ICON_CLOCK)

	check_unique_ids :: proc(t: ^testing.T, elements: []dagda.Canvas_Element, label: string) {
		seen := make(map[dagda.Object_Id]bool, len(elements), context.temp_allocator)
		for el in elements {
			testing.expectf(t, !(el.info.id in seen), "%s: duplicate Object_Id %d (%s)", label, el.info.id, el.info.role)
			seen[el.info.id] = true
		}
	}

	// 1. Clicking profile card or any overlay opens/toggles Status & DND panel.
	testing.expect(t, on_handle(app, ID_ME_PILL_BG, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Status)
	testing.expect_value(t, app.sr.emoji_text, "🎧")
	testing.expect_value(t, app.sr.status_text, "Deep focus")

	canvas_st := build_canvas(app)
	check_unique_ids(t, canvas_st.elements, "status_panel")
	// Verify ID_ME_PILL_BG is a clickable .Button and ID_NAV_REMINDERS is present.
	found_me_btn := false
	found_nav_rem := false
	for el in canvas_st.elements {
		if el.info.id == ID_ME_PILL_BG {
			testing.expect_value(t, el.kind, dagda.Element_Kind.Button)
			found_me_btn = true
		}
		if el.info.id == ID_NAV_REMINDERS {
			testing.expect_value(t, el.kind, dagda.Element_Kind.Button)
			testing.expect(t, strings.contains(el.text, "Reminders (1)"))
			found_nav_rem = true
		}
	}
	testing.expect(t, found_me_btn)
	testing.expect(t, found_nav_rem)

	// Clicking overlay ID_ME_NAME closes when already open, and clicking ID_ME_STATUS reopens.
	testing.expect(t, on_handle(app, ID_ME_NAME, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.None)
	testing.expect(t, on_handle(app, ID_ME_STATUS, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Status)

	// 2. Quick preset click enqueues Update_Status.
	sr_test_free_jobs(&app.jobs)
	testing.expect(t, on_handle(app, ID_STATUS_PRESET_BASE + 0, .Activate))
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Update_Status)
	testing.expect_value(t, app.jobs[0].str1, "In a meeting")
	testing.expect_value(t, app.jobs[0].str2, "🗓️")

	// 3. Custom status edit + save + clear.
	sr_test_free_jobs(&app.jobs)
	testing.expect(t, on_text_commit(app, ID_STATUS_EMOJI_FLD, "🚀"))
	testing.expect(t, on_text_commit(app, ID_STATUS_TEXT_FLD, "Shipping v0.18"))
	testing.expect(t, on_handle(app, ID_STATUS_SAVE_BTN, .Activate))
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Update_Status)
	testing.expect_value(t, app.jobs[0].str1, "Shipping v0.18")
	testing.expect_value(t, app.jobs[0].str2, "🚀")

	sr_test_free_jobs(&app.jobs)
	testing.expect(t, on_handle(app, ID_STATUS_CLEAR_BTN, .Activate))
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Update_Status)
	testing.expect_value(t, app.jobs[0].str1, "")
	testing.expect_value(t, app.jobs[0].str2, "")

	// 4. DND preset clicks (30m, 1h, 2h, Until tomorrow, Turn Off).
	sr_test_free_jobs(&app.jobs)
	testing.expect(t, on_handle(app, ID_STATUS_DND_30M, .Activate))
	testing.expect(t, on_handle(app, ID_STATUS_DND_1H, .Activate))
	testing.expect(t, on_handle(app, ID_STATUS_DND_2H, .Activate))
	testing.expect(t, on_handle(app, ID_STATUS_DND_TOMORROW, .Activate))
	testing.expect(t, on_handle(app, ID_STATUS_DND_OFF, .Activate))
	testing.expect_value(t, len(app.jobs), 5)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Set_DND)
	testing.expect_value(t, app.jobs[0].num, i64(30))
	testing.expect(t, !app.jobs[0].flag)
	testing.expect_value(t, app.jobs[1].num, i64(60))
	testing.expect_value(t, app.jobs[2].num, i64(120))
	testing.expect(t, app.jobs[3].flag && app.jobs[3].num > now_ts)
	testing.expect(t, app.jobs[4].flag && app.jobs[4].num == 0)

	// 5. Reminders sidebar nav & palette action.
	sr_test_free_jobs(&app.jobs)
	testing.expect(t, on_handle(app, ID_NAV_REMINDERS, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Reminders)
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Load_Reminders_List)

	canvas_rem := build_canvas(app)
	check_unique_ids(t, canvas_rem.elements, "reminders_panel")
	testing.expect_value(t, app.sr.rem_row_count, 1)

	// 6. Select preset 1h, enter reminder note, submit -> Create_Reminder job.
	sr_test_free_jobs(&app.jobs)
	testing.expect(t, on_handle(app, ID_REM_PRESET_1H, .Activate))
	testing.expect_value(t, app.sr.rem_preset, Reminder_Preset.Hour_1)
	testing.expect(t, on_text_commit(app, ID_REM_TEXT_FLD, "Check CI logs"))
	testing.expect(t, on_handle(app, ID_REM_CREATE_BTN, .Activate))
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Create_Reminder)
	testing.expect_value(t, app.jobs[0].str1, "ch1")
	testing.expect_value(t, app.jobs[0].str2, "Check CI logs")
	testing.expect(t, app.jobs[0].flag && app.jobs[0].num >= now_ts + 3500)
	testing.expect_value(t, app.sr.rem_text, "")

	// 7. Click Dismiss on reminder row 0 -> Delete_Reminder job.
	sr_test_free_jobs(&app.jobs)
	testing.expect(t, on_handle(app, ID_REM_DISMISS_BASE + 0, .Activate))
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Delete_Reminder)
	testing.expect_value(t, app.jobs[0].str1, "rem_abc")

	// 8. Command palette actions awen.status_picker & awen.reminders.
	sr_test_free_jobs(&app.jobs)
	testing.expect(t, on_action(app, {name = "awen.status_picker"}))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Status)
	testing.expect(t, on_action(app, {name = "awen.reminders"}))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Reminders)
}
