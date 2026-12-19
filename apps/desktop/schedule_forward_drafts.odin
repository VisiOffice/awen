package main

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

// ============================================================================
// #34 Search Filter Chips, Scheduled Messages, Forward Message,
//     Copy Message Link, and Persisted Unsent Drafts
// ============================================================================

@(private = "file")
sfd_copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	copy(dst[:n], src[:n])
	return string(dst[:n])
}

@(private = "file")
clone_scheduled_message :: proc(sm: protocol.Scheduled_Message, allocator := context.allocator) -> protocol.Scheduled_Message {
	out := sm
	if sm.id != ""             { out.id = strings.clone(sm.id, allocator) }
	if sm.workspace_id != ""   { out.workspace_id = strings.clone(sm.workspace_id, allocator) }
	if sm.channel_id != ""     { out.channel_id = strings.clone(sm.channel_id, allocator) }
	if sm.thread_root_id != "" { out.thread_root_id = strings.clone(sm.thread_root_id, allocator) }
	if sm.author_id != ""      { out.author_id = strings.clone(sm.author_id, allocator) }
	if sm.body != ""           { out.body = strings.clone(sm.body, allocator) }
	return out
}

@(private = "file")
free_scheduled_message :: proc(sm: protocol.Scheduled_Message) {
	if sm.id != ""             { delete(sm.id) }
	if sm.workspace_id != ""   { delete(sm.workspace_id) }
	if sm.channel_id != ""     { delete(sm.channel_id) }
	if sm.thread_root_id != "" { delete(sm.thread_root_id) }
	if sm.author_id != ""      { delete(sm.author_id) }
	if sm.body != ""           { delete(sm.body) }
}

init_schedule_forward_drafts :: proc(app: ^Desktop_App) {
	app.scheduled_messages = make([dynamic]protocol.Scheduled_Message)
	app.drafts_by_channel = make(map[string]string)
	app.drafts_by_thread = make(map[string]string)
	app.sched_preset = .In_30m
	app.sched_mins_text = sfd_copy_into(app.sched_mins_buf[:], "30")
	when ODIN_TEST {
		app.drafts_persist_disabled = true
	}
}

destroy_schedule_forward_drafts :: proc(app: ^Desktop_App) {
	sync.mutex_lock(&app.scheduled_mu)
	for sm in app.scheduled_messages {
		free_scheduled_message(sm)
	}
	delete(app.scheduled_messages)
	sync.mutex_unlock(&app.scheduled_mu)

	for k, v in app.drafts_by_channel {
		delete(k)
		delete(v)
	}
	delete(app.drafts_by_channel)

	for k, v in app.drafts_by_thread {
		delete(k)
		delete(v)
	}
	delete(app.drafts_by_thread)
}

// ----------------------------------------------------------------------------
// 1. Search Filter Chips (in Right_Panel_Mode.Search)
// ----------------------------------------------------------------------------

@(private = "file")
canonical_filter_token :: proc(tok: string, allocator := context.temp_allocator) -> string {
	low := strings.to_lower(strings.trim_space(tok), context.temp_allocator)
	colon := strings.index_byte(low, ':')
	if colon <= 0 {
		return strings.clone(low, allocator)
	}
	key := low[:colon]
	val := low[colon + 1:]
	if key == "in" {
		val = strings.trim_prefix(val, "#")
		return fmt.aprintf("in:%s", val, allocator = allocator)
	}
	if key == "from" {
		val = strings.trim_prefix(val, "@")
		return fmt.aprintf("from:%s", val, allocator = allocator)
	}
	if key == "has" && val == "attachment" {
		return strings.clone("has:file", allocator)
	}
	return strings.clone(low, allocator)
}

search_query_has_filter_token :: proc(raw_query, token: string) -> bool {
	target := canonical_filter_token(token, context.temp_allocator)
	if target == "" {
		return false
	}
	fields := strings.fields(strings.trim_space(raw_query), context.temp_allocator)
	for f in fields {
		if canonical_filter_token(f, context.temp_allocator) == target {
			return true
		}
	}
	return false
}

// Toggles a Slack-style filter token (e.g. `in:#general`, `from:@alice`, `has:file`, `has:link`)
// inside a search query string: removes it if already present, appends it otherwise.
toggle_search_filter_token :: proc(raw_query, token: string, allocator := context.temp_allocator) -> string {
	clean_tok := strings.trim_space(token)
	if clean_tok == "" {
		return strings.clone(strings.trim_space(raw_query), allocator)
	}
	target := canonical_filter_token(clean_tok, context.temp_allocator)
	fields := strings.fields(strings.trim_space(raw_query), context.temp_allocator)
	out := make([dynamic]string, 0, len(fields) + 1, context.temp_allocator)
	found := false
	for f in fields {
		if canonical_filter_token(f, context.temp_allocator) == target {
			found = true
			continue
		}
		append(&out, f)
	}
	if !found {
		append(&out, clean_tok)
	}
	if len(out) == 0 {
		return ""
	}
	return strings.join(out[:], " ", allocator)
}

@(private = "file")
active_search_channel_token :: proc(app: ^Desktop_App, allocator := context.temp_allocator) -> (token: string, label: string) {
	ch_name := "general"
	sync.mutex_lock(&app.client_state.mu)
	cid := app.client_state.active_channel_id
	for ch in app.client_state.channels {
		if ch.id == cid {
			ch_name = strings.clone(ch.name, context.temp_allocator)
			break
		}
	}
	sync.mutex_unlock(&app.client_state.mu)
	if ch_name == "" {
		ch_name = "general"
	}
	token = fmt.aprintf("in:#%s", ch_name, allocator = allocator)
	short_ch := truncate_preview(ch_name, 12, context.temp_allocator)
	label = fmt.aprintf("in:#%s", short_ch, allocator = allocator)
	return token, label
}

@(private = "file")
active_search_me_token :: proc(app: ^Desktop_App, allocator := context.temp_allocator) -> string {
	handle := ""
	sync.mutex_lock(&app.client_state.mu)
	if app.client_state.has_me && app.client_state.me.handle != "" {
		handle = strings.clone(app.client_state.me.handle, context.temp_allocator)
	}
	sync.mutex_unlock(&app.client_state.mu)
	if handle == "" {
		return strings.clone("from:@me", allocator)
	}
	return fmt.aprintf("from:@%s", handle, allocator = allocator)
}

build_search_filter_chips :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, start_y, w: f32) -> f32 {
	t := app.theme
	in_tok, in_lbl_tmp := active_search_channel_token(app, context.temp_allocator)
	in_lbl := fmt.bprintf(app.search_chip_in_buf[:], "%s", in_lbl_tmp)
	me_tok := active_search_me_token(app, context.temp_allocator)

	Chip_Def :: struct {
		id:       dagda.Object_Id,
		role:     string,
		label:    string,
		active:   bool,
		is_clear: bool,
	}

	chips := [5]Chip_Def{
		{ID_SEARCH_CHIP_IN, "search.chip_in", in_lbl, search_query_has_filter_token(app.search_text, in_tok), false},
		{ID_SEARCH_CHIP_FROM, "search.chip_from", "from:@me", search_query_has_filter_token(app.search_text, me_tok), false},
		{ID_SEARCH_CHIP_FILE, "search.chip_file", "has:file", search_query_has_filter_token(app.search_text, "has:file"), false},
		{ID_SEARCH_CHIP_LINK, "search.chip_link", "has:link", search_query_has_filter_token(app.search_text, "has:link"), false},
		{ID_SEARCH_CHIP_CLEAR, "search.chip_clear", "Clear", false, true},
	}

	pad: f32 = 14
	gap: f32 = 6
	chip_h: f32 = 24
	max_x := x + w - pad
	cx := x + pad
	cy := start_y

	for chip in chips {
		cw := max(math.ceil(sdlhost.measure_text(chip.label, 11).width) + 16, 46)
		cw = min(cw, w - pad * 2)
		if cx + cw > max_x && cx > x + pad {
			cx = x + pad
			cy += chip_h + 6
		}
		style: dagda.Button_Style
		if chip.active {
			style = {
				fill          = t.accent_soft,
				hover         = t.bg_active,
				border        = t.accent,
				text          = t.accent_hover,
				corner_radius = 12,
				font_size     = 11,
			}
		} else if chip.is_clear {
			style = {
				fill          = t.bg_sidebar,
				hover         = t.bg_hover,
				border        = t.border,
				text          = t.text_muted,
				corner_radius = 12,
				font_size     = 11,
			}
		} else {
			style = {
				fill          = t.bg_surface,
				hover         = t.bg_hover,
				border        = t.border,
				text          = t.text_secondary,
				corner_radius = 12,
				font_size     = 11,
			}
		}
		add_button(app, c, chip.id, chip.role, chip.label, {cx, cy, cw, chip_h}, style)
		cx += cw + gap
	}

	return cy + chip_h + 12
}

handle_search_chip_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	tok := ""
	switch id {
	case ID_SEARCH_CHIP_IN:
		tok, _ = active_search_channel_token(app, context.temp_allocator)
	case ID_SEARCH_CHIP_FROM:
		tok = active_search_me_token(app, context.temp_allocator)
	case ID_SEARCH_CHIP_FILE:
		tok = "has:file"
	case ID_SEARCH_CHIP_LINK:
		tok = "has:link"
	case ID_SEARCH_CHIP_CLEAR:
		app.search_text = sfd_copy_into(app.search_buf[:], "")
		sync.mutex_lock(&app.search_mu)
		clear(&app.search_hits)
		sync.mutex_unlock(&app.search_mu)
		set_status_banner(app, "")
		return true
	case:
		return false
	}

	next_q := toggle_search_filter_token(app.search_text, tok, context.temp_allocator)
	app.search_text = sfd_copy_into(app.search_buf[:], next_q)
	if len(strings.trim_space(app.search_text)) > 0 {
		enqueue_job(app, {kind = .Run_Search, str1 = app.search_text})
	} else {
		sync.mutex_lock(&app.search_mu)
		clear(&app.search_hits)
		sync.mutex_unlock(&app.search_mu)
		set_status_banner(app, "")
	}
	return true
}

// ----------------------------------------------------------------------------
// 2. Scheduled Messages (Right_Panel_Mode.Scheduled)
// ----------------------------------------------------------------------------

// Computes Unix timestamp for 09:00 UTC on the next calendar day after now_ts.
compute_tomorrow_9am_unix :: proc(now_ts: i64) -> i64 {
	if now_ts <= 0 {
		return 9 * 3600
	}
	day_start := (now_ts / 86400) * 86400
	return day_start + 86400 + 9 * 3600
}

compute_scheduled_send_at :: proc(preset: Schedule_Preset, custom_mins_text: string, now_ts: i64) -> (send_at: i64, err: string) {
	switch preset {
	case .In_30m:
		return now_ts + 30 * 60, ""
	case .In_2h:
		return now_ts + 2 * 3600, ""
	case .Tomorrow_9am:
		return compute_tomorrow_9am_unix(now_ts), ""
	case .Custom_Minutes:
		trimmed := strings.trim_space(custom_mins_text)
		mins, ok := strconv.parse_i64(trimmed)
		if !ok || mins < 1 {
			return 0, "Enter a positive number of minutes (e.g. 45)"
		}
		if mins > 43200 {
			return 0, "Schedule time cannot exceed 30 days (43200 min)"
		}
		return now_ts + mins * 60, ""
	}
	return now_ts + 30 * 60, ""
}

format_scheduled_time :: proc(buf: []u8, ts: i64) -> string {
	if ts <= 0 {
		return ""
	}
	MONTHS := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	t := time.unix(ts, 0)
	_, mon, day := time.date(t)
	h, m, _ := time.clock_from_time(t)
	m_idx := int(mon) - 1
	m_str := MONTHS[m_idx] if (m_idx >= 0 && m_idx < 12) else "???"
	return fmt.bprintf(buf, "%s %d %02d:%02d", m_str, day, h, m)
}

open_scheduled_panel :: proc(app: ^Desktop_App) {
	app.ws_picker_open = false
	app.emoji_picker_open = false
	app.emoji_picker_msg_id = ""
	app.right_panel = .Scheduled
	if app.editing_msg_id == "" && len(strings.trim_space(app.composer_text)) > 0 {
		app.sched_body_text = sfd_copy_into(app.sched_body_buf[:], strings.trim_space(app.composer_text))
	}
	if len(strings.trim_space(app.sched_mins_text)) == 0 {
		app.sched_mins_text = sfd_copy_into(app.sched_mins_buf[:], "30")
	}
	enqueue_job(app, {kind = .Load_Scheduled_List})
}

submit_schedule_message :: proc(app: ^Desktop_App) -> bool {
	body := strings.trim_space(app.sched_body_text)
	if body == "" {
		set_status_banner(app, "Enter a message to schedule")
		return true
	}
	cid := ""
	sync.mutex_lock(&app.client_state.mu)
	cid = strings.clone(app.client_state.active_channel_id, context.temp_allocator)
	sync.mutex_unlock(&app.client_state.mu)
	if cid == "" {
		set_status_banner(app, "Select a channel first")
		return true
	}
	now_ts := protocol.now_unix()
	send_at, perr := compute_scheduled_send_at(app.sched_preset, app.sched_mins_text, now_ts)
	if perr != "" {
		set_status_banner(app, "%s", perr)
		return true
	}
	sync.mutex_lock(&app.job_mu)
	app.sched_submitting = true
	sync.mutex_unlock(&app.job_mu)

	// If scheduled text came from composer, clear composer & channel draft cleanly.
	if app.editing_msg_id == "" && strings.trim_space(app.composer_text) == body {
		app.composer_text = sfd_copy_into(app.composer_buf[:], "")
		app.composer_caret = 0
		app.composer_anchor = app.composer_caret
		app.composer_dismiss = -1
		set_channel_draft(app, cid, "")
	}
	app.sched_body_text = sfd_copy_into(app.sched_body_buf[:], "")
	enqueue_job(app, {kind = .Schedule_Message, str1 = cid, str2 = body, num = send_at})
	return true
}

build_scheduled_panel :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, h: f32) {
	t := app.theme
	pad: f32 = 14
	iw := w - pad * 2
	cpad: f32 = 12
	ciw := iw - cpad * 2
	cur_y := y + HEADER_H + 12

	// Snapshot active channel label and channel-name lookup map.
	ch_names := make(map[string]string, 16, context.temp_allocator)
	active_lbl := "#general"
	sync.mutex_lock(&app.client_state.mu)
	active_cid := app.client_state.active_channel_id
	for ch in app.client_state.channels {
		is_dm := ch.kind == "dm" || ch.kind == "group_dm"
		lbl := strings.clone(ch.name, context.temp_allocator) if is_dm else fmt.tprintf("#%s", ch.name)
		ch_names[ch.id] = lbl
		if ch.id == active_cid {
			active_lbl = lbl
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	sync.mutex_lock(&app.job_mu)
	submitting := app.sched_submitting
	sync.mutex_unlock(&app.job_mu)

	// 1. Schedule Current Message card.
	form_h: f32 = 248
	add_rect(app, c, ID_SCHED_FORM_CARD, "scheduled.form_card", {x + pad, cur_y, iw, form_h}, t.bg_card, t.border, 1, 9)
	add_label(app, c, ID_SCHED_FORM_TITLE, "scheduled.form_title", "Schedule Current Message", {x + pad + cpad, cur_y + 10, ciw, 20}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
	})
	tgt_s := fmt.bprintf(app.sched_target_buf[:], "Destination: %s", active_lbl)
	add_label(app, c, ID_SCHED_TARGET_LBL, "scheduled.target", tgt_s, {x + pad + cpad, cur_y + 30, ciw, 16}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_SCHED_BODY_LBL, "scheduled.body_label", "Message", {x + pad + cpad, cur_y + 52, ciw, 16}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	add_el(app, c, {info = {id = ID_SCHED_BODY_FLD, role = "scheduled.body_input"}, kind = .Label, text = app.sched_body_text, bounds = {x + pad + cpad, cur_y + 70, ciw, 36}})

	add_label(app, c, ID_SCHED_WHEN_LBL, "scheduled.when_label", "Send time", {x + pad + cpad, cur_y + 112, ciw, 16}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})

	// 3 quick time preset buttons.
	p_gap: f32 = 6
	p_w := math.floor((ciw - p_gap * 2) / 3)
	p_y := cur_y + 130
	Preset_Btn :: struct {
		id:     dagda.Object_Id,
		role:   string,
		label:  string,
		preset: Schedule_Preset,
	}
	presets := [3]Preset_Btn{
		{ID_SCHED_PRESET_30M, "scheduled.preset_30m", "In 30m", .In_30m},
		{ID_SCHED_PRESET_2H, "scheduled.preset_2h", "In 2h", .In_2h},
		{ID_SCHED_PRESET_TOM9, "scheduled.preset_tom9", "Tom 9am", .Tomorrow_9am},
	}
	for pb, pi in presets {
		px := x + pad + cpad + f32(pi) * (p_w + p_gap)
		bw := p_w if pi < 2 else (ciw - 2 * (p_w + p_gap))
		is_sel := app.sched_preset == pb.preset
		add_button(app, c, pb.id, pb.role, pb.label, {px, p_y, bw, 28}, {
			fill          = is_sel ? t.accent_soft : t.bg_surface,
			hover         = t.bg_hover,
			border        = is_sel ? t.accent : t.border,
			text          = is_sel ? t.accent_hover : t.text_secondary,
			corner_radius = 6,
			font_size     = 11,
		})
	}

	// Custom minutes row.
	mins_y := cur_y + 166
	add_label(app, c, ID_SCHED_MINS_LBL, "scheduled.mins_label", "Custom minutes", {x + pad + cpad, mins_y + 6, ciw - 86, 20}, {
		box = .None, color = app.sched_preset == .Custom_Minutes ? t.accent_hover : t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	add_el(app, c, {info = {id = ID_SCHED_MINS_FLD, role = "scheduled.mins_input"}, kind = .Label, text = app.sched_mins_text, bounds = {x + pad + cpad + ciw - 80, mins_y, 80, 32}})

	// Primary Schedule Send CTA.
	add_button(app, c, ID_SCHED_SUBMIT_BTN, "scheduled.submit", submitting ? "Scheduling…" : "Schedule Send", {x + pad + cpad, cur_y + 206, ciw, 32}, {
		fill          = t.accent,
		hover         = t.accent_hover,
		border        = t.accent,
		text          = {255, 255, 255, 255},
		corner_radius = 7,
		font_size     = 13,
	})
	cur_y += form_h + 14

	// 2. Pending Scheduled Messages list.
	sync.mutex_lock(&app.scheduled_mu)
	defer sync.mutex_unlock(&app.scheduled_mu)

	app.sched_item_count = 0
	hdr_s := fmt.bprintf(app.sched_list_hdr_buf[:], "PENDING SCHEDULED (%d)", len(app.scheduled_messages))
	add_label(app, c, ID_SCHED_LIST_HDR, "scheduled.list_hdr", hdr_s, {x + pad + 2, cur_y, iw - 4, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cur_y += 24

	if len(app.scheduled_messages) == 0 {
		add_label(app, c, ID_SCHED_EMPTY_LBL, "scheduled.empty", "No pending scheduled messages.", {x + pad + 2, cur_y, iw - 4, 22}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		return
	}

	max_bottom := y + h - 12
	for sm in app.scheduled_messages {
		if app.sched_item_count >= MAX_SCHEDULED_ITEMS || cur_y + 62 > max_bottom {
			break
		}
		idx := app.sched_item_count
		app.sched_item_ids[idx] = sm.id
		app.sched_item_count += 1

		row_h: f32 = 62
		add_rect(app, c, ID_SCHED_ITEM_CARD_BASE + dagda.Object_Id(idx), "scheduled.item_card", {x + pad, cur_y, iw, row_h}, t.bg_card, t.border, 1, 8)

		cancel_w: f32 = 56
		cancel_x := x + pad + iw - cancel_w - 10
		add_button(app, c, ID_SCHED_ITEM_CANCEL_BASE + dagda.Object_Id(idx), "scheduled.cancel", "Cancel", {cancel_x, cur_y + 18, cancel_w, 26}, {
			fill          = t.bg_surface,
			hover         = t.bg_hover,
			border        = t.danger,
			text          = t.danger,
			corner_radius = 6,
			font_size     = 11,
		})

		text_w := max(cancel_x - (x + pad + 12) - 8, 90)
		ch_lbl := ch_names[sm.channel_id]
		if ch_lbl == "" {
			ch_lbl = "#channel"
		}
		ts_buf: [32]u8
		ts_str := format_scheduled_time(ts_buf[:], sm.send_at)
		meta_s := fmt.bprintf(app.sched_item_meta_bufs[idx][:], "%s · %s", ch_lbl, ts_str)
		body_s := fmt.bprintf(app.sched_item_body_bufs[idx][:], "%s", truncate_preview(strip_markdown_for_measure(sm.body), 34))

		add_label(app, c, ID_SCHED_ITEM_META_BASE + dagda.Object_Id(idx), "scheduled.item_meta", meta_s, {x + pad + 12, cur_y + 8, text_w, 18}, {
			box = .None, color = t.accent_hover, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		add_label(app, c, ID_SCHED_ITEM_BODY_BASE + dagda.Object_Id(idx), "scheduled.item_body", body_s, {x + pad + 12, cur_y + 30, text_w, 22}, {
			box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		cur_y += row_h + 8
	}
}

handle_scheduled_panel_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	switch id {
	case ID_COMPOSER_SCHEDULE, ID_COMPOSER_SCHED_ICON:
		if app.right_panel == .Scheduled {
			app.right_panel = .None
		} else {
			open_scheduled_panel(app)
		}
		return true
	case ID_SCHED_PRESET_30M:
		app.sched_preset = .In_30m
		return true
	case ID_SCHED_PRESET_2H:
		app.sched_preset = .In_2h
		return true
	case ID_SCHED_PRESET_TOM9:
		app.sched_preset = .Tomorrow_9am
		return true
	case ID_SCHED_SUBMIT_BTN:
		return submit_schedule_message(app)
	}

	if id >= ID_SCHED_ITEM_CANCEL_BASE && id < ID_SCHED_ITEM_CANCEL_BASE + dagda.Object_Id(app.sched_item_count) {
		idx := int(id - ID_SCHED_ITEM_CANCEL_BASE)
		sid := strings.clone(app.sched_item_ids[idx], context.temp_allocator)
		if sid != "" {
			// Optimistically remove from list so UI responds instantaneously.
			sync.mutex_lock(&app.scheduled_mu)
			for sm, si in app.scheduled_messages {
				if sm.id == sid {
					free_scheduled_message(sm)
					ordered_remove(&app.scheduled_messages, si)
					break
				}
			}
			sync.mutex_unlock(&app.scheduled_mu)
			enqueue_job(app, {kind = .Cancel_Scheduled_Message, str1 = sid})
			return true
		}
	}
	return false
}

worker_load_scheduled_list :: proc(app: ^Desktop_App) {
	items, err := client.api_list_scheduled_messages(&app.api, context.temp_allocator)
	if err != "" {
		set_status_banner(app, "Failed to load scheduled messages: %s", err)
	} else {
		sync.mutex_lock(&app.scheduled_mu)
		for old in app.scheduled_messages {
			free_scheduled_message(old)
		}
		clear(&app.scheduled_messages)
		for sm in items {
			append(&app.scheduled_messages, clone_scheduled_message(sm))
		}
		slice.sort_by(app.scheduled_messages[:], proc(a, b: protocol.Scheduled_Message) -> bool {
			return a.send_at < b.send_at
		})
		sync.mutex_unlock(&app.scheduled_mu)
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_schedule_message :: proc(app: ^Desktop_App, channel_id, body: string, send_at: i64) {
	sm, err := client.api_schedule_message(&app.api, channel_id, body, send_at, "", context.temp_allocator)
	sync.mutex_lock(&app.job_mu)
	app.sched_submitting = false
	sync.mutex_unlock(&app.job_mu)
	if err != "" {
		set_status_banner(app, "Schedule failed: %s", err)
	} else {
		sync.mutex_lock(&app.scheduled_mu)
		append(&app.scheduled_messages, clone_scheduled_message(sm))
		slice.sort_by(app.scheduled_messages[:], proc(a, b: protocol.Scheduled_Message) -> bool {
			return a.send_at < b.send_at
		})
		sync.mutex_unlock(&app.scheduled_mu)
		ts_buf: [32]u8
		set_status_banner(app, "Scheduled message for %s", format_scheduled_time(ts_buf[:], sm.send_at))
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

worker_cancel_scheduled_message :: proc(app: ^Desktop_App, scheduled_id: string) {
	err := client.api_cancel_scheduled_message(&app.api, scheduled_id)
	if err != "" {
		set_status_banner(app, "Cancel scheduled failed: %s", err)
		worker_load_scheduled_list(app)
		return
	}
	sync.mutex_lock(&app.scheduled_mu)
	for sm, i in app.scheduled_messages {
		if sm.id == scheduled_id {
			free_scheduled_message(sm)
			ordered_remove(&app.scheduled_messages, i)
			break
		}
	}
	sync.mutex_unlock(&app.scheduled_mu)
	set_status_banner(app, "Scheduled message canceled")
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

// ----------------------------------------------------------------------------
// 3. Forward Message, Copy Message Link & Action Bar Sizing
// ----------------------------------------------------------------------------

// Computes reserved right-hand width on message rows so author names & timestamps
// never overlap action buttons (Edit, Del, Thread, Pin, Save, Fwd, Link, React)
// at both 1280x820 and 960x640 (including with right panel open).
message_actions_reserve :: proc(row_w: f32, is_own: bool) -> f32 {
	if row_w < 500 {
		return is_own ? f32(246) : f32(194)
	}
	return is_own ? f32(324) : f32(256)
}

build_message_link_url :: proc(
	server_url, workspace_slug, channel_id, msg_id: string,
	allocator := context.temp_allocator,
) -> string {
	base := strings.trim_right(strings.trim_space(server_url), "/")
	if base == "" {
		base = "https://chat.visioffice.app"
	}
	slug := strings.trim_space(workspace_slug)
	if slug == "" {
		slug = "workspace"
	}
	return fmt.aprintf("%s/%s/channels/%s/messages/%s", base, slug, channel_id, msg_id, allocator = allocator)
}

copy_message_link :: proc(app: ^Desktop_App, channel_id, msg_id: string) -> bool {
	if channel_id == "" || msg_id == "" {
		return false
	}
	ws_slug := ""
	sync.mutex_lock(&app.client_state.mu)
	ws_id := app.client_state.active_workspace_id
	for w in app.client_state.workspaces {
		if w.id == ws_id {
			ws_slug = strings.clone(w.slug != "" ? w.slug : w.id, context.temp_allocator)
			break
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	srv := app.api.base_url if app.api.base_url != "" else app.server_url
	url := build_message_link_url(srv, ws_slug, channel_id, msg_id, context.temp_allocator)
	if set_clipboard_text(url) {
		set_status_banner(app, "Message link copied to clipboard")
		return true
	}
	set_status_banner(app, "Failed to copy message link")
	return false
}

// Formats a forwarded message quote matching apps/web/src/components/ForwardMessageModal.tsx.
build_forwarded_message_body :: proc(
	author_name, source_ch_label, orig_body, att_summary, note: string,
	allocator := context.temp_allocator,
) -> string {
	b := strings.builder_make(0, len(orig_body) + len(note) + 64, allocator)
	clean_note := strings.trim_space(note)
	if clean_note != "" {
		strings.write_string(&b, clean_note)
		strings.write_string(&b, "\n\n")
	}
	auth := strings.trim_space(author_name)
	if auth == "" {
		auth = "Member"
	}
	src := strings.trim_space(source_ch_label)
	if src == "" {
		src = "a channel"
	}
	fmt.sbprintf(&b, "> **%s** · %s", auth, src)

	clean_body := strings.trim_space(orig_body)
	if clean_body != "" {
		lines := strings.split_lines(clean_body, context.temp_allocator)
		for line in lines {
			strings.write_byte(&b, '\n')
			if len(line) > 0 {
				strings.write_string(&b, "> ")
				strings.write_string(&b, line)
			} else {
				strings.write_byte(&b, '>')
			}
		}
	}
	clean_att := strings.trim_space(att_summary)
	if clean_att != "" {
		fmt.sbprintf(&b, "\n> 📎 %s", clean_att)
	}
	return strings.to_string(b)
}

open_forward_panel :: proc(app: ^Desktop_App, channel_id, msg_id: string) -> bool {
	if channel_id == "" || msg_id == "" {
		return false
	}
	found := false
	author_name := ""
	src_label := "#channel"
	body := ""
	att_summary := ""

	sync.mutex_lock(&app.client_state.mu)
	for ch in app.client_state.channels {
		if ch.id == channel_id {
			is_dm := ch.kind == "dm" || ch.kind == "group_dm"
			src_label = strings.clone(ch.name, context.temp_allocator) if is_dm else fmt.tprintf("#%s", ch.name)
			break
		}
	}
	if msgs, ok := app.client_state.messages_by_channel[channel_id]; ok {
		for m in msgs {
			if m.id == msg_id && m.deleted_at == 0 {
				found = true
				body = strings.clone(m.body, context.temp_allocator)
				author_name = strings.clone(m.author_id, context.temp_allocator)
				for a in app.client_state.actors {
					if a.id == m.author_id {
						an := a.display_name if a.display_name != "" else a.handle
						author_name = strings.clone(an, context.temp_allocator)
						break
					}
				}
				if len(m.attachments) > 0 {
					names := make([dynamic]string, 0, len(m.attachments), context.temp_allocator)
					for att in m.attachments {
						if att.filename != "" {
							append(&names, att.filename)
						}
					}
					if len(names) > 0 {
						att_summary = strings.join(names[:], ", ", context.temp_allocator)
					}
				}
				break
			}
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	if !found {
		return false
	}
	app.ws_picker_open = false
	app.emoji_picker_open = false
	app.emoji_picker_msg_id = ""
	app.fwd_msg_id = sfd_copy_into(app.fwd_msg_id_buf[:], msg_id)
	app.fwd_source_ch_id = sfd_copy_into(app.fwd_source_ch_id_buf[:], channel_id)
	app.fwd_source_ch_label = sfd_copy_into(app.fwd_source_ch_label_buf[:], src_label)
	app.fwd_author_name = sfd_copy_into(app.fwd_author_name_buf[:], author_name)
	app.fwd_body = sfd_copy_into(app.fwd_body_buf[:], body)
	app.fwd_att_summary = sfd_copy_into(app.fwd_att_summary_buf[:], att_summary)
	app.fwd_note_text = sfd_copy_into(app.fwd_note_buf[:], "")
	app.right_panel = .Forward
	return true
}

build_forward_panel :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, h: f32) {
	t := app.theme
	pad: f32 = 14
	iw := w - pad * 2
	cur_y := y + HEADER_H + 12

	// 1. Quoted preview card of the message being forwarded.
	preview_plain := strip_markdown_for_measure(app.fwd_body, context.temp_allocator)
	if app.fwd_att_summary != "" {
		if preview_plain != "" {
			preview_plain = fmt.tprintf("%s  📎 %s", preview_plain, app.fwd_att_summary)
		} else {
			preview_plain = fmt.tprintf("📎 %s", app.fwd_att_summary)
		}
	}
	trunc_prev := truncate_preview(preview_plain, 180, context.temp_allocator)
	pm := sdlhost.measure_text(trunc_prev, 12, max_width = iw - 28)
	plines := max(math.ceil(pm.height / 15.0), 1)
	pbody_h := clamp(max(math.ceil(pm.height) + 6, plines * 18 + 4), 22, 88)
	pcard_h := 28 + pbody_h + 10

	add_rect(app, c, ID_FWD_PREVIEW_CARD, "forward.preview_card", {x + pad, cur_y, iw, pcard_h}, t.bg_card, t.border, 1, 9)
	add_rect(app, c, ID_FWD_PREVIEW_BAR, "forward.preview_bar", {x + pad, cur_y + 6, 3, pcard_h - 12}, t.accent, radius = 2)
	meta_s := fmt.bprintf(app.fwd_preview_meta_buf[:], "%s · %s", app.fwd_author_name, app.fwd_source_ch_label)
	body_s := fmt.bprintf(app.fwd_preview_body_buf[:], "%s", trunc_prev)
	add_label(app, c, ID_FWD_PREVIEW_META, "forward.preview_meta", meta_s, {x + pad + 12, cur_y + 7, iw - 22, 18}, {
		box = .None, color = t.accent_hover, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_FWD_PREVIEW_BODY, "forward.preview_body", body_s, {x + pad - 4, cur_y + 15, iw + 8, pbody_h + 24}, {
		box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Top, inset = 0,
	}, rich = true)
	if c.wrap_n < MAX_WRAP {
		app.wrap_targets[c.wrap_n] = ID_FWD_PREVIEW_BODY
		c.wrap_n += 1
	}
	cur_y += pcard_h + 12

	// 2. Optional note input.
	add_label(app, c, ID_FWD_NOTE_LBL, "forward.note_label", "Add a note (optional)", {x + pad + 2, cur_y, iw - 4, 16}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cur_y += 20
	add_el(app, c, {info = {id = ID_FWD_NOTE_FLD, role = "forward.note_input"}, kind = .Label, text = app.fwd_note_text, bounds = {x + pad, cur_y, iw, 36}})
	cur_y += 48

	// 3. Clickable destination channels & DMs.
	add_label(app, c, ID_FWD_DEST_HDR, "forward.dest_hdr", "CLICK A CHANNEL OR DM TO FORWARD", {x + pad + 2, cur_y, iw - 4, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cur_y += 24

	sync.mutex_lock(&app.client_state.mu)
	dests := make([dynamic]protocol.Channel, 0, len(app.client_state.channels), context.temp_allocator)
	for ch in app.client_state.channels {
		if ch.archived_at > 0 {
			continue
		}
		append(&dests, ch)
	}
	sync.mutex_unlock(&app.client_state.mu)

	slice.sort_by(dests[:], proc(a, b: protocol.Channel) -> bool {
		a_dm := a.kind == "dm" || a.kind == "group_dm"
		b_dm := b.kind == "dm" || b.kind == "group_dm"
		if a_dm != b_dm {
			return !a_dm
		}
		return strings.to_lower(a.name, context.temp_allocator) < strings.to_lower(b.name, context.temp_allocator)
	})

	app.fwd_dest_count = 0
	if len(dests) == 0 {
		add_label(app, c, ID_FWD_EMPTY_LBL, "forward.empty", "No destination channels available.", {x + pad + 2, cur_y, iw - 4, 22}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		return
	}

	max_bottom := y + h - 12
	for ch in dests {
		if app.fwd_dest_count >= MAX_FORWARD_DESTS || cur_y + 38 > max_bottom {
			break
		}
		idx := app.fwd_dest_count
		app.fwd_dest_ch_ids[idx] = ch.id
		app.fwd_dest_count += 1

		is_dm := ch.kind == "dm" || ch.kind == "group_dm"
		is_priv := ch.kind == "private"
		is_src := ch.id == app.fwd_source_ch_id
		prefix := "DM  " if is_dm else ("🔒  " if is_priv else "#  ")
		suffix := "  (source)" if is_src else ""
		lbl := fmt.bprintf(app.fwd_dest_labels[idx][:], "%s%s%s", prefix, ch.name, suffix)

		add_button(app, c, ID_FWD_DEST_BTN_BASE + dagda.Object_Id(idx), "forward.dest", lbl, {x + pad, cur_y, iw, 34}, {
			fill          = t.bg_card,
			hover         = t.bg_hover,
			border        = t.border,
			text          = t.text_primary,
			corner_radius = 7,
			font_size     = 13,
			align         = .Left,
			inset         = 12,
		})
		cur_y += 40
	}
}

handle_forward_panel_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	if id >= ID_FWD_DEST_BTN_BASE && id < ID_FWD_DEST_BTN_BASE + dagda.Object_Id(app.fwd_dest_count) {
		idx := int(id - ID_FWD_DEST_BTN_BASE)
		target_cid := strings.clone(app.fwd_dest_ch_ids[idx], context.temp_allocator)
		if target_cid == "" {
			return false
		}
		target_label := "#channel"
		sync.mutex_lock(&app.client_state.mu)
		for ch in app.client_state.channels {
			if ch.id == target_cid {
				is_dm := ch.kind == "dm" || ch.kind == "group_dm"
				target_label = strings.clone(ch.name, context.temp_allocator) if is_dm else fmt.tprintf("#%s", ch.name)
				break
			}
		}
		sync.mutex_unlock(&app.client_state.mu)

		formatted := build_forwarded_message_body(
			app.fwd_author_name,
			app.fwd_source_ch_label,
			app.fwd_body,
			app.fwd_att_summary,
			app.fwd_note_text,
			context.temp_allocator,
		)
		app.fwd_note_text = sfd_copy_into(app.fwd_note_buf[:], "")
		app.right_panel = .None
		enqueue_job(app, {kind = .Forward_Message, str1 = target_cid, str2 = formatted, str3 = target_label})
		return true
	}
	return false
}

worker_forward_message :: proc(app: ^Desktop_App, target_ch_id, formatted_body, target_label: string) {
	msg, err := client.api_post_message(&app.api, target_ch_id, formatted_body)
	if err != "" {
		set_status_banner(app, "Forward failed: %s", err)
	} else {
		sync.mutex_lock(&app.client_state.mu)
		list, has := app.client_state.messages_by_channel[msg.channel_id]
		if !has {
			list = make([dynamic]protocol.Message)
		}
		dup := false
		for m in list {
			if m.id == msg.id {
				dup = true
				break
			}
		}
		if !dup {
			append(&list, msg)
			if !has {
				app.client_state.messages_by_channel[strings.clone(msg.channel_id)] = list
			} else {
				app.client_state.messages_by_channel[msg.channel_id] = list
			}
		}
		sync.mutex_unlock(&app.client_state.mu)
		set_status_banner(app, "Forwarded message to %s", target_label != "" ? target_label : "#channel")
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}

// ----------------------------------------------------------------------------
// 4. Persisted Unsent Drafts (per channel & thread)
// ----------------------------------------------------------------------------

Drafts_Disk_File :: struct {
	channels: map[string]string `json:"channels"`,
	threads:  map[string]string `json:"threads"`,
}

default_drafts_file_path :: proc(allocator := context.temp_allocator) -> string {
	when ODIN_OS == .Darwin {
		if home, ok := os.lookup_env("HOME", context.temp_allocator); ok && home != "" {
			p, _ := filepath.join({home, "Library", "Application Support", "Awen", "drafts.json"}, allocator)
			return p
		}
	} else when ODIN_OS == .Windows {
		if appdata, ok := os.lookup_env("APPDATA", context.temp_allocator); ok && appdata != "" {
			p, _ := filepath.join({appdata, "Awen", "drafts.json"}, allocator)
			return p
		}
	} else {
		if xdg, ok := os.lookup_env("XDG_CONFIG_HOME", context.temp_allocator); ok && xdg != "" {
			p, _ := filepath.join({xdg, "awen", "drafts.json"}, allocator)
			return p
		}
		if home, ok := os.lookup_env("HOME", context.temp_allocator); ok && home != "" {
			p, _ := filepath.join({home, ".config", "awen", "drafts.json"}, allocator)
			return p
		}
	}
	return ""
}

@(private = "file")
resolve_drafts_path :: proc(app: ^Desktop_App, allocator := context.temp_allocator) -> string {
	if app.drafts_path_override != "" {
		return strings.clone(app.drafts_path_override, allocator)
	}
	if app.drafts_persist_disabled {
		return ""
	}
	return default_drafts_file_path(allocator)
}

@(private = "file")
set_draft_in_map :: proc(m: ^map[string]string, key, text: string) -> bool {
	if key == "" {
		return false
	}
	is_blank := len(strings.trim_space(text)) == 0
	if is_blank {
		if key in m^ {
			old_k, old_v := delete_key(m, key)
			delete(old_k)
			delete(old_v)
			return true
		}
		return false
	}
	if existing, ok := m^[key]; ok {
		if existing == text {
			return false
		}
		delete(existing)
		m^[key] = strings.clone(text)
		return true
	}
	m^[strings.clone(key)] = strings.clone(text)
	return true
}

set_channel_draft :: proc(app: ^Desktop_App, channel_id, text: string, persist := true) {
	if set_draft_in_map(&app.drafts_by_channel, channel_id, text) && persist {
		_ = save_drafts_to_disk(app)
	}
}

get_channel_draft :: proc(app: ^Desktop_App, channel_id: string) -> string {
	if channel_id == "" {
		return ""
	}
	return app.drafts_by_channel[channel_id]
}

has_channel_draft :: proc(app: ^Desktop_App, channel_id: string) -> bool {
	if channel_id == "" {
		return false
	}
	txt, ok := app.drafts_by_channel[channel_id]
	return ok && len(strings.trim_space(txt)) > 0
}

set_thread_draft :: proc(app: ^Desktop_App, root_id, text: string, persist := true) {
	if set_draft_in_map(&app.drafts_by_thread, root_id, text) && persist {
		_ = save_drafts_to_disk(app)
	}
}

get_thread_draft :: proc(app: ^Desktop_App, root_id: string) -> string {
	if root_id == "" {
		return ""
	}
	return app.drafts_by_thread[root_id]
}

// Called on the host thread during build_canvas whenever the active channel or active thread changes.
// Automatically saves the outgoing channel/thread composer text and restores the incoming draft.
sync_drafts_for_active_context :: proc(app: ^Desktop_App, active_ch_id, active_thread_root_id: string) {
	if active_ch_id != app.draft_active_ch_id {
		if app.draft_active_ch_id != "" && app.editing_msg_id == "" {
			set_channel_draft(app, app.draft_active_ch_id, app.composer_text)
		}
		app.draft_active_ch_id = sfd_copy_into(app.draft_active_ch_buf[:], active_ch_id)
		if app.editing_msg_id == "" {
			restored := get_channel_draft(app, active_ch_id)
			app.composer_text = sfd_copy_into(app.composer_buf[:], restored)
			app.composer_caret = len(app.composer_text)
			app.composer_anchor = app.composer_caret
			app.composer_dismiss = -1
		}
	}

	if active_thread_root_id != app.draft_active_thread_id {
		if app.draft_active_thread_id != "" {
			set_thread_draft(app, app.draft_active_thread_id, app.thread_text)
		}
		app.draft_active_thread_id = sfd_copy_into(app.draft_active_thread_buf[:], active_thread_root_id)
		restored := get_thread_draft(app, active_thread_root_id)
		app.thread_text = sfd_copy_into(app.thread_buf[:], restored)
	}
}

save_drafts_to_disk :: proc(app: ^Desktop_App) -> bool {
	path := resolve_drafts_path(app, context.temp_allocator)
	if path == "" {
		return false
	}
	dir := filepath.dir(path)
	if dir != "" && dir != "." {
		_ = os.make_directory_all(dir)
	}
	doc: Drafts_Disk_File
	doc.channels = make(map[string]string, len(app.drafts_by_channel), context.temp_allocator)
	doc.threads = make(map[string]string, len(app.drafts_by_thread), context.temp_allocator)
	for k, v in app.drafts_by_channel {
		if len(strings.trim_space(v)) > 0 {
			doc.channels[k] = v
		}
	}
	for k, v in app.drafts_by_thread {
		if len(strings.trim_space(v)) > 0 {
			doc.threads[k] = v
		}
	}
	payload, merr := json.marshal(doc, {pretty = true}, context.temp_allocator)
	if merr != nil {
		return false
	}
	werr := os.write_entire_file(path, payload)
	return werr == nil
}

load_drafts_from_disk :: proc(app: ^Desktop_App) -> bool {
	path := resolve_drafts_path(app, context.temp_allocator)
	if path == "" || !os.exists(path) {
		return false
	}
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil || len(data) == 0 {
		return false
	}
	doc: Drafts_Disk_File
	if uerr := json.unmarshal(data, &doc, allocator = context.temp_allocator); uerr != nil {
		return false
	}
	for k, v in doc.channels {
		set_channel_draft(app, k, v, persist = false)
	}
	for k, v in doc.threads {
		set_thread_draft(app, k, v, persist = false)
	}
	return true
}
