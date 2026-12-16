package main

import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

Builder_Cursor :: struct {
	el_n:     int,
	gr_n:     int,
	ls_n:     int,
	bs_n:     int,
	sel_n:    int,
	wrap_n:   int,
	link_n:   int,
	styled_n: int,
}

add_el :: proc(app: ^Desktop_App, c: ^Builder_Cursor, el: dagda.Canvas_Element) {
	if c.el_n < MAX_ELEMENTS {
		app.elements[c.el_n] = el
		c.el_n += 1
	}
}

append_scroll_child :: proc(app: ^Desktop_App, child_n: ^int, id: dagda.Object_Id) {
	if child_n^ < len(app.scroll_child_ids) {
		app.scroll_child_ids[child_n^] = id
		child_n^ += 1
	}
}

add_rect :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	id: dagda.Object_Id,
	role: string,
	bounds: dagda.Rect,
	fill: dagda.Color,
	stroke: dagda.Color = {},
	stroke_width: f32 = 0,
	radius: f32 = 0,
	shadow: dagda.Shadow = {},
) {
	add_el(app, c, {info = {id = id, role = role}, kind = .Rectangle, bounds = bounds})
	if c.gr_n < MAX_GRAPHICS {
		app.graphics[c.gr_n] = {
			id            = id,
			fill          = fill,
			stroke        = stroke,
			stroke_width  = stroke_width,
			corner_radius = radius,
			shadow        = shadow,
		}
		c.gr_n += 1
	}
}

add_label :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	id: dagda.Object_Id,
	role: string,
	text: string,
	bounds: dagda.Rect,
	style: dagda.Label_Style,
	rich := false,
) {
	adj_bounds := bounds
	adj_style := style
	// Dagda clips styled plain labels to their 1pt interior (bounds.x+1), which shaves
	// 1px off left stems (L, E, 0, R) at inset=0. Compensate with (-2, +2) and inset=2.
	if !rich {
		if ins, ok := style.inset.?; ok && ins == 0 && (style.align.? or_else .Left) == .Left {
			adj_bounds.x -= 2
			adj_bounds.width += 2
			adj_style.inset = 2
		}
	}
	add_el(app, c, {info = {id = id, role = role}, kind = .Label, text = text, bounds = adj_bounds})
	if c.ls_n < MAX_LABEL_STYLES {
		app.label_styles[c.ls_n] = {id = id, style = adj_style}
		c.ls_n += 1
	}
}

add_button :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	id: dagda.Object_Id,
	role: string,
	text: string,
	bounds: dagda.Rect,
	style: dagda.Button_Style,
) {
	add_el(app, c, {info = {id = id, role = role}, kind = .Button, text = text, bounds = bounds})
	if c.bs_n < MAX_BUTTON_STYLES {
		app.button_styles[c.bs_n] = {id = id, style = style}
		c.bs_n += 1
	}
}

// Preferences Modal: local timezone + 12h/24h formatting
@(private = "file")
format_unix_hhmm :: proc(buf: []u8, ts: i64, time_fmt := Prefs_Time_Format.Hour_12) -> string {
	return format_unix_local_time(buf, ts, time_fmt)
}

@(private = "file")
format_date_divider :: proc(ts, now_ts: i64, allocator := context.temp_allocator) -> string {
	if ts <= 0 {
		return ""
	}
	day := ts / 86400
	today := now_ts / 86400
	if day == today {
		return "Today"
	}
	if day == today - 1 {
		return "Yesterday"
	}
	MONTHS := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	y, mon, d := time.date(time.unix(ts, 0))
	m_idx := int(mon) - 1
	m_str := MONTHS[m_idx] if (m_idx >= 0 && m_idx < 12) else ""
	ny, _, _ := time.date(time.unix(now_ts, 0))
	if y != ny {
		return fmt.aprintf("%s %d, %d", m_str, d, y, allocator = allocator)
	}
	return fmt.aprintf("%s %d", m_str, d, allocator = allocator)
}

truncate_preview :: proc(s: string, max_bytes: int, allocator := context.temp_allocator) -> string {
	clean := strings.trim_space(s)
	if len(clean) <= max_bytes {
		return clean
	}
	cut := max_bytes
	for cut > 0 && (clean[cut] & 0xC0) == 0x80 {
		cut -= 1
	}
	return strings.concatenate({clean[:cut], "..."}, allocator)
}

UNREAD_DIV_H :: f32(28)

@(private = "file")
snapshot_timeline :: proc(app: ^Desktop_App) -> (active_ch: protocol.Channel, has_active: bool, has_more: bool, unread_div_row: int) {
	clear(&app.timeline_items)
	clear(&app.timeline_id_to_idx)
	unread_div_row = -1

	sync.mutex_lock(&app.client_state.mu)
	defer sync.mutex_unlock(&app.client_state.mu)

	cid := app.client_state.active_channel_id
	for ch in app.client_state.channels {
		if ch.id == cid {
			active_ch = ch
			has_active = true
			break
		}
	}
	if !has_active && len(app.client_state.channels) > 0 {
		active_ch = app.client_state.channels[0]
		cid = active_ch.id
		has_active = true
	}
	has_more = app.client_state.has_more_by_channel[cid]
	div_watermark, has_div := app.client_state.channel_unread_divider_seq[cid]

	// Preferences Modal: honor Display names vs @handles
	name_mode := prefs_name_display(app)
	actor_names := make(map[string]string, len(app.client_state.actors) + 1, context.temp_allocator)
	for a in app.client_state.actors {
		actor_names[a.id] = format_actor_label_for_prefs(name_mode, a.display_name, a.handle, context.temp_allocator)
	}

	pinned_set := make(map[string]bool, 16, context.temp_allocator)
	if plist, ph := app.client_state.pins_by_channel[cid]; ph {
		for p in plist {
			pinned_set[p.message_id] = true
		}
	}

	my_id := app.client_state.me.id
	now_ts := protocol.now_unix()
	prev_day: i64 = -1
	prev_author_id := ""
	prev_ts: i64 = 0
	if msgs, ok := app.client_state.messages_by_channel[cid]; ok {
		for m in msgs {
			if m.deleted_at > 0 {
				continue
			}
			rid := stable_row_id_for_msg(m.id)
			author := actor_names[m.author_id]
			if author == "" {
				author = m.author_id
			}
			rx_pills: [MAX_RX_PILLS_PER_MSG]Reaction_Pill_Data
			rx_count := 0
			if rlist, rh := app.client_state.reactions_by_msg[m.id]; rh && len(rlist) > 0 {
				for r in rlist {
					found_idx := -1
					for k in 0 ..< rx_count {
						if rx_pills[k].emoji == r.emoji {
							found_idx = k
							break
						}
					}
					if found_idx >= 0 {
						rx_pills[found_idx].count += 1
						if my_id != "" && r.actor_id == my_id {
							rx_pills[found_idx].has_mine = true
						}
					} else if rx_count < MAX_RX_PILLS_PER_MSG {
						rx_pills[rx_count] = {
							emoji    = strings.clone(r.emoji, context.temp_allocator),
							count    = 1,
							has_mine = my_id != "" && r.actor_id == my_id,
						}
						rx_count += 1
					}
				}
			}

			idx := len(app.timeline_items)
			show_div := false
			if has_div && unread_div_row < 0 && m.seq > div_watermark {
				show_div = true
				unread_div_row = idx
			}
			day := m.created_at / 86400
			date_lbl := ""
			if m.created_at > 0 && day != prev_day {
				date_lbl = format_date_divider(m.created_at, now_ts, context.temp_allocator)
			}
			is_pin := pinned_set[m.id]
			grouped := prev_author_id != "" &&
				prev_author_id == m.author_id &&
				day == prev_day &&
				(m.created_at - prev_ts) >= 0 &&
				(m.created_at - prev_ts) <= 300 &&
				date_lbl == "" &&
				!show_div &&
				!is_pin
			prev_day = day
			prev_author_id = m.author_id
			prev_ts = m.created_at

			append(
				&app.timeline_items,
				Timeline_Item{
					row_id              = rid,
					msg                 = m,
					author              = author,
					online              = app.client_state.online_actor_ids[m.author_id],
					is_pinned           = is_pin,
					is_saved            = app.client_state.bookmarked_message_ids[m.id],
					grouped             = grouped,
					date_label          = date_lbl,
					show_unread_divider = show_div,
					rx_pills            = rx_pills,
					rx_count            = rx_count,
				},
			)
			app.timeline_id_to_idx[rid] = idx
		}
	}
	return active_ch, has_active, has_more, unread_div_row
}

vlist_row_index :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	app := (^Desktop_App)(data)
	idx, ok := app.timeline_id_to_idx[id]
	return idx, ok
}

vlist_row_id :: proc(data: rawptr, row_index: int) -> (dagda.Object_Id, bool) {
	app := (^Desktop_App)(data)
	if row_index < 0 || row_index >= len(app.timeline_items) {
		return 0, false
	}
	return app.timeline_items[row_index].row_id, true
}

// Measures exact wrapped message row height using Dagda's text measurement API (#339).
vlist_measure_row :: proc(data: rawptr, row_index: int, id: dagda.Object_Id) -> (f32, bool) {
	_ = id
	app := (^Desktop_App)(data)
	if row_index < 0 || row_index >= len(app.timeline_items) {
		return 88, false
	}
	item := app.timeline_items[row_index]
	vp, has_vp := sdlhost.current_viewport()
	win_w := has_vp ? vp.width : DEFAULT_WIN_W
	compact := win_w < 1040
	rail_w := (!app.sidebar_hidden && app.rail_ws_count > 1) ? RAIL_W : f32(0)
	side_w := app.sidebar_hidden ? f32(0) : (compact ? f32(216) : SIDEBAR_W)
	right_w := app.right_panel != .None ? (compact ? f32(300) : RIGHT_PANEL_W) : f32(0)
	main_w := max(win_w - rail_w - side_w - right_w, 340)
	row_w := max(main_w - 32, 220)
	content_w := max(row_w - 60 - 16, 160)
	is_own := app.client_state.me.id != "" && item.msg.author_id == app.client_state.me.id
	date_h: f32 = len(item.date_label) > 0 ? DATE_DIV_H : 0
	div_h: f32 = item.show_unread_divider ? UNREAD_DIV_H : 0
	unfurl_h: f32 = (prefs_show_link_previews(app) && len(item.msg.unfurls) > 0) ? 54 : 0
	footer_h: f32 = (item.msg.reply_count > 0 || item.rx_count > 0) ? 30 : 0

	// Preferences Modal: Compact single-line Slack density measurement
	if prefs_density(app) == .Compact {
		_, author_x, _, _, c_body_w := compact_row_geometry(item.author, row_w, prefs_time_format(app), is_own)
		c_sub_w := max(row_w - author_x - 16, 160)
		vis_h: f32 = 21
		if strings.trim_space(item.msg.body) != "" || len(item.msg.attachments) == 0 {
			vis_h = measure_compact_body_height(app, item.msg.body, c_body_w)
		}
		att_h := measure_attachments_height(app, item.msg.attachments, c_sub_w)
		return clamp(6 + vis_h + att_h + unfurl_h + footer_h + 6, 30, 1600) + date_h + div_h, true
	}

	// #34 Search, Schedule, Forward & Drafts
	measure_w := item.grouped ? max(row_w - 60 - message_actions_reserve(row_w, is_own), 140) : content_w

	// #35 Formatting, Block Markdown & Hotkeys
	vis_h: f32 = 0
	if strings.trim_space(item.msg.body) != "" || len(item.msg.attachments) == 0 {
		vis_h = measure_message_body_height(item.msg.body, measure_w)
	}

	next_is_grouped := row_index + 1 < len(app.timeline_items) && app.timeline_items[row_index + 1].grouped
	att_h := measure_attachments_height(app, item.msg.attachments, content_w)
	hdr_h: f32 = item.grouped ? 4 : 32
	pad_b: f32 = next_is_grouped ? 4 : (item.grouped ? 8 : 14)
	min_h: f32 = item.grouped ? 30 : (next_is_grouped ? 60 : 72)
	return clamp(hdr_h + vis_h + att_h + unfurl_h + footer_h + pad_b, min_h, 1600) + date_h + div_h, true
}

@(private = "file")
sync_host_notifications_and_tray :: proc(app: ^Desktop_App) {
	unread := client.state_total_unread(&app.client_state)
	if unread != app.last_badge_count {
		app.last_badge_count = unread
		if unread > 0 {
			_ = sdlhost.set_unread_badge({kind = .Count, count = unread})
		} else {
			_ = sdlhost.set_unread_badge({kind = .None})
		}
	}
	app.tray.unread = unread > 0
	if app.muted_global {
		app.tray.tooltip = fmt.bprintf(app.tray_tooltip_buf[:], "Awen — Muted (%d unread)", unread)
	} else if unread > 0 {
		app.tray.tooltip = fmt.bprintf(app.tray_tooltip_buf[:], "Awen — %d unread", unread)
	} else {
		app.tray.tooltip = fmt.bprintf(app.tray_tooltip_buf[:], "Awen — Caught up")
	}
	app.menu_checks[0] = {id = ID_MENU_MUTE, checked = app.muted_global}
	app.menu_checks[1] = {id = ID_MENU_TOGGLE_SIDE, checked = !app.sidebar_hidden}

	notif_seq: u64 = 0
	notif_title := ""
	notif_body := ""
	notif_ch := ""
	dnd_until: i64 = 0
	sync.mutex_lock(&app.client_state.mu)
	notif_seq = app.client_state.notification_seq
	if notif_seq > app.last_notif_seq {
		notif_title = strings.clone(app.client_state.notification_title, context.temp_allocator)
		notif_body = strings.clone(app.client_state.notification_body, context.temp_allocator)
		notif_ch = strings.clone(app.client_state.notification_channel_id, context.temp_allocator)
		dnd_until = app.client_state.dnd_until
	}
	sync.mutex_unlock(&app.client_state.mu)

	if notif_seq > app.last_notif_seq {
		app.last_notif_seq = notif_seq
		now_ts := protocol.now_unix()
		is_reminder := strings.has_prefix(notif_title, "⏰ Reminder")
		if is_reminder && notif_body != "" {
			set_status_banner(app, "%s — %s", notif_title, truncate_preview(notif_body, 110))
		}
		if !app.muted_global && notif_body != "" && (is_reminder || dnd_until == 0 || dnd_until <= now_ts) {
			nid := fmt.tprintf("awen-msg-%d-%s", notif_seq, notif_ch)
			_ = sdlhost.post_notification({
				id    = nid,
				title = notif_title != "" ? notif_title : "Awen",
				body  = notif_body,
			})
			// Preferences Modal: honor "Flash taskbar / bounce dock on mentions"
			if prefs_flash_on_mention(app) {
				_ = sdlhost.request_attention(.Briefly)
			}
		}
	}
}

@(private = "file")
build_signin_screen :: proc(app: ^Desktop_App, c: ^Builder_Cursor, win: dagda.Size, top_y: f32) {
	t := app.theme
	add_rect(app, c, ID_BG_MAIN, "signin.bg", {0, top_y, win.width, win.height - top_y}, t.bg_main)

	card_w: f32 = min(468, win.width - 48)
	card_h: f32 = 440
	cx := math.floor((win.width - card_w) / 2)
	cy := math.floor(top_y + max((win.height - top_y - card_h) / 2, 20))
	card_shadow := dagda.Shadow{
		offset = {0, 12},
		blur   = 28,
		spread = 0,
		color  = t.is_dark ? dagda.Color{0, 0, 0, 110} : dagda.Color{15, 23, 42, 28},
	}
	add_rect(app, c, ID_BG_SIGNIN_CARD, "signin.card", {cx, cy, card_w, card_h}, t.bg_card, t.border, 1, 16, card_shadow)

	pad: f32 = 30
	fw := card_w - pad * 2
	y := cy + 28

	// Brand gradient mark + title + subtitle.
	add_rect(app, c, ID_SIGNIN_MARK_BG, "signin.mark", {cx + pad, y, 44, 44}, t.accent, radius = 12)
	add_label(app, c, ID_SIGNIN_MARK_TXT, "signin.mark_glyph", "A", {cx + pad, y - 1, 44, 44}, {
		box = .None, color = {255, 255, 255, 255}, font_size = 24, align = .Center, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_SIGNIN_TITLE, "signin.title", "Awen", {cx + pad + 56, y - 4, fw - 56, 30}, {
		box = .None, color = t.text_primary, font_size = 22, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_SIGNIN_SUBTITLE, "signin.subtitle", "Fast, open-source team chat for humans & AI agents", {cx + pad + 56, y + 25, fw - 56, 22}, {
		box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	y += 66

	// Server URL + Primary Browser SSO CTA.
	add_label(app, c, ID_SIGNIN_SERVER_LBL, "signin.server_label", "Server URL", {cx + pad, y - 2, fw, 22}, {
		box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	y += 22
	add_el(app, c, {info = {id = ID_SIGNIN_SERVER_FLD, role = "signin.server"}, kind = .Label, text = app.server_url, bounds = {cx + pad, y, fw, 38}})
	y += 48

	add_button(app, c, ID_SIGNIN_SSO_BTN, "signin.sso", "Sign in via Browser (SSO)", {cx + pad, y, fw, 42}, {
		fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 9, font_size = 14,
	})
	y += 58

	// Subtle horizontal divider.
	div_txt := "or connect with a token"
	div_w := math.ceil(sdlhost.measure_text(div_txt, 11).width) + 16
	line_w := max(math.floor((fw - div_w) / 2), 16)
	add_rect(app, c, ID_SIGNIN_OR_LINE_L, "signin.div_l", {cx + pad, y + 10, line_w, 1}, t.border)
	add_label(app, c, ID_SIGNIN_OR_LABEL, "signin.div_lbl", div_txt, {cx + pad + line_w, y, div_w, 20}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Center, valign = .Middle, inset = 0,
	})
	add_rect(app, c, ID_SIGNIN_OR_LINE_R, "signin.div_r", {cx + pad + line_w + div_w, y + 10, fw - line_w - div_w, 1}, t.border)
	y += 28

	// Token masked field + Reveal + Connect Token.
	add_label(app, c, ID_SIGNIN_TOKEN_LBL, "signin.token_label", "Device or Agent Token", {cx + pad, y - 2, fw, 22}, {
		box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})
	y += 22
	tok_w := fw - 80
	add_el(app, c, {info = {id = ID_SIGNIN_TOKEN_FLD, role = "signin.token"}, kind = .Label, text = app.token_input, bounds = {cx + pad, y, tok_w, 38}})
	add_button(app, c, ID_SIGNIN_REVEAL_BTN, "signin.reveal", app.token_revealed ? "Hide" : "Show", {cx + pad + tok_w + 8, y, 72, 38}, {
		fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_secondary, corner_radius = 8, font_size = 13,
	})
	y += 48

	add_button(app, c, ID_SIGNIN_CONNECT, "signin.connect", app.connecting ? "Connecting..." : "Connect Token", {cx + pad, y, fw, 38}, {
		fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_primary, corner_radius = 8, font_size = 13,
	})
	y += 46

	sync.mutex_lock(&app.job_mu)
	status_txt := app.status_banner
	sync.mutex_unlock(&app.job_mu)
	if status_txt == "" {
		status_txt = "Tokens are stored securely in your OS credential store."
	}
	add_label(app, c, ID_SIGNIN_STATUS, "signin.status", status_txt, {cx + pad, y, fw, 20}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})

	app.masked_fields[0] = {id = ID_SIGNIN_TOKEN_FLD, revealed = app.token_revealed}
}

@(private = "file")
build_right_panel :: proc(app: ^Desktop_App, c: ^Builder_Cursor, x, y, w, h: f32) {
	t := app.theme
	add_rect(app, c, ID_BG_RIGHT, "panel.bg", {x, y, w, h}, t.bg_sidebar)
	add_rect(app, c, ID_DIVIDER_RIGHT, "panel.divider", {x, y, 1, h}, t.border)
	add_rect(app, c, ID_RIGHT_HEADER_DIV, "panel.header_div", {x + 1, y + HEADER_H - 1, w - 1, 1}, t.border)

	title := "Panel"
	switch app.right_panel {
	case .None:        return
	case .Thread:      title = "Thread"
	case .Pins:        title = "Pinned Messages"
	case .Threads:     title = "All Threads"
	case .Activity:    title = "Activity"
	case .Later:       title = "Saved for Later"
	case .Search:      title = "Search"
	case .Admin:           title = "Workspace & Agents"
	case .New_Channel:     title = "Create Channel"
	case .New_DM:          title = "New Direct Message"
	// #32 Channel Details
	case .Channel_Details: title = "Channel Details"
	// #33 Status & Reminders
	case .Status:          title = "Status & Do Not Disturb"
	case .Reminders:       title = "Reminders"
	// #34 Search, Schedule, Forward & Drafts
	case .Scheduled:       title = "Scheduled Messages"
	case .Forward:         title = "Forward Message"
	}
	title_s := fmt.bprintf(app.right_title_buf[:], "%s", title)
	add_label(app, c, ID_RIGHT_TITLE, "panel.title", title_s, {x + 16, y + 13, w - 60, 32}, {
		box = .None, color = t.text_primary, font_size = 15, align = .Left, valign = .Middle, inset = 0,
	})
	add_button(app, c, ID_RIGHT_CLOSE, "panel.close", "×", {x + w - 40, y + 15, 28, 28}, {
		fill = t.bg_sidebar, hover = t.bg_hover, border = t.bg_sidebar, text = t.text_secondary, corner_radius = 6, font_size = 16,
	})

	if app.right_panel == .Admin {
		build_admin_panel(app, c, x, y, w, h)
		return
	}
	if app.right_panel == .New_Channel {
		build_new_channel_panel(app, c, x, y, w, h)
		return
	}
	if app.right_panel == .New_DM {
		build_new_dm_panel(app, c, x, y, w, h)
		return
	}
	// #32 Channel Details
	if app.right_panel == .Channel_Details {
		build_channel_details_panel(app, c, x, y, w, h)
		return
	}
	// #33 Status & Reminders
	if app.right_panel == .Status {
		build_status_panel(app, c, x, y, w, h)
		return
	}
	if app.right_panel == .Reminders {
		build_reminders_panel(app, c, x, y, w, h)
		return
	}
	// #34 Search, Schedule, Forward & Drafts
	if app.right_panel == .Scheduled {
		build_scheduled_panel(app, c, x, y, w, h)
		return
	}
	if app.right_panel == .Forward {
		build_forward_panel(app, c, x, y, w, h)
		return
	}

	cur_y := y + HEADER_H + 12
	app.right_item_count = 0

	if app.right_panel == .Search {
		add_el(app, c, {info = {id = ID_SEARCH_FIELD, role = "search.input"}, kind = .Label, text = app.search_text, bounds = {x + 14, cur_y, w - 86, 36}})
		add_button(app, c, ID_SEARCH_GO, "search.go", "Find", {x + w - 66, cur_y, 52, 36}, {
			fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 7, font_size = 13,
		})
		cur_y += 44
		// #34 Search, Schedule, Forward & Drafts
		cur_y = build_search_filter_chips(app, c, x, cur_y, w)

		sync.mutex_lock(&app.search_mu)
		for hit in app.search_hits {
			if app.right_item_count >= MAX_RIGHT_ITEMS || cur_y + 54 > y + h - 12 {
				break
			}
			idx := app.right_item_count
			app.right_item_ch[idx] = hit.channel_id
			app.right_item_msg[idx] = hit.id
			lbl := fmt.bprintf(app.right_item_labels[idx][:], "%s", truncate_preview(strip_markdown_for_measure(hit.snippet), 38))
			add_button(app, c, ID_RIGHT_ITEM_BASE + dagda.Object_Id(idx), "search.hit", lbl, {x + 14, cur_y, w - 28, 46}, {
				fill = t.bg_card, hover = t.bg_hover, border = t.border, text = t.text_primary, corner_radius = 8, font_size = 13, align = .Left, inset = 12,
			})
			cur_y += 54
			app.right_item_count += 1
		}
		sync.mutex_unlock(&app.search_mu)
		return
	}

	if app.right_panel == .Thread {
		sync.mutex_lock(&app.client_state.mu)
		root_id := app.client_state.active_thread_root_id
		cid := app.client_state.active_channel_id
		name_mode := prefs_name_display(app)
		actor_names := make(map[string]string, len(app.client_state.actors) + 1, context.temp_allocator)
		for a in app.client_state.actors {
			actor_names[a.id] = format_actor_label_for_prefs(name_mode, a.display_name, a.handle, context.temp_allocator)
		}

		// Show parent root message context card at top of Thread panel.
		root_msg: protocol.Message
		found_root := false
		if msgs, ok := app.client_state.messages_by_channel[cid]; ok {
			for m in msgs {
				if m.id == root_id {
					root_msg = m
					found_root = true
					break
				}
			}
		}
		reply_count := 0
		if tlist, ok := app.client_state.thread_messages_by_root[root_id]; ok {
			reply_count = len(tlist)
		}

		if found_root {
			rauth := actor_names[root_msg.author_id]
			if rauth == "" { rauth = root_msg.author_id }
			rplain := strip_markdown_for_measure(root_msg.body, context.temp_allocator)
			rm := sdlhost.measure_text(rplain, 13, max_width = w - 52)
			rlines := max(math.ceil(rm.height / 16.0), 1)
			rvis_h := clamp(max(math.ceil(rm.height) + 6, rlines * 19 + 4), 22, 120)
			rcard_h := 30 + rvis_h + 12
			add_rect(app, c, ID_THREAD_ROOT_CARD, "thread.root_card", {x + 14, cur_y, w - 28, rcard_h}, t.bg_card, t.border, 1, 9)
			rauth_s := fmt.bprintf(app.thread_root_auth[:], "%s", rauth)
			rbody_s := fmt.bprintf(app.thread_root_body[:], "%s", rplain)
			add_label(app, c, ID_THREAD_ROOT_AUTH, "thread.root_author", rauth_s, {x + 26, cur_y + 7, w - 52, 21}, {
				box = .None, color = t.accent_hover, font_size = 12, align = .Left, valign = .Middle, inset = 0,
			})
			// Wrapped/selectable labels apply 16pt horizontal + 12pt vertical field padding;
			// offset bounds by (-16, -12, +32, +24) so text aligns flush at (x+26, cur_y+30).
			add_label(app, c, ID_THREAD_ROOT_BODY, "thread.root_body", rbody_s, {x + 10, cur_y + 18, w - 20, rvis_h + 24}, {
				box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Top, inset = 0,
			}, rich = true)
			if c.sel_n < MAX_SELECTABLE {
				app.selectable_targets[c.sel_n] = ID_THREAD_ROOT_BODY
				c.sel_n += 1
			}
			if c.wrap_n < MAX_WRAP {
				app.wrap_targets[c.wrap_n] = ID_THREAD_ROOT_BODY
				c.wrap_n += 1
			}
			cur_y += rcard_h + 12

			div_s := fmt.bprintf(app.thread_div_buf[:], "%d %s", reply_count, reply_count == 1 ? "reply" : "replies")
			add_label(app, c, ID_THREAD_DIV_LBL, "thread.count", div_s, {x + 16, cur_y, w - 32, 18}, {
				box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
			cur_y += 24
		}

		comp_y := y + h - 108
		if tlist, ok := app.client_state.thread_messages_by_root[root_id]; ok {
			for m in tlist {
				if app.right_item_count >= MAX_RIGHT_ITEMS {
					break
				}
				idx := app.right_item_count
				aname := actor_names[m.author_id]
				if aname == "" {
					aname = m.author_id
				}
				plain := strip_markdown_for_measure(m.body, context.temp_allocator)
				rm := sdlhost.measure_text(plain, 13, max_width = w - 48)
				rlines := max(math.ceil(rm.height / 16.0), 1)
				vis_bh := clamp(max(math.ceil(rm.height) + 6, rlines * 19 + 4), 22, 110)
				ch_h := 29 + vis_bh + 12
				if cur_y + ch_h > comp_y - 10 {
					break
				}
				sub_s := fmt.bprintf(app.right_item_subs[idx][:], "%s", aname)
				lbl_s := fmt.bprintf(app.right_item_labels[idx][:], "%s", plain)
				add_rect(app, c, ID_RIGHT_CARD_BASE + dagda.Object_Id(idx), "thread.reply_card", {x + 14, cur_y, w - 28, ch_h}, t.bg_surface, t.border_subtle, 1, 8)
				add_label(app, c, ID_RIGHT_SUB_BASE + dagda.Object_Id(idx), "thread.reply_author", sub_s, {x + 24, cur_y + 6, w - 48, 21}, {
					box = .None, color = t.text_secondary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
				})
				rep_id := ID_RIGHT_ITEM_BASE + dagda.Object_Id(idx)
				add_label(app, c, rep_id, "thread.reply", lbl_s, {x + 8, cur_y + 17, w - 16, vis_bh + 24}, {
					box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Top, inset = 0,
				}, rich = true)
				if c.sel_n < MAX_SELECTABLE {
					app.selectable_targets[c.sel_n] = rep_id
					c.sel_n += 1
				}
				if c.wrap_n < MAX_WRAP {
					app.wrap_targets[c.wrap_n] = rep_id
					c.wrap_n += 1
				}
				cur_y += ch_h + 8
				app.right_item_count += 1
			}
		}
		sync.mutex_unlock(&app.client_state.mu)

		// Thread composer pinned cleanly at bottom.
		add_rect(app, c, ID_THREAD_COMP_DIV, "thread.comp_div", {x + 1, comp_y - 8, w - 1, 1}, t.border)
		bcast_txt := app.thread_broadcast ? "[x] Also send to channel" : "[ ] Also send to channel"
		add_button(app, c, ID_THREAD_BROADCAST, "thread.broadcast", bcast_txt, {x + 14, comp_y, w - 28, 24}, {
			fill = t.bg_sidebar, hover = t.bg_hover, border = t.bg_sidebar, text = t.text_secondary, corner_radius = 6, font_size = 12, align = .Left, inset = 4,
		})
		add_el(app, c, {info = {id = ID_THREAD_FIELD, role = "thread.composer"}, kind = .Label, text = app.thread_text, bounds = {x + 14, comp_y + 30, w - 88, 60}})
		add_button(app, c, ID_THREAD_SEND, "thread.send", "Reply", {x + w - 68, comp_y + 30, 54, 60}, {
			fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 8, font_size = 13,
		})
		return
	}

	sync.mutex_lock(&app.client_state.mu)
	defer sync.mutex_unlock(&app.client_state.mu)

	switch app.right_panel {
	case .Pins:
		cid := app.client_state.active_channel_id
		if plist, ok := app.client_state.pins_by_channel[cid]; ok {
			for p in plist {
				if app.right_item_count >= MAX_RIGHT_ITEMS || cur_y + 54 > y + h - 12 {
					break
				}
				idx := app.right_item_count
				app.right_item_ch[idx] = p.channel_id
				app.right_item_msg[idx] = p.message_id
				lbl := fmt.bprintf(app.right_item_labels[idx][:], "📌  %s", truncate_preview(strip_markdown_for_measure(p.message.body), 34))
				add_button(app, c, ID_RIGHT_ITEM_BASE + dagda.Object_Id(idx), "pins.item", lbl, {x + 14, cur_y, w - 28, 46}, {
					fill = t.bg_card, hover = t.bg_hover, border = t.border, text = t.text_primary, corner_radius = 8, font_size = 13, align = .Left, inset = 12,
				})
				cur_y += 54
				app.right_item_count += 1
			}
		}
	case .Threads:
		for ts in app.client_state.threads {
			if app.right_item_count >= MAX_RIGHT_ITEMS || cur_y + 54 > y + h - 12 {
				break
			}
			idx := app.right_item_count
			app.right_item_ch[idx] = ts.channel_id
			app.right_item_msg[idx] = ts.root.id
			lbl := fmt.bprintf(app.right_item_labels[idx][:], "#%s (%d): %s", ts.channel_name, ts.root.reply_count, truncate_preview(strip_markdown_for_measure(ts.root.body), 24))
			add_button(app, c, ID_RIGHT_ITEM_BASE + dagda.Object_Id(idx), "threads.item", lbl, {x + 14, cur_y, w - 28, 46}, {
				fill = t.bg_card, hover = t.bg_hover, border = t.border, text = t.text_primary, corner_radius = 8, font_size = 13, align = .Left, inset = 12,
			})
			cur_y += 54
			app.right_item_count += 1
		}
	case .Activity:
		for act in app.client_state.activity {
			if app.right_item_count >= MAX_RIGHT_ITEMS || cur_y + 54 > y + h - 12 {
				break
			}
			idx := app.right_item_count
			app.right_item_ch[idx] = act.channel_id
			app.right_item_msg[idx] = act.message.id
			lbl := fmt.bprintf(app.right_item_labels[idx][:], "#%s · %s", act.channel_name, truncate_preview(strip_markdown_for_measure(act.message.body), 28))
			add_button(app, c, ID_RIGHT_ITEM_BASE + dagda.Object_Id(idx), "activity.item", lbl, {x + 14, cur_y, w - 28, 46}, {
				fill = t.bg_card, hover = t.bg_hover, border = t.border, text = t.text_primary, corner_radius = 8, font_size = 13, align = .Left, inset = 12,
			})
			cur_y += 54
			app.right_item_count += 1
		}
	case .Later:
		for bm in app.client_state.bookmarks {
			if app.right_item_count >= MAX_RIGHT_ITEMS || cur_y + 54 > y + h - 12 {
				break
			}
			idx := app.right_item_count
			app.right_item_ch[idx] = bm.channel_id
			app.right_item_msg[idx] = bm.message_id
			lbl := fmt.bprintf(app.right_item_labels[idx][:], "🔖  #%s · %s", bm.channel_name, truncate_preview(strip_markdown_for_measure(bm.message.body), 24))
			add_button(app, c, ID_RIGHT_ITEM_BASE + dagda.Object_Id(idx), "later.item", lbl, {x + 14, cur_y, w - 28, 46}, {
				fill = t.bg_card, hover = t.bg_hover, border = t.border, text = t.text_primary, corner_radius = 8, font_size = 13, align = .Left, inset = 12,
			})
			cur_y += 54
			app.right_item_count += 1
		}
	case .None, .Thread, .Search, .Admin, .New_Channel, .New_DM, .Channel_Details, .Status, .Reminders, .Scheduled, .Forward:
	}
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Desktop_App)(user_data)
	vp, has_vp := sdlhost.current_viewport()
	win := has_vp ? vp : dagda.Size{DEFAULT_WIN_W, DEFAULT_WIN_H}
	// On macOS, menu_bar = .Platform uses the native Cocoa bar (#352); on Linux/Windows,
	// the in-window bar is hidden by default for a clean edge-to-edge layout (toggleable via Ctrl+K).
	top_y := (sdlhost.menu_bar_is_native() || app.menus_hidden) ? f32(0) : sdlhost.menu_bar_height()

	sync_host_notifications_and_tray(app)

	c: Builder_Cursor
	app.inline_target_n = 0
	app.sidebar_ch_count = 0
	app.att_click_count = 0
	// Preferences Modal: reset per-frame mention handle string pool
	app.prefs.mention_handle_n = 0

	tip_n := 0
	defer {
		for i in c.ls_n ..< MAX_LABEL_STYLES {
			app.label_styles[i] = {id = max(dagda.Object_Id)}
		}
		for i in c.bs_n ..< MAX_BUTTON_STYLES {
			app.button_styles[i] = {id = max(dagda.Object_Id)}
		}
		for i in c.gr_n ..< MAX_GRAPHICS {
			app.graphics[i] = {id = max(dagda.Object_Id)}
		}
		for i in c.sel_n ..< MAX_SELECTABLE {
			app.selectable_targets[i] = max(dagda.Object_Id)
		}
		for i in c.wrap_n ..< MAX_WRAP {
			app.wrap_targets[i] = max(dagda.Object_Id)
		}
		for i in c.link_n ..< MAX_TEXT_LINKS {
			app.text_links[i] = {}
		}
		for i in c.styled_n ..< MAX_STYLED_TEXTS {
			app.styled_texts[i] = {id = max(dagda.Object_Id)}
		}
		for i in tip_n ..< MAX_TOOLTIPS {
			app.tooltips[i] = {id = max(dagda.Object_Id)}
		}
	}

	app.wrap_targets[c.wrap_n] = ID_COMPOSER_FIELD; c.wrap_n += 1
	app.wrap_targets[c.wrap_n] = ID_THREAD_FIELD;   c.wrap_n += 1

	sync.mutex_lock(&app.job_mu)
	signed_in := app.signed_in
	banner := app.status_banner
	sync.mutex_unlock(&app.job_mu)

	if !signed_in {
		app.emoji_picker_open = false
		app.emoji_picker_msg_id = ""
		app.ws_picker_open = false
		app.rail_ws_count = 0
		app.popovers[0] = {}
		app.popovers[1] = {}
		app.popovers[2] = {}
		// #32 Channel Details
		app.ch_det.notif_menu_open = false
		app.popovers[3] = {}
		app.scroll_containers[0] = {}
		build_signin_screen(app, &c, win, top_y)
		// Preferences Modal: render LAST so overlay sits on top even on sign-in screen
		if app.prefs.open {
			build_preferences_modal(app, &c, win, top_y)
		}
		return {size = win, elements = app.elements[:c.el_n]}
	}

	att_sync_dagda_images(app)

	t := app.theme
	compact := win.width < 1040

	// Determine entity count early so rail_w is known for both sidebar and vlist_measure_row.
	sync.mutex_lock(&app.client_state.mu)
	ws_total := len(app.client_state.workspaces)
	app.rail_ws_count = min(ws_total, MAX_RAIL_WORKSPACES)
	sync.mutex_unlock(&app.client_state.mu)

	rail_w := (!app.sidebar_hidden && app.rail_ws_count > 1) ? RAIL_W : f32(0)
	side_w := app.sidebar_hidden ? f32(0) : (compact ? f32(216) : SIDEBAR_W)
	side_x := rail_w
	right_w := app.right_panel != .None ? (compact ? f32(300) : RIGHT_PANEL_W) : f32(0)
	main_x := rail_w + side_w
	main_w := max(win.width - rail_w - side_w - right_w, 340)
	content_h := max(win.height - top_y, 320)

	add_rect(app, &c, ID_BG_MAIN, "workspace.bg", {main_x, top_y, main_w, content_h}, t.bg_main)

	// 0. Thin Discord-style Left Entity / Workspace Rail (shown whenever user belongs to > 1 entity).
	if rail_w > 0 {
		add_rect(app, &c, ID_BG_RAIL, "rail.bg", {0, top_y, rail_w, content_h}, t.bg_rail)
		add_rect(app, &c, ID_DIVIDER_RAIL, "rail.divider", {rail_w - 1, top_y, 1, content_h}, t.border_subtle)

		sync.mutex_lock(&app.client_state.mu)
		ry := top_y + 12
		mod_lbl := "⌘" when ODIN_OS == .Darwin else "Ctrl+"
		for wi in 0 ..< app.rail_ws_count {
			w := app.client_state.workspaces[wi]
			app.rail_ws_ids[wi] = w.id
			is_active_ws := w.id == app.client_state.active_workspace_id
			init_s := format_initials(app.rail_ws_init_bufs[wi][:], w.name)
			tile_id := ID_RAIL_WS_BASE + dagda.Object_Id(wi)
			tile_col := avatar_color_for_name(w.name)
			tile_bg := tile_col if is_active_ws else t.bg_surface
			tile_border := dagda.Color{255, 255, 255, 220} if (is_active_ws && t.is_dark) else (t.accent if is_active_ws else t.border)
			tile_txt := dagda.Color{255, 255, 255, 255} if is_active_ws else t.text_primary
			tile_r: f32 = is_active_ws ? 12 : 10
			add_button(app, &c, tile_id, "rail.workspace", init_s, {8, ry, 38, 38}, {
				fill          = tile_bg,
				hover         = tile_col,
				border        = tile_border,
				text          = tile_txt,
				corner_radius = tile_r,
				font_size     = 13,
				align         = .Center,
			})
			if is_active_ws {
				pill_col := dagda.Color{255, 255, 255, 255} if t.is_dark else t.accent
				add_rect(app, &c, ID_RAIL_BAR, "rail.active_bar", {0, ry + 7, 3, 24}, pill_col, radius = 2)
			}
			if tip_n < MAX_TOOLTIPS {
				tip_s := fmt.bprintf(app.tooltip_bufs[tip_n][:], "%s  ·  %s%d", w.name, mod_lbl, wi + 1)
				app.tooltips[tip_n] = {id = tile_id, text = tip_s}
				tip_n += 1
			}
			ry += 46
		}
		sync.mutex_unlock(&app.client_state.mu)
	}

	// 1. Left Sidebar (Discord-calm aesthetics + Slack-functional sections).
	if !app.sidebar_hidden {
		add_rect(app, &c, ID_BG_SIDEBAR, "sidebar.bg", {side_x, top_y, side_w, content_h}, t.bg_sidebar)
		add_rect(app, &c, ID_DIVIDER_LEFT, "sidebar.divider", {side_x + side_w - 1, top_y, 1, content_h}, t.border)

		sync.mutex_lock(&app.client_state.mu)
		ws_name := "Awen"
		for w in app.client_state.workspaces {
			if w.id == app.client_state.active_workspace_id {
				ws_name = w.name
				break
			}
		}
		ws_mark := format_initials(app.ws_mark_buf[:], ws_name)
		ws_conn := "Live"
		ws_col := t.online_green
		switch app.client_state.ws_status {
		case .Connected:    ws_conn = "Live";       ws_col = t.online_green
		case .Connecting:   ws_conn = "Syncing..."; ws_col = t.amber_star
		case .Disconnected: ws_conn = "Offline";    ws_col = t.danger
		}
		ws_stat_s := fmt.bprintf(app.ws_status_buf[:], "%s", ws_conn)
		has_multi_ws := len(app.client_state.workspaces) > 1
		me_display := app.client_state.me.display_name if app.client_state.me.display_name != "" else app.client_state.me.handle
		me_init_s := format_initials(app.me_init_buf[:], me_display)
		me_name_s := fmt.bprintf(app.me_name_buf[:], "%s", me_display)
		// #33 Status & Reminders
		now_me_ts := protocol.now_unix()
		me_dnd_until := app.client_state.dnd_until
		if me_dnd_until <= 0 && app.client_state.me.dnd_until > 0 {
			me_dnd_until = app.client_state.me.dnd_until
		}
		me_dnd_active := me_dnd_until > now_me_ts
		me_stat_s := format_me_card_status(
			app.me_status_buf[:],
			app.client_state.me.status_emoji,
			app.client_state.me.status_text,
			me_dnd_until,
			now_me_ts,
		)
		bm_count := len(app.client_state.bookmarks)
		th_count := len(app.client_state.threads)
		act_count := len(app.client_state.activity)
		rem_count := 0
		for rem in app.client_state.reminders {
			if rem.delivered_at == 0 {
				rem_count += 1
			}
		}
		agent_count := 0
		for a in app.client_state.actors {
			if a.kind == "agent" && a.status == "active" {
				agent_count += 1
			}
		}

		// Clickable Workspace Header (full-width .Button with no overlaid .Label so real mouse clicks always hit).
		sy := top_y + 10
		ws_btn_bg := app.ws_picker_open ? t.bg_active : t.bg_sidebar
		ws_btn_x := side_x + 8
		ws_btn_w := side_w - 16
		ws_btn_inset: f32 = 10
		if rail_w == 0 {
			// Single-entity monogram button on the left (also toggles workspace dropdown).
			add_button(app, &c, ID_WS_MARK_BG, "sidebar.ws_mark", ws_mark, {side_x + 12, sy + 2, 28, 28}, {
				fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 8, font_size = 12,
			})
			ws_btn_x = side_x + 44
			ws_btn_w = side_w - 52
			ws_btn_inset = 8
		}
		_ = has_multi_ws
		ws_hdr_max := max(int((ws_btn_w - 30) / 8), 10)
		ws_hdr_lbl := fmt.bprintf(app.ws_title_buf[:], "%s", truncate_preview(ws_name, ws_hdr_max))
		add_button(app, &c, ID_WS_DROPDOWN_BTN, "sidebar.workspace_btn", ws_hdr_lbl, {ws_btn_x, sy, ws_btn_w, 32}, {
			fill = ws_btn_bg, hover = t.bg_hover, border = ws_btn_bg, text = t.text_primary, corner_radius = 8, font_size = 14, align = .Left, inset = ws_btn_inset,
		})
		add_svg_icon(app, &c, ID_WS_CHEVRON_ICON, "sidebar.ws_chevron", IMG_ICON_CHEVRON, {side_x + side_w - 28, sy + 9, 14, 14}, t.text_secondary)
		stat_x := rail_w == 0 ? side_x + 52 : side_x + 18
		add_rect(app, &c, ID_WS_STATUS_DOT, "sidebar.ws_dot", {stat_x, sy + 37, 7, 7}, ws_col, radius = 4)
		add_label(app, &c, ID_WS_STATUS, "sidebar.ws_status", ws_stat_s, {stat_x + 11, sy + 31, max(side_x + side_w - stat_x - 20, 60), 18}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		sy += 54

		// Quiet Discord/Herdr-style "Find or jump..." quick-switcher pill (triggers Ctrl+K / Cmd+K palette).
		jump_kbd := "⌘K" when ODIN_OS == .Darwin else "Ctrl+K"
		add_button(app, &c, ID_SIDEBAR_JUMP, "sidebar.jump", "Find or jump…", {side_x + 10, sy, side_w - 20, 32}, {
			fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_muted, corner_radius = 8, font_size = 12, align = .Left, inset = 32,
		})
		add_svg_icon(app, &c, ID_SIDEBAR_JUMP_ICON, "sidebar.jump_icon", IMG_ICON_SEARCH, {side_x + 20, sy + 10, 14, 14}, t.text_muted)
		add_label(app, &c, ID_SIDEBAR_JUMP_KBD, "sidebar.jump_kbd", jump_kbd, {side_x + side_w - 60, sy + 6, 44, 20}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Right, valign = .Middle, inset = 0,
		})
		sy += 40

		// Calm monochrome navigation rows: Threads, Activity, Later, AI Agents (with crisp SVG icons).
		th_lbl := fmt.bprintf(app.nav_threads_buf[:], "Threads (%d)", th_count) if th_count > 0 else "Threads"
		act_lbl := fmt.bprintf(app.nav_activity_buf[:], "Activity (%d)", act_count) if act_count > 0 else "Activity"
		lat_lbl := fmt.bprintf(app.nav_later_buf[:], "Later (%d)", bm_count) if bm_count > 0 else "Later"
		ag_lbl := fmt.bprintf(app.nav_agents_buf[:], "AI Agents (%d)", agent_count) if agent_count > 0 else "AI Agents"

		th_bg := app.right_panel == .Threads ? t.bg_active : t.bg_sidebar
		act_bg := app.right_panel == .Activity ? t.bg_active : t.bg_sidebar
		lat_bg := app.right_panel == .Later ? t.bg_active : t.bg_sidebar
		ag_bg := (app.right_panel == .Admin && app.admin_tab == .Agents) ? t.bg_active : t.bg_sidebar
		th_fg := app.right_panel == .Threads ? t.text_primary : t.text_secondary
		act_fg := app.right_panel == .Activity ? t.text_primary : t.text_secondary
		lat_fg := app.right_panel == .Later ? t.text_primary : t.text_secondary
		ag_fg := (app.right_panel == .Admin && app.admin_tab == .Agents) ? t.text_primary : t.text_secondary

		add_button(app, &c, ID_NAV_THREADS, "nav.threads", th_lbl, {side_x + 10, sy, side_w - 20, 30}, {
			fill = th_bg, hover = t.bg_hover, border = th_bg, text = th_fg, corner_radius = 7, font_size = 13, align = .Left, inset = 34,
		})
		add_svg_icon(app, &c, ID_NAV_ICON_THREADS, "nav.threads_icon", IMG_ICON_THREADS, {side_x + 20, sy + 8, 15, 15}, th_fg)
		sy += 32
		add_button(app, &c, ID_NAV_ACTIVITY, "nav.activity", act_lbl, {side_x + 10, sy, side_w - 20, 30}, {
			fill = act_bg, hover = t.bg_hover, border = act_bg, text = act_fg, corner_radius = 7, font_size = 13, align = .Left, inset = 34,
		})
		add_svg_icon(app, &c, ID_NAV_ICON_ACTIVITY, "nav.activity_icon", IMG_ICON_ACTIVITY, {side_x + 20, sy + 8, 15, 15}, act_fg)
		sy += 32
		add_button(app, &c, ID_NAV_LATER, "nav.later", lat_lbl, {side_x + 10, sy, side_w - 20, 30}, {
			fill = lat_bg, hover = t.bg_hover, border = lat_bg, text = lat_fg, corner_radius = 7, font_size = 13, align = .Left, inset = 34,
		})
		add_svg_icon(app, &c, ID_NAV_ICON_LATER, "nav.later_icon", IMG_ICON_LATER, {side_x + 20, sy + 8, 15, 15}, lat_fg)
		sy += 32
		// #33 Status & Reminders
		rem_lbl := fmt.bprintf(app.sr.nav_rem_buf[:], "Reminders (%d)", rem_count) if rem_count > 0 else "Reminders"
		rem_bg := app.right_panel == .Reminders ? t.bg_active : t.bg_sidebar
		rem_fg := app.right_panel == .Reminders ? t.text_primary : t.text_secondary
		add_button(app, &c, ID_NAV_REMINDERS, "nav.reminders", rem_lbl, {side_x + 10, sy, side_w - 20, 30}, {
			fill = rem_bg, hover = t.bg_hover, border = rem_bg, text = rem_fg, corner_radius = 7, font_size = 13, align = .Left, inset = 34,
		})
		add_svg_icon(app, &c, ID_NAV_ICON_REMINDERS, "nav.reminders_icon", IMG_ICON_CLOCK, {side_x + 20, sy + 8, 15, 15}, rem_fg)
		sy += 32
		add_button(app, &c, ID_NAV_AGENTS, "nav.agents", ag_lbl, {side_x + 10, sy, side_w - 20, 30}, {
			fill = ag_bg, hover = t.bg_hover, border = ag_bg, text = ag_fg, corner_radius = 7, font_size = 13, align = .Left, inset = 34,
		})
		add_svg_icon(app, &c, ID_NAV_ICON_AGENTS, "nav.agents_icon", IMG_ICON_BOT, {side_x + 20, sy + 8, 15, 15}, ag_fg)
		sy += 38

		max_sy := win.height - 74

		emit_sidebar_ch := proc(
			app: ^Desktop_App,
			c: ^Builder_Cursor,
			ch: protocol.Channel,
			sy: ^f32,
			side_x, side_w, max_sy: f32,
			is_starred: bool,
		) {
			if app.sidebar_ch_count >= MAX_SIDEBAR_CHANNELS || sy^ + 30 > max_sy {
				return
			}
			t := app.theme
			slot := app.sidebar_ch_count
			app.sidebar_ch_ids[slot] = ch.id
			app.sidebar_ch_count += 1

			is_active := ch.id == app.client_state.active_channel_id
			is_dm := ch.kind == "dm" || ch.kind == "group_dm"
			is_private := ch.kind == "private"
			unread := app.client_state.unread_by_channel[ch.id]
			muted := app.client_state.notif_level_by_channel[ch.id] == "muted"
			txt_col := t.text_primary if (is_active || unread > 0) else (t.text_muted if muted else t.text_secondary)
			row_bg := is_active ? t.bg_active : t.bg_sidebar

			lbl: string
			btn_inset: f32 = 12
			mute_sfx := " · muted" if muted else ""
			// #34 Search, Schedule, Forward & Drafts
			draft_mark := "  ✎" if (!is_active && has_channel_draft(app, ch.id)) else ""
			if is_dm {
				lbl = fmt.bprintf(app.sidebar_ch_labels[slot][:], "%s%s%s", ch.name, mute_sfx, draft_mark)
				btn_inset = 38
			} else if is_private {
				lbl = fmt.bprintf(app.sidebar_ch_labels[slot][:], "%s%s%s", ch.name, mute_sfx, draft_mark)
				btn_inset = 32
			} else {
				star_p := "★ " if is_starred else ""
				lbl = fmt.bprintf(app.sidebar_ch_labels[slot][:], "%s#  %s%s%s", star_p, ch.name, mute_sfx, draft_mark)
			}

			add_button(app, c, ID_SIDEBAR_CH_BASE + dagda.Object_Id(slot), "sidebar.channel", lbl, {side_x + 10, sy^, side_w - 20, 30}, {
				fill          = row_bg,
				hover         = t.bg_hover,
				border        = row_bg,
				text          = txt_col,
				corner_radius = 7,
				font_size     = 13,
				align         = .Left,
				inset         = btn_inset,
			})
			if is_active {
				add_rect(app, c, ID_ACTIVE_CH_BAR, "sidebar.active_bar", {side_x + 10, sy^ + 5, 3, 20}, t.accent, radius = 2)
			}
			if is_private {
				add_svg_icon(app, c, ID_SIDEBAR_LOCK_BASE + dagda.Object_Id(slot), "sidebar.lock", IMG_ICON_LOCK, {side_x + 20, sy^ + 9, 13, 13}, txt_col)
			} else if is_dm {
				peer_on := false
				for a in app.client_state.actors {
					if a.id != app.client_state.me.id && (a.display_name == ch.name || a.handle == ch.name) {
						peer_on = app.client_state.online_actor_ids[a.id]
						break
					}
				}
				dm_init := format_initials(app.sidebar_dm_init_bufs[slot][:], ch.name)
				add_rect(app, c, ID_SIDEBAR_AV_BG_BASE + dagda.Object_Id(slot), "sidebar.dm_av", {side_x + 18, sy^ + 5, 20, 20}, avatar_color_for_name(ch.name), radius = 10)
				add_label(app, c, ID_SIDEBAR_AV_TXT_BASE + dagda.Object_Id(slot), "sidebar.dm_init", dm_init, {side_x + 18, sy^ + 4, 20, 20}, {
					box = .None, color = {255, 255, 255, 255}, font_size = 9, align = .Center, valign = .Middle, inset = 0,
				})
				dot_col := t.online_green if peer_on else t.text_muted
				add_rect(app, c, ID_SIDEBAR_DOT_BASE + dagda.Object_Id(slot), "sidebar.dm_dot", {side_x + 31, sy^ + 18, 8, 8}, dot_col, row_bg, 1.5, 4)
			}

			// Right-aligned Slack-style unread count pill.
			if unread > 0 && !muted {
				u_s := fmt.bprintf(app.sidebar_unread_bufs[slot][:], "%d", unread)
				u_w := max(math.ceil(sdlhost.measure_text(u_s, 11).width) + 12, 22)
				ux := side_x + side_w - 16 - u_w
				add_rect(app, c, ID_SIDEBAR_UNREAD_BASE + dagda.Object_Id(slot * 2), "sidebar.unread_bg", {ux, sy^ + 6, u_w, 18}, t.accent, radius = 9)
				add_label(app, c, ID_SIDEBAR_UNREAD_BASE + dagda.Object_Id(slot * 2 + 1), "sidebar.unread_txt", u_s, {ux, sy^ + 5, u_w, 19}, {
					box = .None, color = {255, 255, 255, 255}, font_size = 11, align = .Center, valign = .Middle, inset = 0,
				})
			}
			sy^ += 32
		}

		// Starred section.
		has_starred := false
		for ch in app.client_state.channels {
			if app.client_state.starred_channel_ids[ch.id] {
				has_starred = true
				break
			}
		}
		if has_starred && sy + 52 < max_sy {
			add_label(app, &c, ID_SECTION_STARRED, "sidebar.section", "STARRED", {side_x + 16, sy, side_w - 32, 20}, {
				box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
			sy += 22
			for ch in app.client_state.channels {
				if app.client_state.starred_channel_ids[ch.id] {
					emit_sidebar_ch(app, &c, ch, &sy, side_x, side_w, max_sy, true)
				}
			}
			sy += 10
		}

		// Channels section (with subtle Discord/Slack-style "+" quick-create button).
		if sy + 32 < max_sy {
			add_label(app, &c, ID_SECTION_CHANNELS, "sidebar.section", "CHANNELS", {side_x + 16, sy, side_w - 50, 20}, {
				box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
			new_ch_active := app.right_panel == .New_Channel
			new_ch_bg := new_ch_active ? t.bg_active : t.bg_sidebar
			add_button(app, &c, ID_BTN_NEW_CH, "sidebar.new_channel", "+", {side_x + side_w - 32, sy - 1, 22, 22}, {
				fill = new_ch_bg, hover = t.bg_hover, border = new_ch_bg, text = new_ch_active ? t.text_primary : t.text_muted, corner_radius = 5, font_size = 14,
			})
			if tip_n < MAX_TOOLTIPS {
				app.tooltips[tip_n] = {id = ID_BTN_NEW_CH, text = "Create Channel"}
				tip_n += 1
			}
			sy += 22
			for ch in app.client_state.channels {
				if ch.kind != "dm" && ch.kind != "group_dm" && !app.client_state.starred_channel_ids[ch.id] {
					emit_sidebar_ch(app, &c, ch, &sy, side_x, side_w, max_sy, false)
				}
			}
			sy += 10
		}

		// Direct Messages section (always shown with "+" button so starting a DM is 1 click away).
		if sy + 26 < max_sy {
			add_label(app, &c, ID_SECTION_DMS, "sidebar.section", "DIRECT MESSAGES", {side_x + 16, sy, side_w - 50, 20}, {
				box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
			new_dm_active := app.right_panel == .New_DM
			new_dm_bg := new_dm_active ? t.bg_active : t.bg_sidebar
			add_button(app, &c, ID_BTN_NEW_DM, "sidebar.new_dm", "+", {side_x + side_w - 32, sy - 1, 22, 22}, {
				fill = new_dm_bg, hover = t.bg_hover, border = new_dm_bg, text = new_dm_active ? t.text_primary : t.text_muted, corner_radius = 5, font_size = 14,
			})
			if tip_n < MAX_TOOLTIPS {
				app.tooltips[tip_n] = {id = ID_BTN_NEW_DM, text = "New Direct Message"}
				tip_n += 1
			}
			sy += 22
			for ch in app.client_state.channels {
				if (ch.kind == "dm" || ch.kind == "group_dm") && !app.client_state.starred_channel_ids[ch.id] {
					emit_sidebar_ch(app, &c, ch, &sy, side_x, side_w, max_sy, false)
				}
			}
		}
		sync.mutex_unlock(&app.client_state.mu)

		// #33 Status & Reminders: Clickable bottom current-user profile card -> Status & DND panel.
		// All interactive text/avatar regions are .Button elements (never .Label over .Button)
		// so real mouse clicks anywhere on the card trigger Status & Do Not Disturb.
		me_y := win.height - 64
		me_active := app.right_panel == .Status
		me_card_bg := me_active ? t.bg_active : t.bg_surface
		me_card_border := me_active ? t.accent : t.border
		add_button(app, &c, ID_ME_PILL_BG, "sidebar.me_card", "", {side_x + 10, me_y, side_w - 20, 50}, {
			fill          = me_card_bg,
			hover         = t.bg_hover,
			border        = me_card_border,
			text          = t.text_primary,
			corner_radius = 10,
			font_size     = 13,
		})
		if tip_n < MAX_TOOLTIPS {
			app.tooltips[tip_n] = {id = ID_ME_PILL_BG, text = "Set Status & Do Not Disturb"}
			tip_n += 1
		}
		me_av_col := avatar_color_for_name(me_display)
		add_button(app, &c, ID_ME_AVATAR_BG, "sidebar.me_avatar", me_init_s, {side_x + 18, me_y + 10, 30, 30}, {
			fill          = me_av_col,
			hover         = me_av_col,
			border        = me_av_col,
			text          = {255, 255, 255, 255},
			corner_radius = 15,
			font_size     = 12,
			align         = .Center,
		})
		me_dot_col := t.amber_star if me_dnd_active else t.online_green
		add_rect(app, &c, ID_ME_DOT, "sidebar.me_dot", {side_x + 39, me_y + 31, 10, 10}, me_dot_col, me_card_bg, 2, 5)
		clear_col := dagda.Color{0, 0, 0, 0}
		add_button(app, &c, ID_ME_NAME, "sidebar.me_name", me_name_s, {side_x + 56, me_y + 6, side_w - 102, 20}, {
			fill          = clear_col,
			hover         = clear_col,
			border        = clear_col,
			text          = t.text_primary,
			corner_radius = 4,
			font_size     = 13,
			align         = .Left,
			inset         = 0,
		})
		add_button(app, &c, ID_ME_STATUS, "sidebar.me_status", me_stat_s, {side_x + 56, me_y + 26, side_w - 102, 18}, {
			fill          = clear_col,
			hover         = clear_col,
			border        = clear_col,
			text          = me_dnd_active ? t.amber_star : t.text_muted,
			corner_radius = 4,
			font_size     = 11,
			align         = .Left,
			inset         = 0,
		})
		// Preferences Modal: crisp monochrome SVG gear icon drawn FIRST, then transparent
		// clickable .Button ON TOP (per Dagda hit-testing: never draw .Image/.Label over .Button).
		gear_x := side_x + side_w - 40
		gear_y := me_y + 12
		add_svg_icon(app, &c, ID_PREFS_ME_GEAR_ICON, "sidebar.preferences_icon", IMG_ICON_GEAR, {gear_x + 5, gear_y + 5, 16, 16}, app.prefs.open ? t.accent_hover : t.text_secondary)
		gear_hover := dagda.Color{255, 255, 255, 20} if t.is_dark else dagda.Color{15, 23, 42, 16}
		gear_fill := dagda.Color{99, 102, 241, 44} if app.prefs.open else clear_col
		add_button(app, &c, ID_PREFS_ME_GEAR_BTN, "sidebar.preferences_btn", "", {gear_x, gear_y, 26, 26}, {
			fill          = gear_fill,
			hover         = gear_hover,
			border        = app.prefs.open ? t.accent : clear_col,
			text          = clear_col,
			corner_radius = 6,
			font_size     = 12,
			align         = .Center,
		})
		if tip_n < MAX_TOOLTIPS {
			app.tooltips[tip_n] = {id = ID_PREFS_ME_GEAR_BTN, text = "Preferences (⌘,)" when ODIN_OS == .Darwin else "Preferences (Ctrl+,)"}
			tip_n += 1
		}
	}

	// 2. Active channel snapshot & header.
	active_ch, has_active, has_more, unread_div_row := snapshot_timeline(app)
	is_starred := false
	typing_txt := ""
	my_id := ""
	if has_active {
		typer_ids := client.state_active_typers(&app.client_state, active_ch.id, protocol.now_unix(), context.temp_allocator)
		sync.mutex_lock(&app.client_state.mu)
		is_starred = app.client_state.starred_channel_ids[active_ch.id]
		if app.client_state.has_me && app.client_state.me.id != "" {
			my_id = strings.clone(app.client_state.me.id, context.temp_allocator)
		}
		if len(typer_ids) > 0 {
			name_mode := prefs_name_display(app)
			names := make([dynamic]string, 0, len(typer_ids), context.temp_allocator)
			for tid in typer_ids {
				tname := tid
				for a in app.client_state.actors {
					if a.id == tid {
						tname = format_actor_label_for_prefs(name_mode, a.display_name, a.handle, context.temp_allocator)
						break
					}
				}
				append(&names, tname)
			}
			if len(names) == 1 {
				typing_txt = fmt.bprintf(app.typing_buf[:], "%s is typing...", names[0])
			} else if len(names) == 2 {
				typing_txt = fmt.bprintf(app.typing_buf[:], "%s, %s are typing...", names[0], names[1])
			} else if len(names) == 3 {
				typing_txt = fmt.bprintf(app.typing_buf[:], "%s, %s, %s are typing...", names[0], names[1], names[2])
			} else if len(names) > 3 {
				typing_txt = fmt.bprintf(app.typing_buf[:], "%s, %s and %d others are typing...", names[0], names[1], len(names) - 2)
			}
		}
		sync.mutex_unlock(&app.client_state.mu)
	} else {
		sync.mutex_lock(&app.client_state.mu)
		if app.client_state.has_me && app.client_state.me.id != "" {
			my_id = strings.clone(app.client_state.me.id, context.temp_allocator)
		}
		sync.mutex_unlock(&app.client_state.mu)
	}

	// Auto-cancel inline edit mode if the target message disappeared (channel switch or remote delete).
	if app.editing_msg_id != "" {
		still_present := has_active && app.editing_channel_id == active_ch.id && (stable_row_id_for_msg(app.editing_msg_id) in app.timeline_id_to_idx)
		if !still_present {
			app.editing_msg_id = ""
			app.editing_channel_id = ""
			app.composer_text = string(app.composer_buf[:0])
			app.composer_caret = 0
		}
	}
	// #34 Search, Schedule, Forward & Drafts: auto-save/restore unsent channel & thread drafts.
	{
		sync.mutex_lock(&app.client_state.mu)
		active_th := strings.clone(app.client_state.active_thread_root_id, context.temp_allocator)
		sync.mutex_unlock(&app.client_state.mu)
		sync_drafts_for_active_context(app, has_active ? active_ch.id : "", active_th)
	}

	add_rect(app, &c, ID_BG_HEADER, "header.bg", {main_x, top_y, main_w, HEADER_H}, t.bg_header)
	add_rect(app, &c, ID_DIVIDER_HEADER, "header.divider", {main_x, top_y + HEADER_H - 1, main_w, 1}, t.border)

	// Header action buttons (clean right-aligned Notifs / Details / Pins / Search / Jam; Star lives left next to channel title like Slack).
	bx := main_x + main_w - 16
	bx -= 54
	add_button(app, &c, ID_BTN_JAM, "header.jam", "Jam", {bx, top_y + 14, 54, 30}, {
		fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 8, font_size = 13,
	})
	bx -= 68
	add_button(app, &c, ID_BTN_SEARCH, "header.search", "Search", {bx, top_y + 14, 62, 30}, {
		fill = app.right_panel == .Search ? t.bg_active : t.bg_surface, hover = t.bg_hover, border = t.border,
		text = t.text_primary, corner_radius = 8, font_size = 13,
	})
	bx -= 54
	add_button(app, &c, ID_BTN_PINS, "header.pins", "Pins", {bx, top_y + 14, 48, 30}, {
		fill = app.right_panel == .Pins ? t.bg_active : t.bg_surface, hover = t.bg_hover, border = t.border,
		text = t.text_primary, corner_radius = 8, font_size = 13,
	})
	// #32 Channel Details
	bx = build_channel_header_extras(app, &c, bx, top_y, active_ch, has_active, &tip_n)

	add_button(app, &c, ID_BTN_STAR, "header.star", is_starred ? "★" : "☆", {main_x + 12, top_y + 7, 26, 26}, {
		fill = t.bg_header, hover = t.bg_hover, border = t.bg_header,
		text = is_starred ? t.amber_star : t.text_muted, corner_radius = 6, font_size = 15,
	})
	hdr_text_x := main_x + 42
	hdr_text_w := max(bx - hdr_text_x - 10, 96)
	is_active_dm := has_active && (active_ch.kind == "dm" || active_ch.kind == "group_dm")
	ch_hdr := fmt.bprintf(app.ch_title_buf[:], is_active_dm ? "%s" : "# %s", has_active ? active_ch.name : "general")
	ch_top := fmt.bprintf(app.ch_topic_buf[:], "%s", has_active ? truncate_preview(active_ch.topic, int(hdr_text_w / 7)) : "")
	title_w := clamp(math.ceil(sdlhost.measure_text(ch_hdr, 16).width) + 16, 72, hdr_text_w)
	add_button(app, &c, ID_CH_TITLE, "channel.title", ch_hdr, {hdr_text_x - 4, top_y + 6, title_w, 26}, {
		fill = t.bg_header, hover = t.bg_hover, border = t.bg_header,
		text = t.text_primary, corner_radius = 6, font_size = 16, align = .Left, inset = 4,
	})
	if ch_top != "" {
		add_label(app, &c, ID_CH_TOPIC, "channel.topic", ch_top, {hdr_text_x, top_y + 33, hdr_text_w, 20}, {
			box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
	}

	// Optional status toast bar or Load Older bar.
	tl_top := top_y + HEADER_H
	if banner != "" {
		add_rect(app, &c, ID_TOAST_BAR, "status.bar", {main_x + 16, tl_top + 6, main_w - 32, 26}, t.accent_soft, t.accent, 1, 7)
		add_label(app, &c, ID_TOAST_LABEL, "status.text", banner, {main_x + 26, tl_top + 6, main_w - 52, 26}, {
			box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		tl_top += 36
	}
	if has_more {
		add_button(app, &c, ID_BTN_LOAD_OLDER, "timeline.load_older", "Load older messages ↑", {main_x + math.floor((main_w - 190) / 2), tl_top + 6, 190, 26}, {
			fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_secondary, corner_radius = 13, font_size = 12,
		})
		tl_top += 36
	}

	// 3. Variable-Height Virtualized Message Timeline (#340, #339, #341, #342).
	typing_h: f32 = len(typing_txt) > 0 ? 22 : 0
	is_editing := app.editing_msg_id != ""
	edit_bar_h: f32 = is_editing ? EDIT_BANNER_H : 0
	active_cid := has_active ? active_ch.id : ""
	pending_n := pending_attachments_count_for_channel(app, active_cid)
	pending_h := pending_n > 0 ? PENDING_BAR_H : f32(0)

	tl_vp := dagda.Rect{
		x      = main_x + 8,
		y      = tl_top + 4,
		width  = main_w - 16,
		height = max(win.height - COMPOSER_H - edit_bar_h - pending_h - typing_h - tl_top - 10, 120),
	}

	is_compact_density := prefs_density(app) == .Compact
	vspec := dagda.Virtual_List_Spec{
		row_count            = len(app.timeline_items),
		row_index_of         = vlist_row_index,
		row_id_of            = vlist_row_id,
		row_lookup_data      = app,
		estimated_row_height = is_compact_density ? f32(32) : f32(88),
		measure_row          = vlist_measure_row,
		measure_data         = app,
		pin_to_bottom        = true,
		anchor_on_prepend    = true,
	}

	row_w := max(tl_vp.width - 16, 220)
	if (app.last_timeline_w > 0 && math.abs(row_w - app.last_timeline_w) > 1) || unread_div_row != app.last_unread_div_row {
		sdlhost.scroll_invalidate_all(ID_SCROLL_TIMELINE)
	}
	app.last_timeline_w = row_w
	app.last_unread_div_row = unread_div_row

	// Re-measure any row whose reaction/thread footer appeared or disappeared.
	for item, idx in app.timeline_items {
		has_footer := item.msg.reply_count > 0 || item.rx_count > 0
		if prev, had := app.timeline_row_had_footer[item.row_id]; had && prev != has_footer {
			sdlhost.scroll_invalidate_row(ID_SCROLL_TIMELINE, idx)
		}
		app.timeline_row_had_footer[item.row_id] = has_footer
	}

	vis := sdlhost.scroll_virtual_rows(ID_SCROLL_TIMELINE, tl_vp.height, vspec, overscan = 1)
	vis_n := min(vis.count, MAX_VISIBLE_MSGS)
	pinned := sdlhost.scroll_is_pinned(ID_SCROLL_TIMELINE)
	if pinned {
		app.unread_below = 0
	} else if len(app.timeline_items) > app.last_msg_count {
		app.unread_below += len(app.timeline_items) - app.last_msg_count
	}
	app.last_msg_count = len(app.timeline_items)

	child_n := 0

	if len(app.timeline_items) == 0 {
		add_label(app, &c, ID_EMPTY_STATE, "timeline.empty", "No messages in this channel yet. Say hello below!", {tl_vp.x + 20, tl_vp.y + 24, tl_vp.width - 40, 28}, {
			box = .None, color = t.text_muted, font_size = 14, align = .Left, valign = .Middle, inset = 0,
		})
	}

	emoji_anchor_id := dagda.Object_Id(0)

	for i in 0 ..< vis_n {
		row_idx := vis.first + i
		if row_idx < 0 || row_idx >= len(app.timeline_items) {
			continue
		}
		item := app.timeline_items[row_idx]
		y, h := sdlhost.scroll_row_metrics(ID_SCROLL_TIMELINE, row_idx, 88)
		rb := &app.row_bufs[i]
		rb.msg_id = item.msg.id
		rb.channel_id = item.msg.channel_id
		rb.rx_pill_count = 0
		rb.thread_btn_id = 0

		row_id := item.row_id
		base := ID_MSG_CARD_BASE + dagda.Object_Id(i * 12)
		pin_stripe_id := base + 0
		avatar_bg_id  := base + 1
		avatar_txt_id := base + 2
		dot_id        := base + 3
		author_id     := base + 4
		meta_id       := base + 5
		body_id       := base + 6
		unfurl_bg_id  := base + 7
		unfurl_bar_id := base + 8
		unfurl_txt_id := base + 9
		hairline_id   := base + 11

		is_own := my_id != "" && item.msg.author_id == my_id
		rb.reply_btn_id = ID_MSG_ACTION_BASE + dagda.Object_Id(i * 4 + 0)
		rb.pin_btn_id = ID_MSG_ACTION_BASE + dagda.Object_Id(i * 4 + 1)
		rb.save_btn_id = ID_MSG_ACTION_BASE + dagda.Object_Id(i * 4 + 2)
		rb.react_btn_id = ID_MSG_ACTION_BASE + dagda.Object_Id(i * 4 + 3)
		rb.edit_btn_id = is_own ? (ID_MSG_EDIT_BASE + dagda.Object_Id(i)) : 0
		rb.del_btn_id = is_own ? (ID_MSG_DEL_BASE + dagda.Object_Id(i)) : 0
		// #34 Search, Schedule, Forward & Drafts
		rb.fwd_btn_id = ID_MSG_FWD_BASE + dagda.Object_Id(i)
		rb.link_btn_id = ID_MSG_LINK_BASE + dagda.Object_Id(i)

		msg_y := y
		msg_h := h
		if len(item.date_label) > 0 {
			date_s := fmt.bprintf(rb.date_buf[:], "%s", item.date_label)
			date_w := math.ceil(sdlhost.measure_text(date_s, 11).width) + 22
			date_x := math.floor((row_w - date_w) / 2)
			dline_y := msg_y + 13
			dleft_w := max(date_x - 18, 12)
			dright_x := date_x + date_w + 4
			dright_w := max(row_w - dright_x - 14, 12)
			dbase := ID_DATE_DIV_BASE + dagda.Object_Id(i * 3)
			add_rect(app, &c, dbase + 0, "timeline.date_div_l", {14, dline_y, dleft_w, 1}, t.border_subtle)
			append_scroll_child(app, &child_n, dbase + 0)
			add_label(app, &c, dbase + 1, "timeline.date_div_lbl", date_s, {date_x, msg_y + 4, date_w, 19}, {
				box = .None, color = t.text_muted, font_size = 11, align = .Center, valign = .Middle, inset = 0,
			})
			append_scroll_child(app, &child_n, dbase + 1)
			add_rect(app, &c, dbase + 2, "timeline.date_div_r", {dright_x, dline_y, dright_w, 1}, t.border_subtle)
			append_scroll_child(app, &child_n, dbase + 2)
			msg_y += DATE_DIV_H
			msg_h = max(msg_h - DATE_DIV_H, 34)
		}
		if item.show_unread_divider {
			div_txt := "New messages"
			div_w := math.ceil(sdlhost.measure_text(div_txt, 11).width) + 18
			div_x := math.floor((row_w - div_w) / 2)
			line_y := msg_y + 12
			left_w := max(div_x - 18, 12)
			right_x := div_x + div_w + 4
			right_w := max(row_w - right_x - 14, 12)
			add_rect(app, &c, ID_UNREAD_DIV_L, "timeline.unread_div_l", {14, line_y, left_w, 1}, t.danger)
			append_scroll_child(app, &child_n, ID_UNREAD_DIV_L)
			add_label(app, &c, ID_UNREAD_DIV_LBL, "timeline.unread_div_lbl", div_txt, {div_x, msg_y + 3, div_w, 18}, {
				box = .None, color = t.danger, font_size = 11, align = .Center, valign = .Middle, inset = 0,
			})
			append_scroll_child(app, &child_n, ID_UNREAD_DIV_LBL)
			add_rect(app, &c, ID_UNREAD_DIV_R, "timeline.unread_div_r", {right_x, line_y, right_w, 1}, t.danger)
			append_scroll_child(app, &child_n, ID_UNREAD_DIV_R)
			msg_y += UNREAD_DIV_H
			msg_h = max(msg_h - UNREAD_DIV_H, 34)
		}

		// Airy Slack/Ando row background (subtle warm tint for pinned messages, clean bg_main otherwise).
		row_bg := t.bg_main
		if item.is_pinned {
			row_bg = t.is_dark ? dagda.Color{27, 29, 39, 255} : dagda.Color{254, 252, 243, 255}
		}
		min_row_h: f32 = is_compact_density ? 26 : (item.grouped ? 32 : 64)
		add_rect(app, &c, row_id, "message.row", {0, msg_y, row_w, max(msg_h - 1, min_row_h)}, row_bg, radius = item.is_pinned ? 8 : 0)
		append_scroll_child(app, &child_n, row_id)

		if item.is_pinned {
			add_rect(app, &c, pin_stripe_id, "message.pin_stripe", {0, msg_y + 4, 3, max(msg_h - 10, 20)}, t.amber_star, radius = 2)
			append_scroll_child(app, &child_n, pin_stripe_id)
		}

		time_fmt := prefs_time_format(app)
		ts_tmp: [24]u8
		ts_str := format_unix_hhmm(ts_tmp[:], item.msg.created_at, time_fmt)

		content_x: f32 = 60
		content_w := max(row_w - content_x - 16, 160)
		compact_body_x: f32 = content_x
		compact_body_w: f32 = content_w

		if is_compact_density {
			// Preferences Modal: Slack Compact single-line layout (timestamp  Author  body)
			c_time_w, c_author_x, c_author_w, c_body_x, c_body_w := compact_row_geometry(item.author, row_w, time_fmt, is_own)
			content_x = c_author_x
			content_w = max(row_w - content_x - 16, 160)
			compact_body_x = c_body_x
			compact_body_w = c_body_w

			meta_s := fmt.bprintf(rb.meta_buf[:], "%s", ts_str)
			add_label(app, &c, meta_id, "message.compact_time", meta_s, {12, msg_y + 4, c_time_w, 20}, {
				box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
			append_scroll_child(app, &child_n, meta_id)

			author_disp := item.author
			raw_aw := math.ceil(sdlhost.measure_text(author_disp, 13).width * 1.10) + 6
			if raw_aw > c_author_w && len(author_disp) > 4 {
				cut := max(int(c_author_w / 7.8), 4)
				for cut > 3 {
					cand := truncate_preview(author_disp, cut, context.temp_allocator)
					cw := math.ceil(sdlhost.measure_text(cand, 13).width * 1.10) + 6
					if cw <= c_author_w || cut <= 4 {
						author_disp = cand
						break
					}
					cut -= 1
				}
			}
			author_s := fmt.bprintf(rb.author_buf[:], "%s", author_disp)
			add_label(app, &c, author_id, "message.author", author_s, {c_author_x - 16, msg_y + 2, c_author_w + 32, 24}, {
				box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
			}, rich = true)
			append_scroll_child(app, &child_n, author_id)
			if len(author_s) > 0 && c.styled_n < MAX_STYLED_TEXTS {
				rb.author_span[0] = {start = 0, end = len(author_s), style = {bold = true, color = t.text_primary}}
				app.styled_texts[c.styled_n] = {id = author_id, spans = rb.author_span[:]}
				c.styled_n += 1
			}
		} else if item.grouped {
			// Compact Slack-style grouped continuation row: muted left-gutter timestamp, no repeated avatar/author.
			meta_s := fmt.bprintf(rb.meta_buf[:], "%s", ts_str)
			add_label(app, &c, meta_id, "message.gutter_time", meta_s, {6, msg_y + 4, 48, 18}, {
				box = .None, color = t.text_muted, font_size = 10, align = .Right, valign = .Middle, inset = 0,
			})
			append_scroll_child(app, &child_n, meta_id)
		} else {
			// 34x34 circular author avatar + overlapping online green dot.
			av_x: f32 = 14
			av_y := msg_y + 11
			init_s := format_initials(rb.initials_buf[:], strings.trim_prefix(item.author, "@"))
			add_rect(app, &c, avatar_bg_id, "message.avatar", {av_x, av_y, 34, 34}, avatar_color_for_name(item.author), radius = 17)
			append_scroll_child(app, &child_n, avatar_bg_id)
			add_label(app, &c, avatar_txt_id, "message.initials", init_s, {av_x, av_y - 1, 34, 34}, {
				box = .None, color = {255, 255, 255, 255}, font_size = 13, align = .Center, valign = .Middle, inset = 0,
			})
			append_scroll_child(app, &child_n, avatar_txt_id)
			if item.online {
				add_rect(app, &c, dot_id, "message.presence", {av_x + 24, av_y + 24, 10, 10}, t.online_green, row_bg, 2, 5)
				append_scroll_child(app, &child_n, dot_id)
			}

			// Bold author name + dynamically positioned timestamp right next to it.
			// #34 Search, Schedule, Forward & Drafts
			actions_reserve := message_actions_reserve(row_w, is_own)
			header_right := row_w - actions_reserve
			max_author_w := max(header_right - content_x - 46, 52)
			author_disp := item.author
			bold_w := math.ceil(sdlhost.measure_text(author_disp, 14).width * 1.12) + 8
			if bold_w > max_author_w && len(author_disp) > 4 {
				cut := max(int(max_author_w / 8.5), 4)
				for cut > 3 {
					cand := truncate_preview(author_disp, cut, context.temp_allocator)
					cw := math.ceil(sdlhost.measure_text(cand, 14).width * 1.12) + 8
					if cw <= max_author_w || cut <= 4 {
						author_disp = cand
						bold_w = cw
						break
					}
					cut -= 1
				}
			}
			author_s := fmt.bprintf(rb.author_buf[:], "%s", author_disp)
			author_w := min(bold_w, max_author_w)
			add_label(app, &c, author_id, "message.author", author_s, {content_x - 16, msg_y + 7, author_w + 32, 24}, {
				box = .None, color = t.text_primary, font_size = 14, align = .Left, valign = .Middle, inset = 0,
			}, rich = true)
			append_scroll_child(app, &child_n, author_id)
			if len(author_s) > 0 && c.styled_n < MAX_STYLED_TEXTS {
				rb.author_span[0] = {start = 0, end = len(author_s), style = {bold = true, color = t.text_primary}}
				app.styled_texts[c.styled_n] = {id = author_id, spans = rb.author_span[:]}
				c.styled_n += 1
			}

			edited_s := " · edited" if item.msg.edited_at > 0 else ""
			pin_s := " · 📌 Pinned" if item.is_pinned else ""
			bcast_s := " · also in thread" if item.msg.also_send_to_channel else ""
			meta_s := fmt.bprintf(rb.meta_buf[:], "%s%s%s%s", ts_str, edited_s, pin_s, bcast_s)
			meta_x := content_x + author_w + 2
			meta_w := max(header_right - meta_x, 0)
			if meta_w >= 28 {
				add_label(app, &c, meta_id, "message.meta", meta_s, {meta_x, msg_y + 10, meta_w, 20}, {
					box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
				})
				append_scroll_child(app, &child_n, meta_id)
			}
		}

		// Quiet borderless message action pills at top-right (#34 includes compact Fwd & Link).
		act_y := msg_y + ((item.grouped || is_compact_density) ? f32(3) : f32(8))
		tight_acts := row_w < 500
		act_fs: f32 = tight_acts ? 10 : 11
		ax := row_w - 10

		react_w: f32 = tight_acts ? 24 : 26
		ax -= react_w + 2
		react_open := app.emoji_picker_open && app.emoji_picker_msg_id == item.msg.id
		if react_open {
			emoji_anchor_id = rb.react_btn_id
		}
		react_bg := react_open ? t.accent_soft : row_bg
		add_button(app, &c, rb.react_btn_id, "message.react", "😀", {ax, act_y, react_w, 22}, {
			fill = react_bg, hover = t.bg_hover, border = react_open ? t.accent : react_bg, text = t.text_secondary, corner_radius = 6, font_size = tight_acts ? 12 : 13,
		})
		append_scroll_child(app, &child_n, rb.react_btn_id)

		// #34 Search, Schedule, Forward & Drafts: Link & Fwd actions
		link_w: f32 = tight_acts ? 28 : 34
		ax -= link_w + 2
		add_button(app, &c, rb.link_btn_id, "message.link", "Link", {ax, act_y, link_w, 22}, {
			fill = row_bg, hover = t.bg_hover, border = row_bg, text = t.text_muted, corner_radius = 6, font_size = act_fs,
		})
		append_scroll_child(app, &child_n, rb.link_btn_id)

		fwd_w: f32 = tight_acts ? 28 : 34
		ax -= fwd_w + 2
		fwd_active := app.right_panel == .Forward && app.fwd_msg_id == item.msg.id
		fwd_bg := fwd_active ? t.accent_soft : row_bg
		add_button(app, &c, rb.fwd_btn_id, "message.forward", "Fwd", {ax, act_y, fwd_w, 22}, {
			fill = fwd_bg, hover = t.bg_hover, border = fwd_bg, text = fwd_active ? t.accent_hover : t.text_muted, corner_radius = 6, font_size = act_fs,
		})
		append_scroll_child(app, &child_n, rb.fwd_btn_id)

		save_w: f32 = tight_acts ? 32 : 42
		ax -= save_w + 2
		save_bg := item.is_saved ? t.accent_soft : row_bg
		save_lbl := ("Saved" if !tight_acts else "Sav") if item.is_saved else "Save"
		add_button(app, &c, rb.save_btn_id, "message.save", save_lbl, {ax, act_y, save_w, 22}, {
			fill = save_bg, hover = t.bg_hover, border = save_bg, text = item.is_saved ? t.accent_hover : t.text_muted, corner_radius = 6, font_size = act_fs,
		})
		append_scroll_child(app, &child_n, rb.save_btn_id)

		pin_w: f32 = tight_acts ? 26 : 42
		ax -= pin_w + 2
		pin_bg := item.is_pinned ? t.accent_soft : row_bg
		pin_lbl := ("Pinned" if !tight_acts else "Pin") if item.is_pinned else "Pin"
		add_button(app, &c, rb.pin_btn_id, "message.pin", pin_lbl, {ax, act_y, pin_w, 22}, {
			fill = pin_bg, hover = t.bg_hover, border = pin_bg, text = item.is_pinned ? t.amber_star : t.text_muted, corner_radius = 6, font_size = act_fs,
		})
		append_scroll_child(app, &child_n, rb.pin_btn_id)

		rep_w: f32 = tight_acts ? 28 : 48
		ax -= rep_w + 2
		add_button(app, &c, rb.reply_btn_id, "message.reply", tight_acts ? "Rep" : "Thread", {ax, act_y, rep_w, 22}, {
			fill = row_bg, hover = t.bg_hover, border = row_bg, text = t.text_muted, corner_radius = 6, font_size = act_fs,
		})
		append_scroll_child(app, &child_n, rb.reply_btn_id)

		if is_own {
			del_w: f32 = tight_acts ? 24 : 30
			ax -= del_w + 2
			add_button(app, &c, rb.del_btn_id, "message.delete", "Del", {ax, act_y, del_w, 22}, {
				fill = row_bg, hover = t.bg_hover, border = row_bg, text = t.text_muted, corner_radius = 6, font_size = act_fs,
			})
			append_scroll_child(app, &child_n, rb.del_btn_id)
			edit_w: f32 = tight_acts ? 24 : 34
			ax -= edit_w + 2
			is_this_editing := is_editing && app.editing_msg_id == item.msg.id
			edit_bg := is_this_editing ? t.accent_soft : row_bg
			add_button(app, &c, rb.edit_btn_id, "message.edit", tight_acts ? "Ed" : "Edit", {ax, act_y, edit_w, 22}, {
				fill = edit_bg, hover = t.bg_hover, border = edit_bg, text = is_this_editing ? t.accent_hover : t.text_muted, corner_radius = 6, font_size = act_fs,
			})
			append_scroll_child(app, &child_n, rb.edit_btn_id)
		}

		// Rich Markdown-stripped selectable message body (#341, #342).
		has_body := strings.trim_space(item.msg.body) != "" || len(item.msg.attachments) == 0
		att_h := measure_attachments_height(app, item.msg.attachments, content_w)
		// Preferences Modal: honor "Show link previews (unfurls)"
		has_unfurl := prefs_show_link_previews(app) && len(item.msg.unfurls) > 0
		has_footer := item.msg.reply_count > 0 || item.rx_count > 0
		unfurl_h: f32 = has_unfurl ? 54 : 0
		footer_h: f32 = has_footer ? 30 : 0
		next_is_grouped := row_idx + 1 < len(app.timeline_items) && app.timeline_items[row_idx + 1].grouped
		hdr_h: f32 = is_compact_density ? 6 : (item.grouped ? 4 : 32)
		pad_b: f32 = is_compact_density ? 6 : (next_is_grouped ? 4 : (item.grouped ? 8 : 14))
		// For grouped/compact rows, leave room for the right-aligned action pills on line 1.
		// #34 Search, Schedule, Forward & Drafts
		body_x := is_compact_density ? compact_body_x : content_x
		body_w := is_compact_density ? compact_body_w : (item.grouped ? max(row_w - content_x - message_actions_reserve(row_w, is_own), 140) : content_w)
		body_fs: f32 = is_compact_density ? 13 : 15
		vis_h := has_body ? max(msg_h - hdr_h - att_h - unfurl_h - footer_h - pad_b, is_compact_density ? f32(20) : f32(24)) : f32(0)

		cur_sub_y := msg_y + hdr_h
		if has_body {
			body_s := format_and_parse_message_body(app, body_id, item.msg.body, rb, &c.link_n)
			body_h := vis_h + 24

			add_label(app, &c, body_id, "message.body", body_s, {body_x - 16, msg_y + hdr_h - 12, body_w + 32, body_h}, {
				box = .None, color = t.text_primary, font_size = body_fs, align = .Left, valign = .Top, inset = 0,
			}, rich = true)
			append_scroll_child(app, &child_n, body_id)
			if c.sel_n < MAX_SELECTABLE {
				app.selectable_targets[c.sel_n] = body_id
				c.sel_n += 1
			}
			if c.wrap_n < MAX_WRAP {
				app.wrap_targets[c.wrap_n] = body_id
				c.wrap_n += 1
			}
			if rb.span_count > 0 && c.styled_n < MAX_STYLED_TEXTS {
				app.styled_texts[c.styled_n] = {id = body_id, spans = rb.spans[:rb.span_count]}
				c.styled_n += 1
			}
			cur_sub_y = msg_y + hdr_h + vis_h + (is_compact_density ? f32(2) : f32(4))
		}

		// Inline image previews & clickable file attachment chips.
		if len(item.msg.attachments) > 0 {
			cur_sub_y = build_message_attachments(app, &c, &child_n, i, item.msg.attachments, content_x, cur_sub_y, content_w)
		}

		// Open Graph Link Unfurl Card with 3pt indigo left quote bar.
		if has_unfurl {
			u := item.msg.unfurls[0]
			uw := min(content_w, 460)
			add_rect(app, &c, unfurl_bg_id, "message.unfurl_card", {content_x, cur_sub_y + 2, uw, 44}, t.bg_card, t.border, 1, 8)
			append_scroll_child(app, &child_n, unfurl_bg_id)
			add_rect(app, &c, unfurl_bar_id, "message.unfurl_bar", {content_x, cur_sub_y + 2, 3, 44}, t.accent, radius = 2)
			append_scroll_child(app, &child_n, unfurl_bar_id)
			utitle := fmt.bprintf(rb.unfurl_title[:], "🔗  %s", truncate_preview(u.title != "" ? u.title : u.url, 56))
			add_label(app, &c, unfurl_txt_id, "message.unfurl_title", utitle, {content_x + 12, cur_sub_y + 4, uw - 20, 40}, {
				box = .None, color = t.link_fg, font_size = 13, align = .Left, valign = .Middle, inset = 0,
			})
			append_scroll_child(app, &child_n, unfurl_txt_id)
			cur_sub_y += 54
		}

		// Clickable reaction pills & thread reply pill in message footer (#29).
		if has_footer {
			px := content_x
			max_px := content_x + content_w
			pill_y := cur_sub_y + 2
			pill_h: f32 = 24

			for k in 0 ..< item.rx_count {
				rx := item.rx_pills[k]
				pill := &rb.rx_pills[rb.rx_pill_count]
				lbl := fmt.bprintf(pill.label_buf[:], "%s %d", rx.emoji, rx.count)
				pill_w := max(math.ceil(sdlhost.measure_text(lbl, 12).width) + 18, 44)
				if px + pill_w > max_px && rb.rx_pill_count > 0 {
					break
				}
				pill_w = min(pill_w, max_px - px)
				en := min(len(rx.emoji), len(pill.emoji_buf))
				copy(pill.emoji_buf[:en], rx.emoji[:en])
				pill.emoji_len = en
				pill.has_mine = rx.has_mine
				pill.btn_id = ID_RX_PILL_BASE + dagda.Object_Id(i * MAX_RX_PILLS_PER_MSG + k)

				pill_style: dagda.Button_Style
				if rx.has_mine {
					pill_style = {
						fill          = t.accent_soft,
						hover         = t.bg_active,
						border        = t.accent,
						text          = t.accent_hover,
						corner_radius = 12,
						font_size     = 12,
					}
				} else {
					pill_style = {
						fill          = t.bg_surface,
						hover         = t.bg_hover,
						border        = t.border,
						text          = t.text_secondary,
						corner_radius = 12,
						font_size     = 12,
					}
				}
				add_button(app, &c, pill.btn_id, "message.reaction_pill", lbl, {px, pill_y, pill_w, pill_h}, pill_style)
				append_scroll_child(app, &child_n, pill.btn_id)
				px += pill_w + 6
				rb.rx_pill_count += 1
			}

			if item.msg.reply_count > 0 {
				rep_lbl := fmt.bprintf(rb.thread_lbl_buf[:], "💬 %d %s", item.msg.reply_count, item.msg.reply_count == 1 ? "reply" : "replies")
				rep_w := max(math.ceil(sdlhost.measure_text(rep_lbl, 12).width) + 20, 76)
				if px + rep_w <= max_px || rb.rx_pill_count == 0 {
					rep_w = min(rep_w, max(max_px - px, 64))
					rb.thread_btn_id = ID_THREAD_PILL_BASE + dagda.Object_Id(i)
					add_button(app, &c, rb.thread_btn_id, "message.thread_pill", rep_lbl, {px, pill_y, rep_w, pill_h}, {
						fill          = t.bg_surface,
						hover         = t.bg_hover,
						border        = t.border,
						text          = t.accent_hover,
						corner_radius = 12,
						font_size     = 12,
					})
					append_scroll_child(app, &child_n, rb.thread_btn_id)
				}
			}
		}

		// Subtle 1px row hairline separator (omitted between grouped messages or before a divider).
		next_breaks_sep := false
		if row_idx + 1 < len(app.timeline_items) {
			nxt := app.timeline_items[row_idx + 1]
			next_breaks_sep = nxt.grouped || nxt.show_unread_divider || len(nxt.date_label) > 0
		}
		if !next_breaks_sep {
			add_rect(app, &c, hairline_id, "message.hairline", {content_x, msg_y + msg_h - 1, max(row_w - content_x - 12, 80), 1}, t.border_subtle)
			append_scroll_child(app, &child_n, hairline_id)
		}
	}
	for i in vis_n ..< MAX_VISIBLE_MSGS {
		app.row_bufs[i].msg_id = ""
		app.row_bufs[i].channel_id = ""
		app.row_bufs[i].edit_btn_id = 0
		app.row_bufs[i].del_btn_id = 0
		// #34 Search, Schedule, Forward & Drafts
		app.row_bufs[i].fwd_btn_id = 0
		app.row_bufs[i].link_btn_id = 0
		app.row_bufs[i].rx_pill_count = 0
		app.row_bufs[i].thread_btn_id = 0
	}

	app.scroll_containers[0] = {
		id           = ID_SCROLL_TIMELINE,
		role         = "timeline.scroll",
		viewport     = tl_vp,
		content_size = {tl_vp.width, vis.total_height},
		child_ids    = app.scroll_child_ids[:child_n],
		virtual_list = vspec,
	}

	if !pinned && app.unread_below > 0 {
		badge := fmt.bprintf(app.new_msgs_buf[:], "New messages (%d) ↓", app.unread_below)
		add_button(app, &c, ID_BTN_NEW_MSGS, "timeline.new_messages", badge, {tl_vp.x + tl_vp.width - 176, tl_vp.y + tl_vp.height - 38, 160, 30}, {
			fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 15, font_size = 12,
		})
	}

	// 4. Stacked Composer Aux Strips (Edit Banner + Pending Attachments + Typing Indicator) + Composer Bar.
	comp_y := win.height - COMPOSER_H
	above_comp_y := comp_y
	if is_editing {
		above_comp_y -= EDIT_BANNER_H
		add_rect(app, &c, ID_EDIT_BANNER_BG, "composer.edit_banner", {main_x, above_comp_y, main_w, EDIT_BANNER_H}, t.accent_soft, t.accent, 1, 0)
		add_label(app, &c, ID_EDIT_BANNER_LBL, "composer.edit_label", "Editing message · Press Esc or click Cancel", {main_x + 18, above_comp_y + 4, max(main_w - 106, 120), 24}, {
			box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		add_button(app, &c, ID_EDIT_CANCEL_BTN, "composer.edit_cancel", "Cancel", {main_x + main_w - 82, above_comp_y + 4, 66, 24}, {
			fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_secondary, corner_radius = 6, font_size = 12,
		})
	}
	if pending_n > 0 {
		above_comp_y -= PENDING_BAR_H
		_ = build_pending_attachments_bar(app, &c, active_cid, main_x, above_comp_y, main_w)
	}
	if len(typing_txt) > 0 {
		above_comp_y -= typing_h
		add_label(app, &c, ID_TYPING_LABEL, "composer.typing", typing_txt, {main_x + 18, above_comp_y, main_w - 36, 20}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
	}
	// Update dynamic Slack-style composer placeholder ("Message #general" or "Message <DM>").
	if has_active {
		if active_ch.kind == "dm" || active_ch.kind == "group_dm" {
			app.placeholders[2].text = fmt.bprintf(app.composer_ph_buf[:], "Message %s", active_ch.name)
		} else {
			app.placeholders[2].text = fmt.bprintf(app.composer_ph_buf[:], "Message #%s", active_ch.name)
		}
	} else {
		app.placeholders[2].text = "Message channel…"
	}

	add_rect(app, &c, ID_BG_COMPOSER, "composer.bg", {main_x, comp_y, main_w, COMPOSER_H}, t.bg_header)
	add_rect(app, &c, ID_DIVIDER_COMPOSER, "composer.divider", {main_x, comp_y, main_w, 1}, t.border)

	add_button(app, &c, ID_COMPOSER_ATTACH, "composer.attach", "", {main_x + 16, comp_y + 14, 42, 44}, {
		fill = t.bg_surface, hover = t.bg_hover, border = t.border, text = t.text_primary, corner_radius = 8, font_size = 16,
	})
	add_svg_icon(app, &c, ID_COMPOSER_ATTACH_ICON, "composer.attach_icon", IMG_ICON_PLUS, {main_x + 29, comp_y + 28, 16, 16}, t.text_secondary)
	// #34 Search, Schedule, Forward & Drafts: subtle Schedule ("⏰") button beside Send
	add_el(app, &c, {info = {id = ID_COMPOSER_FIELD, role = "composer.input"}, kind = .Label, text = app.composer_text, bounds = {main_x + 66, comp_y + 14, max(main_w - 216, 120), 44}})
	sched_open := app.right_panel == .Scheduled
	add_button(app, &c, ID_COMPOSER_SCHEDULE, "composer.schedule", "", {main_x + main_w - 142, comp_y + 14, 44, 44}, {
		fill          = sched_open ? t.accent_soft : t.bg_surface,
		hover         = t.bg_hover,
		border        = sched_open ? t.accent : t.border,
		text          = sched_open ? t.accent_hover : t.text_secondary,
		corner_radius = 8,
		font_size     = 15,
	})
	add_svg_icon(app, &c, ID_COMPOSER_SCHED_ICON, "composer.schedule_icon", IMG_ICON_CLOCK, {main_x + main_w - 128, comp_y + 28, 16, 16}, sched_open ? t.accent_hover : t.text_secondary)
	if tip_n < MAX_TOOLTIPS {
		app.tooltips[tip_n] = {id = ID_COMPOSER_SCHEDULE, text = "Schedule message for later"}
		tip_n += 1
	}
	send_lbl := is_editing ? "Save" : "Send"
	add_button(app, &c, ID_COMPOSER_SEND, "composer.send", send_lbl, {main_x + main_w - 90, comp_y + 14, 74, 44}, {
		fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 8, font_size = 13,
	})
	// #35 Formatting, Block Markdown & Hotkeys
	build_composer_formatting_strip(app, &c, &tip_n, main_x, comp_y, main_w, is_editing)

	// 5. Caret-anchored /, @, # Autocomplete Popover (#346).
	refresh_composer_autocomplete(app)
	if app.ac_count > 0 {
		row_h: f32 = 30
		row_pad: f32 = 6
		pop_w: f32 = 240
		for k in 0 ..< app.ac_count {
			lbl := strings.trim_right(string(app.ac_labels[k][:]), "\x00")
			pop_w = max(pop_w, math.ceil(sdlhost.measure_text(lbl, 13).width) + 32)
		}
		pop_w = min(pop_w, 420)
		for k in 0 ..< app.ac_count {
			pid := ID_POPOVER_ITEM_BASE + dagda.Object_Id(k)
			lbl := strings.trim_right(string(app.ac_labels[k][:]), "\x00")
			add_label(app, &c, pid, "autocomplete.option", lbl, {row_pad, row_pad + f32(k) * row_h, pop_w - 2 * row_pad, row_h}, {
				box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 10,
			})
			app.ac_content[k] = pid
		}
		app.popovers[0] = {
			info      = {id = ID_AUTOCOMPLETE_POP, role = "composer.autocomplete"},
			anchor    = .Caret,
			anchor_id = ID_COMPOSER_FIELD,
			side      = .Above,
			size      = {pop_w, f32(app.ac_count) * row_h + 2 * row_pad},
			content   = app.ac_content[:app.ac_count],
			items     = app.ac_content[:app.ac_count],
		}
	} else {
		app.popovers[0] = {}
	}

	// 5b. Element-anchored Emoji Reaction Picker Popover (#29).
	if app.emoji_picker_open && emoji_anchor_id != 0 {
		cols :: 6
		rows :: (EMOJI_PICKER_COUNT + cols - 1) / cols
		cell_w: f32 = 36
		cell_h: f32 = 34
		pad: f32 = 8
		hdr_h: f32 = 22
		pop_w := f32(cols) * cell_w + 2 * pad
		pop_h := hdr_h + f32(rows) * cell_h + 2 * pad

		add_label(app, &c, ID_EMOJI_HEADER, "emoji_picker.header", "Add reaction", {pad + 2, pad, pop_w - 2 * pad - 4, hdr_h - 2}, {
			box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		app.emoji_picker_content[0] = ID_EMOJI_HEADER

		for k in 0 ..< EMOJI_PICKER_COUNT {
			col := k % cols
			row := k / cols
			eid := ID_EMOJI_ITEM_BASE + dagda.Object_Id(k)
			ex := pad + f32(col) * cell_w
			ey := pad + hdr_h + f32(row) * cell_h
			add_label(app, &c, eid, "emoji_picker.option", EMOJI_PICKER_LIST[k], {ex, ey, cell_w, cell_h}, {
				box = .None, color = t.text_primary, font_size = 18, align = .Center, valign = .Middle, inset = 0,
			})
			app.emoji_picker_content[k + 1] = eid
			app.emoji_picker_items[k] = eid
		}
		content_n := 1 + EMOJI_PICKER_COUNT
		item_n := EMOJI_PICKER_COUNT
		// #36 Admin Tabs & Custom Emoji: append workspace custom emoji to reaction picker
		pop_h += append_custom_emoji_to_reaction_picker(app, &c, pad, pad + hdr_h + f32(rows) * cell_h, pop_w, &content_n, &item_n)
		app.popovers[1] = {
			info      = {id = ID_EMOJI_POP, role = "message.emoji_picker"},
			anchor    = .Element,
			anchor_id = emoji_anchor_id,
			side      = .Below,
			size      = {pop_w, pop_h},
			content   = app.emoji_picker_content[:content_n],
			items     = app.emoji_picker_items[:item_n],
		}
	} else {
		if app.emoji_picker_open && emoji_anchor_id == 0 {
			app.emoji_picker_open = false
			app.emoji_picker_msg_id = ""
		}
		app.popovers[1] = {}
	}

	// 5c. Workspace / Entity Switcher & Actions Dropdown Popover (anchored to workspace header button).
	if app.ws_picker_open && !app.sidebar_hidden {
		sync.mutex_lock(&app.client_state.mu)
		app.ws_pop_count = min(len(app.client_state.workspaces), MAX_RAIL_WORKSPACES)
		row_h: f32 = 34
		pad: f32 = 6
		pop_w: f32 = max(side_w - 16, 236)
		mod_lbl := "⌘" when ODIN_OS == .Darwin else "Ctrl+"
		content_n := 0
		item_n := 0
		py := pad
		for wi in 0 ..< app.ws_pop_count {
			w := app.client_state.workspaces[wi]
			app.ws_pop_ws_ids[wi] = w.id
			pid := ID_WS_POP_ITEM_BASE + dagda.Object_Id(wi)
			is_cur := w.id == app.client_state.active_workspace_id
			chk := "✓  " if is_cur else "    "
			lbl := fmt.bprintf(app.ws_pop_labels[wi][:], "%s%s  (%s%d)", chk, w.name, mod_lbl, wi + 1)
			add_label(app, &c, pid, "workspace.option", lbl, {pad, py, pop_w - 2 * pad, row_h}, {
				box = .None, color = is_cur ? t.accent_hover : t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 10,
			})
			app.ws_pop_content[content_n] = pid; content_n += 1
			app.ws_pop_items[item_n] = pid;      item_n += 1
			py += row_h
		}
		sync.mutex_unlock(&app.client_state.mu)

		if app.ws_pop_count > 0 {
			py += 4
			add_rect(app, &c, ID_WS_POP_DIVIDER, "workspace.divider", {pad + 8, py, pop_w - 2 * pad - 16, 1}, t.border)
			app.ws_pop_content[content_n] = ID_WS_POP_DIVIDER; content_n += 1
			py += 5
		}

		// Workspace admin & invites action items.
		add_label(app, &c, ID_WS_POP_ADMIN, "workspace.action_admin", "AI Agents & Settings…", {pad, py, pop_w - 2 * pad, row_h}, {
			box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 10,
		})
		app.ws_pop_content[content_n] = ID_WS_POP_ADMIN; content_n += 1
		app.ws_pop_items[item_n] = ID_WS_POP_ADMIN;      item_n += 1
		py += row_h

		add_label(app, &c, ID_WS_POP_INVITE, "workspace.action_invite", "Manage People & Invites ↗", {pad, py, pop_w - 2 * pad, row_h}, {
			box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 10,
		})
		app.ws_pop_content[content_n] = ID_WS_POP_INVITE; content_n += 1
		app.ws_pop_items[item_n] = ID_WS_POP_INVITE;      item_n += 1
		py += row_h

		// Preferences Modal
		add_label(app, &c, ID_PREFS_WS_POP_ITEM, "workspace.action_preferences", "Preferences…", {pad, py, pop_w - 2 * pad, row_h}, {
			box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 10,
		})
		app.ws_pop_content[content_n] = ID_PREFS_WS_POP_ITEM; content_n += 1
		app.ws_pop_items[item_n] = ID_PREFS_WS_POP_ITEM;      item_n += 1
		py += row_h

		app.popovers[2] = {
			info      = {id = ID_WS_POP, role = "sidebar.workspace_picker"},
			anchor    = .Element,
			anchor_id = ID_WS_DROPDOWN_BTN,
			side      = .Below,
			size      = {pop_w, py + pad},
			content   = app.ws_pop_content[:content_n],
			items     = app.ws_pop_items[:item_n],
		}
	} else {
		app.popovers[2] = {}
	}

	// #32 Channel Details — 5d. Per-channel Notification Menu popover (anchored to header Notifs button).
	build_channel_notif_popover(app, &c, active_ch, has_active)

	// 6. Optional Right Panel.
	if app.right_panel != .None {
		build_right_panel(app, &c, main_x + main_w, top_y, right_w, content_h)
	}

	// 7. Preferences Modal (rendered LAST so scrim + card sit on top and intercept pointer clicks cleanly).
	if app.prefs.open {
		build_preferences_modal(app, &c, win, top_y)
	}

	return {size = win, elements = app.elements[:c.el_n]}
}
