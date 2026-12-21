package main

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:protocol"

// #33 Status & Reminders — Reserved Object_Id range: 3_200 .. 3_399.
ID_NAV_REMINDERS       :: dagda.Object_Id(3_200)
ID_NAV_ICON_REMINDERS  :: dagda.Object_Id(3_201)

// Status & Do Not Disturb panel IDs (3_210 .. 3_279).
ID_STATUS_QUICK_HDR    :: dagda.Object_Id(3_210)
ID_STATUS_PRESET_BASE  :: dagda.Object_Id(3_211) // 3_211 .. 3_215 (5 quick presets)
ID_STATUS_CUSTOM_CARD  :: dagda.Object_Id(3_220)
ID_STATUS_CUSTOM_TITLE :: dagda.Object_Id(3_221)
ID_STATUS_EMOJI_LBL    :: dagda.Object_Id(3_222)
ID_STATUS_EMOJI_FLD    :: dagda.Object_Id(3_223)
ID_STATUS_TEXT_LBL     :: dagda.Object_Id(3_224)
ID_STATUS_TEXT_FLD     :: dagda.Object_Id(3_225)
ID_STATUS_SAVE_BTN     :: dagda.Object_Id(3_226)
ID_STATUS_CLEAR_BTN    :: dagda.Object_Id(3_227)
ID_STATUS_DND_CARD     :: dagda.Object_Id(3_230)
ID_STATUS_DND_TITLE    :: dagda.Object_Id(3_231)
ID_STATUS_DND_BADGE    :: dagda.Object_Id(3_232)
ID_STATUS_DND_30M      :: dagda.Object_Id(3_233)
ID_STATUS_DND_1H       :: dagda.Object_Id(3_234)
ID_STATUS_DND_2H       :: dagda.Object_Id(3_235)
ID_STATUS_DND_TOMORROW :: dagda.Object_Id(3_236)
ID_STATUS_DND_OFF      :: dagda.Object_Id(3_237)

// Reminders panel IDs (3_280 .. 3_399).
ID_REM_FORM_CARD       :: dagda.Object_Id(3_280)
ID_REM_FORM_TITLE      :: dagda.Object_Id(3_281)
ID_REM_TEXT_LBL        :: dagda.Object_Id(3_282)
ID_REM_TEXT_FLD        :: dagda.Object_Id(3_283)
ID_REM_WHEN_LBL        :: dagda.Object_Id(3_284)
ID_REM_PRESET_15M      :: dagda.Object_Id(3_285)
ID_REM_PRESET_1H       :: dagda.Object_Id(3_286)
ID_REM_PRESET_3H       :: dagda.Object_Id(3_287)
ID_REM_PRESET_TOMORROW :: dagda.Object_Id(3_288)
ID_REM_CREATE_BTN      :: dagda.Object_Id(3_289)
ID_REM_LIST_HDR        :: dagda.Object_Id(3_290)
ID_REM_EMPTY_LBL       :: dagda.Object_Id(3_291)

MAX_VISIBLE_REMINDERS  :: 16
ID_REM_CARD_BASE       :: dagda.Object_Id(3_300) // 3_300 .. 3_315
ID_REM_TEXT_BASE       :: dagda.Object_Id(3_320) // 3_320 .. 3_335
ID_REM_META_BASE       :: dagda.Object_Id(3_340) // 3_340 .. 3_355
ID_REM_DISMISS_BASE    :: dagda.Object_Id(3_360) // 3_360 .. 3_375

STATUS_PRESET_COUNT :: 5

Status_Preset :: struct {
	emoji: string,
	text:  string,
	label: string,
}

STATUS_PRESETS := [STATUS_PRESET_COUNT]Status_Preset{
	{emoji = "🗓️", text = "In a meeting",     label = "🗓️  In a meeting"},
	{emoji = "🎧",  text = "Deep focus",       label = "🎧  Deep focus"},
	{emoji = "🚗",  text = "Commuting",        label = "🚗  Commuting"},
	{emoji = "🌴",  text = "Out of office",    label = "🌴  Out of office"},
	{emoji = "🟢",  text = "Working remotely", label = "🟢  Working remotely"},
}

Reminder_Preset :: enum {
	Min_15,
	Hour_1,
	Hour_3,
	Tomorrow,
}

Status_Reminders_State :: struct {
	// Custom Status form fields.
	emoji_text:     string,
	emoji_buf:      [32]u8,
	status_text:    string,
	status_buf:     [128]u8,
	dnd_badge_buf:  [64]u8,

	// Sidebar Reminders nav label buffer.
	nav_rem_buf:    [40]u8,

	// Create Reminder form & list display buffers.
	rem_text:       string,
	rem_text_buf:   [256]u8,
	rem_preset:     Reminder_Preset,
	rem_hdr_buf:    [48]u8,
	rem_row_ids:    [MAX_VISIBLE_REMINDERS][64]u8,
	rem_row_id_len: [MAX_VISIBLE_REMINDERS]int,
	rem_text_bufs:  [MAX_VISIBLE_REMINDERS][128]u8,
	rem_meta_bufs:  [MAX_VISIBLE_REMINDERS][96]u8,
	rem_row_count:  int,
}

@(private = "file")
sr_copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	copy(dst[:n], src[:n])
	return string(dst[:n])
}

// Computes Unix timestamp for tomorrow at 09:00 UTC (always strictly in the future).
compute_tomorrow_morning_unix :: proc(now_ts: i64) -> i64 {
	next_day := time.unix(now_ts + 86400, 0)
	y, mon, d := time.date(next_day)
	target, ok := time.components_to_time(y, int(mon), d, 9, 0, 0)
	if !ok {
		return now_ts + 24 * 3600
	}
	ts := time.to_unix_seconds(target)
	if ts <= now_ts {
		return now_ts + 24 * 3600
	}
	return ts
}

// Computes the target Unix timestamp for a Reminder_Preset relative to `now_ts`.
compute_reminder_preset_unix :: proc(preset: Reminder_Preset, now_ts: i64) -> i64 {
	switch preset {
	case .Min_15:   return now_ts + 15 * 60
	case .Hour_1:   return now_ts + 60 * 60
	case .Hour_3:   return now_ts + 3 * 60 * 60
	case .Tomorrow: return compute_tomorrow_morning_unix(now_ts)
	}
	return now_ts + 15 * 60
}

// Formats DND indicator badge text and active flag for the Status & DND panel.
format_dnd_status :: proc(buf: []u8, dnd_until, now_ts: i64) -> (label: string, active: bool) {
	if dnd_until <= now_ts {
		return sr_copy_into(buf, "Notifications active"), false
	}
	t := time.unix(dnd_until, 0)
	h, m, _ := time.clock_from_time(t)
	if dnd_until / 86400 == now_ts / 86400 {
		return fmt.bprintf(buf, "🌙 DND active until %02d:%02d", h, m), true
	}
	return fmt.bprintf(buf, "🌙 DND active until tomorrow %02d:%02d", h, m), true
}

// Formats the bottom-left profile card subtitle showing active status and/or DND state.
format_me_card_status :: proc(buf: []u8, status_emoji, status_text: string, dnd_until, now_ts: i64) -> string {
	is_dnd := dnd_until > now_ts
	has_emoji := strings.trim_space(status_emoji) != ""
	has_text := strings.trim_space(status_text) != ""
	if is_dnd {
		if has_emoji && has_text {
			return fmt.bprintf(buf, "🌙 DND · %s %s", status_emoji, status_text)
		}
		if has_text {
			return fmt.bprintf(buf, "🌙 DND · %s", status_text)
		}
		if has_emoji {
			return fmt.bprintf(buf, "🌙 DND · %s", status_emoji)
		}
		t := time.unix(dnd_until, 0)
		h, m, _ := time.clock_from_time(t)
		return fmt.bprintf(buf, "🌙 DND until %02d:%02d", h, m)
	}
	if has_emoji && has_text {
		return fmt.bprintf(buf, "%s %s", status_emoji, status_text)
	}
	if has_text {
		return fmt.bprintf(buf, "%s", status_text)
	}
	if has_emoji {
		return fmt.bprintf(buf, "%s", status_emoji)
	}
	return sr_copy_into(buf, "Online")
}

// Formats a reminder's due time as relative + clock time (e.g. "in 42m · 14:30" or "Tomorrow · 09:00").
format_reminder_due :: proc(buf: []u8, remind_at, now_ts: i64) -> string {
	t := time.unix(remind_at, 0)
	h, m, _ := time.clock_from_time(t)
	delta := remind_at - now_ts
	if delta <= 0 {
		return fmt.bprintf(buf, "Due now · %02d:%02d", h, m)
	}
	if delta < 60 {
		return fmt.bprintf(buf, "in <1m · %02d:%02d", h, m)
	}
	if delta < 3600 {
		mins := max(delta / 60, 1)
		return fmt.bprintf(buf, "in %dm · %02d:%02d", mins, h, m)
	}
	if remind_at / 86400 == now_ts / 86400 {
		hrs := delta / 3600
		rem_m := (delta % 3600) / 60
		if rem_m > 0 {
			return fmt.bprintf(buf, "in %dh %dm · %02d:%02d", hrs, rem_m, h, m)
		}
		return fmt.bprintf(buf, "in %dh · %02d:%02d", hrs, h, m)
	}
	if remind_at / 86400 == now_ts / 86400 + 1 {
		return fmt.bprintf(buf, "Tomorrow · %02d:%02d", h, m)
	}
	days := max(delta / 86400, 1)
	return fmt.bprintf(buf, "in %dd · %02d:%02d", days, h, m)
}

// Inserts or updates a reminder in `list` and keeps items sorted earliest-first.
upsert_reminder_sorted :: proc(list: ^[dynamic]protocol.Reminder, rem: protocol.Reminder) {
	for &existing in list^ {
		if existing.id == rem.id {
			existing = rem
			slice.sort_by(list[:], proc(a, b: protocol.Reminder) -> bool {
				return a.remind_at < b.remind_at
			})
			return
		}
	}
	append(list, rem)
	slice.sort_by(list[:], proc(a, b: protocol.Reminder) -> bool {
		return a.remind_at < b.remind_at
	})
}

open_status_panel :: proc(app: ^Desktop_App) {
	app.ws_picker_open = false
	app.emoji_picker_open = false
	app.emoji_picker_msg_id = ""
	app.right_panel = .Status

	sync.mutex_lock(&app.client_state.mu)
	cur_emoji := strings.clone(app.client_state.me.status_emoji, context.temp_allocator)
	cur_text := strings.clone(app.client_state.me.status_text, context.temp_allocator)
	sync.mutex_unlock(&app.client_state.mu)

	app.sr.emoji_text = sr_copy_into(app.sr.emoji_buf[:], cur_emoji)
	app.sr.status_text = sr_copy_into(app.sr.status_buf[:], cur_text)
}

open_reminders_panel :: proc(app: ^Desktop_App) {
	app.ws_picker_open = false
	app.emoji_picker_open = false
	app.emoji_picker_msg_id = ""
	app.right_panel = .Reminders
	enqueue_job(app, {kind = .Load_Reminders_List})
}

apply_status_preset :: proc(app: ^Desktop_App, idx: int) -> bool {
	if idx < 0 || idx >= STATUS_PRESET_COUNT {
		return false
	}
	p := STATUS_PRESETS[idx]
	app.sr.emoji_text = sr_copy_into(app.sr.emoji_buf[:], p.emoji)
	app.sr.status_text = sr_copy_into(app.sr.status_buf[:], p.text)
	enqueue_job(app, {kind = .Update_Status, str1 = p.text, str2 = p.emoji})
	return true
}

submit_custom_status :: proc(app: ^Desktop_App) -> bool {
	emoji := strings.trim_space(app.sr.emoji_text)
	text := strings.trim_space(app.sr.status_text)
	enqueue_job(app, {kind = .Update_Status, str1 = text, str2 = emoji})
	return true
}

clear_custom_status :: proc(app: ^Desktop_App) -> bool {
	app.sr.emoji_text = sr_copy_into(app.sr.emoji_buf[:], "")
	app.sr.status_text = sr_copy_into(app.sr.status_buf[:], "")
	enqueue_job(app, {kind = .Update_Status, str1 = "", str2 = ""})
	return true
}

submit_create_reminder :: proc(app: ^Desktop_App) -> bool {
	note := strings.trim_space(app.sr.rem_text)
	if note == "" {
		set_status_banner(app, "Enter a reminder note first")
		return true
	}
	sync.mutex_lock(&app.client_state.mu)
	cid := strings.clone(app.client_state.active_channel_id, context.temp_allocator)
	sync.mutex_unlock(&app.client_state.mu)

	now_ts := protocol.now_unix()
	remind_at := compute_reminder_preset_unix(app.sr.rem_preset, now_ts)
	enqueue_job(app, {kind = .Create_Reminder, str1 = cid, str2 = note, num = remind_at, flag = true})
	app.sr.rem_text = sr_copy_into(app.sr.rem_text_buf[:], "")
	return true
}

handle_status_reminders_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	// Quick Status Presets (3_211 .. 3_215)
	if id >= ID_STATUS_PRESET_BASE && id < ID_STATUS_PRESET_BASE + dagda.Object_Id(STATUS_PRESET_COUNT) {
		return apply_status_preset(app, int(id - ID_STATUS_PRESET_BASE))
	}

	switch id {
	case ID_STATUS_SAVE_BTN:
		return submit_custom_status(app)
	case ID_STATUS_CLEAR_BTN:
		return clear_custom_status(app)
	case ID_STATUS_DND_30M:
		enqueue_job(app, {kind = .Set_DND, num = 30, flag = false})
		return true
	case ID_STATUS_DND_1H:
		enqueue_job(app, {kind = .Set_DND, num = 60, flag = false})
		return true
	case ID_STATUS_DND_2H:
		enqueue_job(app, {kind = .Set_DND, num = 120, flag = false})
		return true
	case ID_STATUS_DND_TOMORROW:
		target := compute_tomorrow_morning_unix(protocol.now_unix())
		enqueue_job(app, {kind = .Set_DND, num = target, flag = true})
		return true
	case ID_STATUS_DND_OFF:
		enqueue_job(app, {kind = .Set_DND, num = 0, flag = true})
		return true

	case ID_REM_PRESET_15M:
		app.sr.rem_preset = .Min_15
		return true
	case ID_REM_PRESET_1H:
		app.sr.rem_preset = .Hour_1
		return true
	case ID_REM_PRESET_3H:
		app.sr.rem_preset = .Hour_3
		return true
	case ID_REM_PRESET_TOMORROW:
		app.sr.rem_preset = .Tomorrow
		return true
	case ID_REM_CREATE_BTN:
		return submit_create_reminder(app)
	}

	// Dismiss / Done buttons on Upcoming Reminders list.
	if id >= ID_REM_DISMISS_BASE && id < ID_REM_DISMISS_BASE + dagda.Object_Id(app.sr.rem_row_count) {
		idx := int(id - ID_REM_DISMISS_BASE)
		n := app.sr.rem_row_id_len[idx]
		if n > 0 {
			rem_id := string(app.sr.rem_row_ids[idx][:n])
			enqueue_job(app, {kind = .Delete_Reminder, str1 = rem_id})
			return true
		}
	}

	return false
}

status_reminders_before_commit :: proc(app: ^Desktop_App, prop: sdlhost.Text_Edit_Proposal) -> (sdlhost.Text_Edit_Decision, bool) {
	if prop.field_id == ID_STATUS_EMOJI_FLD && prop.source == .Return {
		app.sr.emoji_text = sr_copy_into(app.sr.emoji_buf[:], prop.current_text)
		_ = submit_custom_status(app)
		return {kind = .Refuse}, true
	}
	if prop.field_id == ID_STATUS_TEXT_FLD && prop.source == .Return {
		app.sr.status_text = sr_copy_into(app.sr.status_buf[:], prop.current_text)
		_ = submit_custom_status(app)
		return {kind = .Refuse}, true
	}
	if prop.field_id == ID_REM_TEXT_FLD && prop.source == .Return {
		app.sr.rem_text = sr_copy_into(app.sr.rem_text_buf[:], prop.current_text)
		if submit_create_reminder(app) {
			return {kind = .Replace, text = "", caret = 0}, true
		}
		return {kind = .Refuse}, true
	}
	return {}, false
}

status_reminders_text_commit :: proc(app: ^Desktop_App, id: dagda.Object_Id, new_text: string) -> bool {
	switch id {
	case ID_STATUS_EMOJI_FLD:
		app.sr.emoji_text = sr_copy_into(app.sr.emoji_buf[:], new_text)
		return true
	case ID_STATUS_TEXT_FLD:
		app.sr.status_text = sr_copy_into(app.sr.status_buf[:], new_text)
		return true
	case ID_REM_TEXT_FLD:
		app.sr.rem_text = sr_copy_into(app.sr.rem_text_buf[:], new_text)
		return true
	}
	return false
}

build_status_panel :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, h: f32) {
	_ = h
	t := app.theme
	pad: f32 = 14
	iw := w - pad * 2
	cpad: f32 = 12
	ciw := iw - cpad * 2
	cur_y := y + HEADER_H + 12

	sync.mutex_lock(&app.client_state.mu)
	cur_status_text := strings.clone(app.client_state.me.status_text, context.temp_allocator)
	dnd_until := app.client_state.dnd_until
	if dnd_until <= 0 && app.client_state.me.dnd_until > 0 {
		dnd_until = app.client_state.me.dnd_until
	}
	sync.mutex_unlock(&app.client_state.mu)

	now_ts := protocol.now_unix()

	// 0. Profile photo: Change photo… / Remove (avatars.odin).
	cur_y += build_photo_card(app, c, x + pad, cur_y, iw) + 12

	// 1. Quick Status Presets (text directly on .Button — never .Label over .Button).
	add_label(app, c, ID_STATUS_QUICK_HDR, "status.quick_hdr", "QUICK STATUS", {x + pad + 2, cur_y, iw - 4, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cur_y += 22

	for i in 0 ..< STATUS_PRESET_COUNT {
		p := STATUS_PRESETS[i]
		is_sel := cur_status_text != "" && strings.equal_fold(cur_status_text, p.text)
		add_button(app, c, ID_STATUS_PRESET_BASE + dagda.Object_Id(i), "status.preset", p.label, {x + pad, cur_y, iw, 32}, {
			fill          = is_sel ? t.accent_soft : t.bg_card,
			hover         = t.bg_hover,
			border        = is_sel ? t.accent : t.border,
			text          = is_sel ? t.text_primary : t.text_secondary,
			corner_radius = 8,
			font_size     = 13,
			align         = .Left,
			inset         = 12,
		})
		cur_y += 38
	}
	cur_y += 8

	// 2. Custom Status Form Card.
	custom_h: f32 = 144
	add_rect(app, c, ID_STATUS_CUSTOM_CARD, "status.custom_card", {x + pad, cur_y, iw, custom_h}, t.bg_card, t.border, 1, 9)
	fy := cur_y + 10
	add_label(app, c, ID_STATUS_CUSTOM_TITLE, "status.custom_title", "Custom Status", {x + pad + cpad, fy, ciw, 20}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
	})
	fy += 24

	emoji_w: f32 = 62
	text_x := x + pad + cpad + emoji_w + 8
	text_w := ciw - emoji_w - 8
	add_label(app, c, ID_STATUS_EMOJI_LBL, "status.emoji_label", "Emoji", {x + pad + cpad, fy, emoji_w, 16}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_STATUS_TEXT_LBL, "status.text_label", "What's your status?", {text_x, fy, text_w, 16}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += 19
	add_el(app, c, {info = {id = ID_STATUS_EMOJI_FLD, role = "status.emoji_input"}, kind = .Label, text = app.sr.emoji_text, bounds = {x + pad + cpad, fy, emoji_w, 34}})
	add_el(app, c, {info = {id = ID_STATUS_TEXT_FLD, role = "status.text_input"}, kind = .Label, text = app.sr.status_text, bounds = {text_x, fy, text_w, 34}})
	fy += 44

	clear_w: f32 = 96
	save_w := ciw - clear_w - 8
	add_button(app, c, ID_STATUS_SAVE_BTN, "status.save_btn", "Save Status", {x + pad + cpad, fy, save_w, 34}, {
		fill          = t.accent,
		hover         = t.accent_hover,
		border        = t.accent,
		text          = {255, 255, 255, 255},
		corner_radius = 7,
		font_size     = 13,
	})
	add_button(app, c, ID_STATUS_CLEAR_BTN, "status.clear_btn", "Clear Status", {x + pad + cpad + save_w + 8, fy, clear_w, 34}, {
		fill          = t.bg_surface,
		hover         = t.bg_hover,
		border        = t.border,
		text          = t.text_secondary,
		corner_radius = 7,
		font_size     = 12,
	})
	cur_y += custom_h + 12

	// 3. Do Not Disturb Card.
	dnd_h: f32 = 146
	dnd_lbl, dnd_active := format_dnd_status(app.sr.dnd_badge_buf[:], dnd_until, now_ts)
	dnd_rem := dnd_until - now_ts
	sel_30m := dnd_active && dnd_rem <= 35 * 60
	sel_1h := dnd_active && dnd_rem > 35 * 60 && dnd_rem <= 75 * 60
	sel_2h := dnd_active && dnd_rem > 75 * 60 && dnd_rem <= 150 * 60
	sel_tom := dnd_active && dnd_rem > 150 * 60

	add_rect(app, c, ID_STATUS_DND_CARD, "status.dnd_card", {x + pad, cur_y, iw, dnd_h}, t.bg_card, dnd_active ? t.accent : t.border, 1, 9)
	dy := cur_y + 10
	add_label(app, c, ID_STATUS_DND_TITLE, "status.dnd_title", "Do Not Disturb", {x + pad + cpad, dy, ciw, 20}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
	})
	dy += 22
	add_label(app, c, ID_STATUS_DND_BADGE, "status.dnd_badge", dnd_lbl, {x + pad + cpad, dy, ciw, 20}, {
		box = .None, color = dnd_active ? t.amber_star : t.online_green, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	dy += 28

	// Row 1: 30m | 1h | 2h
	w3 := math.floor((ciw - 12) / 3)
	w3_last := ciw - w3 * 2 - 12
	add_button(app, c, ID_STATUS_DND_30M, "status.dnd_30m", "30m", {x + pad + cpad, dy, w3, 32}, {
		fill          = sel_30m ? t.accent_soft : t.bg_surface,
		hover         = t.bg_hover,
		border        = sel_30m ? t.accent : t.border,
		text          = sel_30m ? t.text_primary : t.text_secondary,
		corner_radius = 7,
		font_size     = 12,
	})
	add_button(app, c, ID_STATUS_DND_1H, "status.dnd_1h", "1h", {x + pad + cpad + w3 + 6, dy, w3, 32}, {
		fill          = sel_1h ? t.accent_soft : t.bg_surface,
		hover         = t.bg_hover,
		border        = sel_1h ? t.accent : t.border,
		text          = sel_1h ? t.text_primary : t.text_secondary,
		corner_radius = 7,
		font_size     = 12,
	})
	add_button(app, c, ID_STATUS_DND_2H, "status.dnd_2h", "2h", {x + pad + cpad + (w3 + 6) * 2, dy, w3_last, 32}, {
		fill          = sel_2h ? t.accent_soft : t.bg_surface,
		hover         = t.bg_hover,
		border        = sel_2h ? t.accent : t.border,
		text          = sel_2h ? t.text_primary : t.text_secondary,
		corner_radius = 7,
		font_size     = 12,
	})
	dy += 40

	// Row 2: Until tomorrow | Turn Off
	off_w: f32 = 96
	tom_w := ciw - off_w - 8
	add_button(app, c, ID_STATUS_DND_TOMORROW, "status.dnd_tomorrow", "Until tomorrow", {x + pad + cpad, dy, tom_w, 32}, {
		fill          = sel_tom ? t.accent_soft : t.bg_surface,
		hover         = t.bg_hover,
		border        = sel_tom ? t.accent : t.border,
		text          = sel_tom ? t.text_primary : t.text_secondary,
		corner_radius = 7,
		font_size     = 12,
	})
	add_button(app, c, ID_STATUS_DND_OFF, "status.dnd_off", "Turn Off", {x + pad + cpad + tom_w + 8, dy, off_w, 32}, {
		fill          = !dnd_active ? t.bg_surface : t.bg_surface,
		hover         = t.bg_hover,
		border        = dnd_active ? t.danger : t.border,
		text          = dnd_active ? t.danger : t.text_muted,
		corner_radius = 7,
		font_size     = 12,
	})
	cur_y += dnd_h + 14

	// Preferences Modal: subtle Preferences trigger button at bottom of Status & DND panel
	prefs_lbl := "Preferences…  (⌘,)" when ODIN_OS == .Darwin else "Preferences…  (Ctrl+,)"
	add_button(app, c, ID_PREFS_STATUS_BTN, "status.preferences_btn", prefs_lbl, {x + pad, cur_y, iw, 34}, {
		fill          = t.bg_card,
		hover         = t.bg_hover,
		border        = t.border,
		text          = t.text_secondary,
		corner_radius = 8,
		font_size     = 13,
		align         = .Center,
	})
}

build_reminders_panel :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, h: f32) {
	t := app.theme
	pad: f32 = 14
	iw := w - pad * 2
	cpad: f32 = 12
	ciw := iw - cpad * 2
	cur_y := y + HEADER_H + 12

	// 1. Create Reminder Form Card.
	form_h: f32 = 194
	add_rect(app, c, ID_REM_FORM_CARD, "reminders.form_card", {x + pad, cur_y, iw, form_h}, t.bg_card, t.border, 1, 9)
	fy := cur_y + 10
	add_label(app, c, ID_REM_FORM_TITLE, "reminders.form_title", "New Reminder", {x + pad + cpad, fy, ciw, 20}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
	})
	fy += 23
	add_label(app, c, ID_REM_TEXT_LBL, "reminders.text_label", "Note", {x + pad + cpad, fy, ciw, 16}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += 18
	add_el(app, c, {info = {id = ID_REM_TEXT_FLD, role = "reminders.text_input"}, kind = .Label, text = app.sr.rem_text, bounds = {x + pad + cpad, fy, ciw, 34}})
	fy += 42

	add_label(app, c, ID_REM_WHEN_LBL, "reminders.when_label", "Remind me", {x + pad + cpad, fy, ciw, 16}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	fy += 19

	// 4 duration preset pills: 15m | 1h | 3h | Tomorrow
	pill_gap: f32 = 6
	tom_pill_w: f32 = 82
	small_w := math.floor((ciw - tom_pill_w - pill_gap * 3) / 3)
	px := x + pad + cpad

	Preset_Btn :: struct {
		id:     dagda.Object_Id,
		role:   string,
		label:  string,
		preset: Reminder_Preset,
		width:  f32,
	}
	pills := [4]Preset_Btn{
		{ID_REM_PRESET_15M,      "reminders.preset_15m",      "15m",      .Min_15,   small_w},
		{ID_REM_PRESET_1H,       "reminders.preset_1h",       "1h",       .Hour_1,   small_w},
		{ID_REM_PRESET_3H,       "reminders.preset_3h",       "3h",       .Hour_3,   ciw - small_w * 2 - tom_pill_w - pill_gap * 3},
		{ID_REM_PRESET_TOMORROW, "reminders.preset_tomorrow", "Tomorrow", .Tomorrow, tom_pill_w},
	}
	for pb in pills {
		sel := app.sr.rem_preset == pb.preset
		add_button(app, c, pb.id, pb.role, pb.label, {px, fy, pb.width, 28}, {
			fill          = sel ? t.accent_soft : t.bg_surface,
			hover         = t.bg_hover,
			border        = sel ? t.accent : t.border,
			text          = sel ? t.text_primary : t.text_secondary,
			corner_radius = 6,
			font_size     = 11,
		})
		px += pb.width + pill_gap
	}
	fy += 36

	add_button(app, c, ID_REM_CREATE_BTN, "reminders.create_btn", "Set Reminder", {x + pad + cpad, fy, ciw, 34}, {
		fill          = t.accent,
		hover         = t.accent_hover,
		border        = t.accent,
		text          = {255, 255, 255, 255},
		corner_radius = 7,
		font_size     = 13,
	})
	cur_y += form_h + 14

	// 2. Active / Upcoming Reminders List.
	sync.mutex_lock(&app.client_state.mu)
	rems := make([dynamic]protocol.Reminder, 0, len(app.client_state.reminders), context.temp_allocator)
	for r in app.client_state.reminders {
		if r.delivered_at == 0 {
			append(&rems, r)
		}
	}
	ch_names := make(map[string]string, len(app.client_state.channels), context.temp_allocator)
	for ch in app.client_state.channels {
		ch_names[ch.id] = strings.clone(ch.name, context.temp_allocator)
	}
	sync.mutex_unlock(&app.client_state.mu)

	slice.sort_by(rems[:], proc(a, b: protocol.Reminder) -> bool {
		return a.remind_at < b.remind_at
	})

	hdr_s := fmt.bprintf(app.sr.rem_hdr_buf[:], "UPCOMING REMINDERS (%d)", len(rems))
	add_label(app, c, ID_REM_LIST_HDR, "reminders.list_hdr", hdr_s, {x + pad + 2, cur_y, iw - 4, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cur_y += 24

	app.sr.rem_row_count = 0
	if len(rems) == 0 {
		add_label(app, c, ID_REM_EMPTY_LBL, "reminders.empty", "No upcoming reminders yet.", {x + pad + 2, cur_y, iw - 4, 22}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		return
	}

	now_ts := protocol.now_unix()
	max_bottom := y + h - 12
	for rem in rems {
		row_h: f32 = 58
		if app.sr.rem_row_count >= MAX_VISIBLE_REMINDERS || cur_y + row_h > max_bottom {
			break
		}
		idx := app.sr.rem_row_count
		id_n := min(len(rem.id), len(app.sr.rem_row_ids[idx]))
		copy(app.sr.rem_row_ids[idx][:id_n], rem.id[:id_n])
		app.sr.rem_row_id_len[idx] = id_n
		app.sr.rem_row_count += 1

		add_rect(app, c, ID_REM_CARD_BASE + dagda.Object_Id(idx), "reminders.card", {x + pad, cur_y, iw, row_h}, t.bg_card, t.border, 1, 8)

		btn_w: f32 = 64
		btn_x := x + pad + iw - btn_w - 10
		add_button(app, c, ID_REM_DISMISS_BASE + dagda.Object_Id(idx), "reminders.dismiss", "Dismiss", {btn_x, cur_y + 16, btn_w, 26}, {
			fill          = t.bg_surface,
			hover         = t.bg_hover,
			border        = t.border,
			text          = t.text_secondary,
			corner_radius = 6,
			font_size     = 11,
		})

		tx := x + pad + 12
		tw := max(btn_x - tx - 8, 80)
		max_chars := max(int(tw / 7), 16)
		note_s := fmt.bprintf(app.sr.rem_text_bufs[idx][:], "%s", truncate_preview(rem.text, max_chars))

		due_tmp: [48]u8
		due_s := format_reminder_due(due_tmp[:], rem.remind_at, now_ts)
		meta_s: string
		if cname, has_c := ch_names[rem.channel_id]; has_c && cname != "" {
			meta_raw := fmt.tprintf("%s · #%s", due_s, cname)
			meta_s = fmt.bprintf(app.sr.rem_meta_bufs[idx][:], "%s", truncate_preview(meta_raw, max_chars + 6))
		} else {
			meta_s = fmt.bprintf(app.sr.rem_meta_bufs[idx][:], "%s", due_s)
		}

		add_label(app, c, ID_REM_TEXT_BASE + dagda.Object_Id(idx), "reminders.item_text", note_s, {tx, cur_y + 9, tw, 20}, {
			box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
		})
		add_label(app, c, ID_REM_META_BASE + dagda.Object_Id(idx), "reminders.item_meta", meta_s, {tx, cur_y + 30, tw, 18}, {
			box = .None, color = t.accent_hover, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cur_y += row_h + 8
	}
}
