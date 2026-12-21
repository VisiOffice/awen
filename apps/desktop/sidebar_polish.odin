package main

import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

// #43/#44 Sidebar Refinement & Interaction Polish
// Reserved Object_Id range (STRICT): 4_700 .. 4_899
ID_SIDE_WS_TITLE_LBL      :: dagda.Object_Id(4_700)
ID_SIDE_SEC_STARRED_CHEV  :: dagda.Object_Id(4_701)
ID_SIDE_SEC_STARRED_BTN   :: dagda.Object_Id(4_702)
ID_SIDE_SEC_CHANNELS_CHEV :: dagda.Object_Id(4_703)
ID_SIDE_SEC_CHANNELS_BTN  :: dagda.Object_Id(4_704)
ID_SIDE_SEC_DMS_CHEV      :: dagda.Object_Id(4_705)
ID_SIDE_SEC_DMS_BTN       :: dagda.Object_Id(4_706)
ID_SIDE_SEC_AGENTS_CHEV   :: dagda.Object_Id(4_707)
ID_SIDE_SEC_AGENTS_BTN    :: dagda.Object_Id(4_708)
ID_SIDE_BTN_NEW_AGENT     :: dagda.Object_Id(4_709)
ID_SIDE_NEW_CH_ICON       :: dagda.Object_Id(4_710)
ID_SIDE_NEW_DM_ICON       :: dagda.Object_Id(4_711)
ID_SIDE_NEW_AGENT_ICON    :: dagda.Object_Id(4_712)
ID_SIDE_ME_HAIRLINE       :: dagda.Object_Id(4_713)
ID_SIDE_AGENTS_EMPTY_LBL  :: dagda.Object_Id(4_714)

MAX_SIDEBAR_AGENTS        :: 12
ID_SIDE_AGENT_ICON_BASE   :: dagda.Object_Id(4_720) // 4_720 .. 4_731
ID_SIDE_AGENT_DOT_BASE    :: dagda.Object_Id(4_732) // 4_732 .. 4_743
ID_SIDE_AGENT_BTN_BASE    :: dagda.Object_Id(4_744) // 4_744 .. 4_755

SKEL_ROW_COUNT            :: 5
ID_SKEL_AVATAR_BASE       :: dagda.Object_Id(4_770) // 4_770 .. 4_774
ID_SKEL_AUTHOR_BASE       :: dagda.Object_Id(4_775) // 4_775 .. 4_779
ID_SKEL_LINE1_BASE        :: dagda.Object_Id(4_780) // 4_780 .. 4_784
ID_SKEL_LINE2_BASE        :: dagda.Object_Id(4_785) // 4_785 .. 4_789

// Slack-style inline thread preview bar sub-elements (48 visible rows x 2 IDs = 96 IDs: 4_800 .. 4_895)
ID_SIDE_TH_ICON_BASE      :: dagda.Object_Id(4_800) // 4_800 .. 4_847
ID_SIDE_TH_CUE_BASE       :: dagda.Object_Id(4_848) // 4_848 .. 4_895

Sidebar_Polish_State :: struct {
	ws_title_span:        [1]dagda.Text_Style_Span,
	ch_bold_spans:        [MAX_SIDEBAR_CHANNELS][1]dagda.Text_Style_Span,
	agent_id_bufs:        [MAX_SIDEBAR_AGENTS][64]u8,
	agent_id_lens:        [MAX_SIDEBAR_AGENTS]int,
	agent_labels:         [MAX_SIDEBAR_AGENTS][96]u8,
	agent_count:          int,
	th_bar_bufs:          [MAX_VISIBLE_MSGS][64]u8,
	th_bar_spans:         [MAX_VISIBLE_MSGS][2]dagda.Text_Style_Span,
	last_scroll_ch_buf:   [128]u8,
	last_scroll_ch_id:    string,
	last_tail_msg_buf:    [128]u8,
	last_tail_msg_id:     string,
	att_dirty_for_scroll: bool,
}

// Helper: returns true when workspace/channel history is actively loading.
is_timeline_loading :: proc(app: ^Desktop_App) -> bool {
	sync.mutex_lock(&app.job_mu)
	defer sync.mutex_unlock(&app.job_mu)
	return app.switching_workspace || app.loading_history
}

// Helper: marks loading_history immediately if switching to a channel with no cached messages yet.
mark_channel_loading_if_uncached :: proc(app: ^Desktop_App, channel_id: string) {
	if channel_id == "" {
		return
	}
	has_cached := false
	sync.mutex_lock(&app.client_state.mu)
	if list, ok := app.client_state.messages_by_channel[channel_id]; ok && len(list) > 0 {
		has_cached = true
	}
	sync.mutex_unlock(&app.client_state.mu)
	if !has_cached {
		sync.mutex_lock(&app.job_mu)
		app.loading_history = true
		sync.mutex_unlock(&app.job_mu)
	}
}

// Shared deterministic footer height for vlist_measure_row and build_canvas.
calc_msg_footer_height :: proc(rx_count: int, reply_count: i32) -> f32 {
	has_rx := rx_count > 0
	has_th := reply_count > 0
	if has_rx && has_th {
		return 66 // 26px reactions + 6px gap + 28px thread bar + 6px pad
	}
	if has_th {
		return 36 // 28px thread preview bar + 8px pad
	}
	if has_rx {
		return 34 // 26px reaction chips + 8px pad
	}
	return 0
}

// Fits a single-line string cleanly within max_w at the given font size (with "..." ellipsis).
@(private = "file")
fit_sidebar_label :: proc(buf: []u8, raw: string, font_size: f32, max_w: f32, bold := false) -> string {
	scale: f32 = bold ? 1.08 : 1.0
	if max_w <= 24 || len(raw) == 0 {
		return fmt.bprintf(buf, "%s", raw)
	}
	if math.ceil(sdlhost.measure_text(raw, font_size).width * scale) <= max_w {
		return fmt.bprintf(buf, "%s", raw)
	}
	cut := min(len(raw), max(int(max_w / (font_size * 0.56)), 4))
	for cut > 3 {
		for cut > 0 && (raw[cut] & 0xC0) == 0x80 {
			cut -= 1
		}
		cand := truncate_preview(raw, cut, context.temp_allocator)
		if math.ceil(sdlhost.measure_text(cand, font_size).width * scale) <= max_w || cut <= 4 {
			return fmt.bprintf(buf, "%s", cand)
		}
		cut -= 1
	}
	return fmt.bprintf(buf, "%s", truncate_preview(raw, 4, context.temp_allocator))
}

// Renders a collapsible sidebar section header with a monochrome SVG chevron, 12px title,
// and an optional right-aligned "+" action button (with zero overlapping elements).
@(private = "file")
emit_collapsible_section_header :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	chev_id, btn_id: dagda.Object_Id,
	role, label: string,
	collapsed: bool,
	side_x, sy, side_w: f32,
	has_plus: bool,
	plus_icon_id, plus_btn_id: dagda.Object_Id,
	plus_role, plus_tip: string,
	plus_active: bool,
	tip_n: ^int,
) {
	t := app.theme
	clear_col := dagda.Color{0, 0, 0, 0}
	hover_col := dagda.Color{255, 255, 255, 16} if t.is_dark else dagda.Color{15, 23, 42, 12}
	active_col := dagda.Color{129, 140, 248, 38} if t.is_dark else dagda.Color{79, 70, 229, 24}

	hdr_x := side_x + 8
	hdr_w := has_plus ? (side_w - 44) : (side_w - 16)
	chev_img := collapsed ? IMG_ICON_CHEVRON_RIGHT : IMG_ICON_CHEVRON

	// Draw SVG chevron BEFORE transparent clickable .Button so 100% of header clicks cleanly.
	add_svg_icon(app, c, chev_id, "sidebar.section_chevron", chev_img, {hdr_x + 6, sy + 5, 12, 12}, t.text_muted)
	add_button(app, c, btn_id, role, label, {hdr_x, sy, hdr_w, 22}, {
		fill          = clear_col,
		hover         = hover_col,
		border        = clear_col,
		text          = t.text_muted,
		corner_radius = 6,
		font_size     = 12,
		align         = .Left,
		inset         = 22,
	})

	if has_plus {
		px := side_x + side_w - 32
		add_svg_icon(app, c, plus_icon_id, "sidebar.section_plus_icon", IMG_ICON_PLUS, {px + 5, sy + 5, 12, 12}, plus_active ? t.text_primary : t.text_muted)
		add_button(app, c, plus_btn_id, plus_role, "", {px, sy, 22, 22}, {
			fill          = plus_active ? active_col : clear_col,
			hover         = hover_col,
			border        = clear_col,
			text          = clear_col,
			corner_radius = 5,
			font_size     = 12,
		})
		if tip_n^ < MAX_TOOLTIPS && plus_tip != "" {
			app.tooltips[tip_n^] = {id = plus_btn_id, text = plus_tip}
			tip_n^ += 1
		}
	}
}

// #43 Refined Left Sidebar: subtle indigo tint, 16px bold workspace header, collapsible
// STARRED / CHANNELS / DIRECT MESSAGES / AI AGENTS sections, 14px items with bold unread
// contrast, consistent monochrome SVG icons, and a quieter borderless bottom account footer.
build_refined_sidebar :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	side_x, top_y, side_w, content_h, rail_w, win_h: f32,
	tip_n: ^int,
) {
	t := app.theme
	app.side.agent_count = 0

	add_rect(app, c, ID_BG_SIDEBAR, "sidebar.bg", {side_x, top_y, side_w, content_h}, t.bg_sidebar)
	add_rect(app, c, ID_DIVIDER_LEFT, "sidebar.divider", {side_x + side_w - 1, top_y, 1, content_h}, t.border_subtle)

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

	me_display := app.client_state.me.display_name if app.client_state.me.display_name != "" else app.client_state.me.handle
	me_init_s := format_initials(app.me_init_buf[:], me_display)
	me_name_s := fmt.bprintf(app.me_name_buf[:], "%s", me_display)
	now_me_ts := protocol.now_unix()
	me_dnd_until := app.client_state.dnd_until
	if me_dnd_until <= 0 && app.client_state.me.dnd_until > 0 {
		me_dnd_until = app.client_state.me.dnd_until
	}
	me_dnd_active := me_dnd_until > now_me_ts
	me_away := !me_dnd_active && app.client_state.has_me && client.actor_is_away_locked(&app.client_state, app.client_state.me.id)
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

	nav_clear := dagda.Color{0, 0, 0, 0}
	nav_hover := dagda.Color{255, 255, 255, 16} if t.is_dark else dagda.Color{15, 23, 42, 12}
	nav_active := dagda.Color{129, 140, 248, 38} if t.is_dark else dagda.Color{79, 70, 229, 24}

	// 1. Larger, bolder 16px Workspace Header (rich bold label + chevron drawn BEFORE buttons).
	sy := top_y + 10
	ws_btn_bg := app.ws_picker_open ? nav_active : nav_clear
	ws_btn_x := side_x + 8
	ws_btn_w := side_w - 16
	ws_lbl_x := side_x + 18
	if rail_w == 0 {
		ws_btn_x = side_x + 44
		ws_btn_w = side_w - 52
		ws_lbl_x = side_x + 50
	}
	ws_lbl_max_w := max(side_x + side_w - 34 - ws_lbl_x, 48)
	ws_hdr_lbl := fit_sidebar_label(app.ws_title_buf[:], ws_name, 16, ws_lbl_max_w, bold = true)
	add_label(app, c, ID_SIDE_WS_TITLE_LBL, "sidebar.ws_title", ws_hdr_lbl, {ws_lbl_x - 16, sy + 2, ws_lbl_max_w + 32, 28}, {
		box = .None, color = t.text_primary, font_size = 16, align = .Left, valign = .Middle, inset = 0,
	}, rich = true)
	if len(ws_hdr_lbl) > 0 && c.styled_n < MAX_STYLED_TEXTS {
		app.side.ws_title_span[0] = {start = 0, end = len(ws_hdr_lbl), style = {bold = true, color = t.text_primary}}
		app.styled_texts[c.styled_n] = {id = ID_SIDE_WS_TITLE_LBL, spans = app.side.ws_title_span[:]}
		c.styled_n += 1
	}
	add_svg_icon(app, c, ID_WS_CHEVRON_ICON, "sidebar.ws_chevron", IMG_ICON_CHEVRON, {side_x + side_w - 28, sy + 9, 14, 14}, t.text_secondary)
	if rail_w == 0 {
		add_button(app, c, ID_WS_MARK_BG, "sidebar.ws_mark", ws_mark, {side_x + 12, sy + 2, 28, 28}, {
			fill = t.accent, hover = t.accent_hover, border = t.accent, text = {255, 255, 255, 255}, corner_radius = 8, font_size = 12,
		})
	}
	add_button(app, c, ID_WS_DROPDOWN_BTN, "sidebar.workspace_btn", "", {ws_btn_x, sy, ws_btn_w, 32}, {
		fill = ws_btn_bg, hover = nav_hover, border = nav_clear, text = nav_clear, corner_radius = 8, font_size = 16,
	})

	stat_x := rail_w == 0 ? side_x + 50 : side_x + 18
	add_rect(app, c, ID_WS_STATUS_DOT, "sidebar.ws_dot", {stat_x, sy + 39, 7, 7}, ws_col, radius = 4)
	add_label(app, c, ID_WS_STATUS, "sidebar.ws_status", ws_stat_s, {stat_x + 11, sy + 34, max(side_x + side_w - stat_x - 20, 60), 17}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	sy += 56

	// 2. Quiet "Find or jump..." quick-switcher pill (icons/kbd BEFORE button).
	jump_kbd := "⌘K" when ODIN_OS == .Darwin else "Ctrl+K"
	jump_fill := dagda.Color{255, 255, 255, 10} if t.is_dark else dagda.Color{15, 23, 42, 7}
	add_svg_icon(app, c, ID_SIDEBAR_JUMP_ICON, "sidebar.jump_icon", IMG_ICON_SEARCH, {side_x + 20, sy + 9, 14, 14}, t.text_muted)
	add_label(app, c, ID_SIDEBAR_JUMP_KBD, "sidebar.jump_kbd", jump_kbd, {side_x + side_w - 60, sy + 6, 44, 20}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Right, valign = .Middle, inset = 0,
	})
	add_button(app, c, ID_SIDEBAR_JUMP, "sidebar.jump", "Find or jump…", {side_x + 10, sy, side_w - 20, 32}, {
		fill = jump_fill, hover = nav_hover, border = t.border, text = t.text_muted, corner_radius = 8, font_size = 12, align = .Left, inset = 32,
	})
	sy += 40

	// 3. Clean 14px top navigation rows: Threads, Activity, Later, Reminders (AI Agents moved to its own section).
	th_lbl := fmt.bprintf(app.nav_threads_buf[:], "Threads (%d)", th_count) if th_count > 0 else "Threads"
	act_lbl := fmt.bprintf(app.nav_activity_buf[:], "Activity (%d)", act_count) if act_count > 0 else "Activity"
	lat_lbl := fmt.bprintf(app.nav_later_buf[:], "Later (%d)", bm_count) if bm_count > 0 else "Later"
	rem_lbl := fmt.bprintf(app.sr.nav_rem_buf[:], "Reminders (%d)", rem_count) if rem_count > 0 else "Reminders"

	th_bg := app.right_panel == .Threads ? nav_active : nav_clear
	act_bg := app.right_panel == .Activity ? nav_active : nav_clear
	lat_bg := app.right_panel == .Later ? nav_active : nav_clear
	rem_bg := app.right_panel == .Reminders ? nav_active : nav_clear
	th_fg := app.right_panel == .Threads ? t.text_primary : t.text_secondary
	act_fg := app.right_panel == .Activity ? t.text_primary : t.text_secondary
	lat_fg := app.right_panel == .Later ? t.text_primary : t.text_secondary
	rem_fg := app.right_panel == .Reminders ? t.text_primary : t.text_secondary

	add_svg_icon(app, c, ID_NAV_ICON_THREADS, "nav.threads_icon", IMG_ICON_THREADS, {side_x + 20, sy + 9, 15, 15}, th_fg)
	add_button(app, c, ID_NAV_THREADS, "nav.threads", th_lbl, {side_x + 8, sy, side_w - 16, 32}, {
		fill = th_bg, hover = nav_hover, border = nav_clear, text = th_fg, corner_radius = 7, font_size = 14, align = .Left, inset = 36,
	})
	sy += 33
	add_svg_icon(app, c, ID_NAV_ICON_ACTIVITY, "nav.activity_icon", IMG_ICON_ACTIVITY, {side_x + 20, sy + 9, 15, 15}, act_fg)
	add_button(app, c, ID_NAV_ACTIVITY, "nav.activity", act_lbl, {side_x + 8, sy, side_w - 16, 32}, {
		fill = act_bg, hover = nav_hover, border = nav_clear, text = act_fg, corner_radius = 7, font_size = 14, align = .Left, inset = 36,
	})
	sy += 33
	add_svg_icon(app, c, ID_NAV_ICON_LATER, "nav.later_icon", IMG_ICON_LATER, {side_x + 20, sy + 9, 15, 15}, lat_fg)
	add_button(app, c, ID_NAV_LATER, "nav.later", lat_lbl, {side_x + 8, sy, side_w - 16, 32}, {
		fill = lat_bg, hover = nav_hover, border = nav_clear, text = lat_fg, corner_radius = 7, font_size = 14, align = .Left, inset = 36,
	})
	sy += 33
	add_svg_icon(app, c, ID_NAV_ICON_REMINDERS, "nav.reminders_icon", IMG_ICON_CLOCK, {side_x + 20, sy + 9, 15, 15}, rem_fg)
	add_button(app, c, ID_NAV_REMINDERS, "nav.reminders", rem_lbl, {side_x + 8, sy, side_w - 16, 32}, {
		fill = rem_bg, hover = nav_hover, border = nav_clear, text = rem_fg, corner_radius = 7, font_size = 14, align = .Left, inset = 36,
	})
	sy += 40

	me_footer_h: f32 = 58
	sync_dock_reserve: f32 = (SYNC_DOCK_HEIGHT + 8) if app.sync_session.active else 0
	max_sy := win_h - me_footer_h - sync_dock_reserve - 6

	// Emits a single 14px channel/DM row with consistent monochrome SVG icon / circular avatar,
	// strong bold unread contrast, and strict hit-target ordering (all decorations BEFORE .Button).
	emit_sidebar_ch := proc(
		app: ^Desktop_App,
		c: ^Builder_Cursor,
		ch: protocol.Channel,
		sy: ^f32,
		side_x, side_w, max_sy: f32,
	) {
		if app.sidebar_ch_count >= MAX_SIDEBAR_CHANNELS || sy^ + 32 > max_sy {
			return
		}
		t := app.theme
		slot := app.sidebar_ch_count
		app.sidebar_ch_ids[slot] = ch.id
		app.sidebar_ch_count += 1

		is_active := ch.id == app.client_state.active_channel_id
		is_group_dm := ch.kind == "group_dm"
		is_1on1_dm := ch.kind == "dm"
		is_private := ch.kind == "private"
		unread := app.client_state.unread_by_channel[ch.id]
		muted := app.client_state.notif_level_by_channel[ch.id] == "muted"
		is_unread_emphasis := unread > 0 && !muted
		use_bold := is_active || is_unread_emphasis

		txt_col := t.text_primary if use_bold else (t.text_muted if muted else t.text_secondary)
		icon_col := t.text_primary if use_bold else t.text_muted
		row_bg := is_active ? t.bg_active : t.bg_sidebar

		ch_clear := dagda.Color{0, 0, 0, 0}
		ch_hover := dagda.Color{255, 255, 255, 16} if t.is_dark else dagda.Color{15, 23, 42, 12}
		ch_active := dagda.Color{129, 140, 248, 38} if t.is_dark else dagda.Color{79, 70, 229, 24}

		btn_inset: f32 = is_1on1_dm ? 38 : 34
		mute_sfx := " · muted" if muted else ""
		draft_mark := "  ✎" if (!is_active && has_channel_draft(app, ch.id)) else ""
		raw_lbl := fmt.tprintf("%s%s%s", ch.name, mute_sfx, draft_mark)

		u_w: f32 = 0
		if is_unread_emphasis {
			u_s := fmt.bprintf(app.sidebar_unread_bufs[slot][:], "%d", unread)
			u_w = max(math.ceil(sdlhost.measure_text(u_s, 11).width) + 12, 22)
		}
		text_x := side_x + 8 + btn_inset
		right_pad: f32 = is_unread_emphasis ? (u_w + 22) : 16
		text_max_w := max(side_x + side_w - right_pad - text_x, 40)
		lbl := fit_sidebar_label(app.sidebar_ch_labels[slot][:], raw_lbl, 14, text_max_w, bold = use_bold)

		// Consistent monochrome SVG icon or 1:1 DM circular avatar + presence dot (drawn BEFORE .Button).
		if (is_group_dm || is_1on1_dm) && channel_has_typers_locked(app, ch.id, protocol.now_unix()) {
			// Someone is typing in this DM: dots in place of the avatar, as Slack does.
			add_label(app, c, ID_SIDEBAR_LOCK_BASE + dagda.Object_Id(slot), "sidebar.dm_typing", "•••", {side_x + 16, sy^ + 5, 24, 20}, {
				box = .None, color = t.text_secondary, font_size = 13, align = .Center, valign = .Middle, inset = 0,
			})
		} else if is_private {
			add_svg_icon(app, c, ID_SIDEBAR_LOCK_BASE + dagda.Object_Id(slot), "sidebar.lock", IMG_ICON_LOCK, {side_x + 20, sy^ + 9, 14, 14}, icon_col)
		} else if is_group_dm {
			add_svg_icon(app, c, ID_SIDEBAR_LOCK_BASE + dagda.Object_Id(slot), "sidebar.group_dm", IMG_ICON_USERS, {side_x + 19, sy^ + 9, 15, 15}, icon_col)
		} else if is_1on1_dm {
			peer := dm_peer_id(ch.dm_key, app.client_state.me.id)
			if peer == "" {
				for a in app.client_state.actors {
					if a.id != app.client_state.me.id && (a.display_name == ch.name || a.handle == ch.name) {
						peer = a.id
						break
					}
				}
			}
			peer_p := actor_presence_locked(app, peer)
			dm_init := format_initials(app.sidebar_dm_init_bufs[slot][:], ch.name)
			if add_avatar_or_rect(app, c, ID_SIDEBAR_AV_BG_BASE + dagda.Object_Id(slot), "sidebar.dm_av", {side_x + 18, sy^ + 6, 20, 20}, avatar_color_for_name(ch.name), 10, avatar_url_for(app, peer)) {
				dm_init = ""
			}
			add_label(app, c, ID_SIDEBAR_AV_TXT_BASE + dagda.Object_Id(slot), "sidebar.dm_init", dm_init, {side_x + 18, sy^ + 5, 20, 20}, {
				box = .None, color = {255, 255, 255, 255}, font_size = 9, align = .Center, valign = .Middle, inset = 0,
			})
			add_presence_dot(app, c, ID_SIDEBAR_DOT_BASE + dagda.Object_Id(slot), "sidebar.dm_dot", {side_x + 31, sy^ + 19, 8, 8}, peer_p, row_bg, 1.5)
		} else {
			// Public channel: crisp monochrome SVG # hash icon optically aligned with 14px text and matched to txt_col.
			add_svg_icon(app, c, ID_SIDEBAR_LOCK_BASE + dagda.Object_Id(slot), "sidebar.hash", IMG_ICON_HASH, {side_x + 20, sy^ + 10, 14, 14}, txt_col)
		}

		// Right-aligned crisp unread count pill (drawn BEFORE .Button).
		if is_unread_emphasis {
			u_s := fmt.bprintf(app.sidebar_unread_bufs[slot][:], "%d", unread)
			ux := side_x + side_w - 16 - u_w
			add_rect(app, c, ID_SIDEBAR_UNREAD_BASE + dagda.Object_Id(slot * 2), "sidebar.unread_bg", {ux, sy^ + 7, u_w, 18}, t.accent, radius = 9)
			add_label(app, c, ID_SIDEBAR_UNREAD_BASE + dagda.Object_Id(slot * 2 + 1), "sidebar.unread_txt", u_s, {ux, sy^ + 6, u_w, 19}, {
				box = .None, color = {255, 255, 255, 255}, font_size = 11, align = .Center, valign = .Middle, inset = 0,
			})
		}

		// Bold 14px rich label for unread/active rows (drawn BEFORE transparent .Button).
		if use_bold && len(lbl) > 0 && c.styled_n < MAX_STYLED_TEXTS {
			lbl_id := ID_SIDEBAR_CH_TXT_BASE + dagda.Object_Id(slot)
			add_label(app, c, lbl_id, "sidebar.channel_bold", lbl, {text_x - 16, sy^ + 2, text_max_w + 32, 28}, {
				box = .None, color = t.text_primary, font_size = 14, align = .Left, valign = .Middle, inset = 0,
			}, rich = true)
			app.side.ch_bold_spans[slot][0] = {start = 0, end = len(lbl), style = {bold = true, color = t.text_primary}}
			app.styled_texts[c.styled_n] = {id = lbl_id, spans = app.side.ch_bold_spans[slot][:]}
			c.styled_n += 1

			add_button(app, c, ID_SIDEBAR_CH_BASE + dagda.Object_Id(slot), "sidebar.channel", "", {side_x + 8, sy^, side_w - 16, 32}, {
				fill          = is_active ? ch_active : ch_clear,
				hover         = ch_hover,
				border        = ch_clear,
				text          = ch_clear,
				corner_radius = 7,
				font_size     = 14,
			})
		} else {
			add_button(app, c, ID_SIDEBAR_CH_BASE + dagda.Object_Id(slot), "sidebar.channel", lbl, {side_x + 8, sy^, side_w - 16, 32}, {
				fill          = is_active ? ch_active : ch_clear,
				hover         = ch_hover,
				border        = ch_clear,
				text          = txt_col,
				corner_radius = 7,
				font_size     = 14,
				align         = .Left,
				inset         = btn_inset,
			})
		}
		sy^ += 33
	}

	// 4. Collapsible STARRED section.
	has_starred := false
	for ch in app.client_state.channels {
		if app.client_state.starred_channel_ids[ch.id] {
			has_starred = true
			break
		}
	}
	if has_starred && sy + 24 <= max_sy {
		emit_collapsible_section_header(
			app, c,
			ID_SIDE_SEC_STARRED_CHEV, ID_SIDE_SEC_STARRED_BTN,
			"sidebar.section_starred", "STARRED",
			app.sidebar_collapse_starred,
			side_x, sy, side_w,
			has_plus = false, plus_icon_id = 0, plus_btn_id = 0,
			plus_role = "", plus_tip = "", plus_active = false,
			tip_n = tip_n,
		)
		sy += 24
		if !app.sidebar_collapse_starred {
			for ch in app.client_state.channels {
				if app.client_state.starred_channel_ids[ch.id] {
					emit_sidebar_ch(app, c, ch, &sy, side_x, side_w, max_sy)
				}
			}
		}
		sy += 8
	}

	// 5. Collapsible CHANNELS section (+ quick-create button).
	if sy + 24 <= max_sy {
		emit_collapsible_section_header(
			app, c,
			ID_SIDE_SEC_CHANNELS_CHEV, ID_SIDE_SEC_CHANNELS_BTN,
			"sidebar.section_channels", "CHANNELS",
			app.sidebar_collapse_channels,
			side_x, sy, side_w,
			has_plus = true,
			plus_icon_id = ID_SIDE_NEW_CH_ICON,
			plus_btn_id = ID_BTN_NEW_CH,
			plus_role = "sidebar.new_channel",
			plus_tip = "Create Channel",
			plus_active = app.right_panel == .New_Channel,
			tip_n = tip_n,
		)
		sy += 24
		if !app.sidebar_collapse_channels {
			for ch in app.client_state.channels {
				if ch.kind != "dm" && ch.kind != "group_dm" && !app.client_state.starred_channel_ids[ch.id] {
					emit_sidebar_ch(app, c, ch, &sy, side_x, side_w, max_sy)
				}
			}
		}
		sy += 8
	}

	// 6. Collapsible DIRECT MESSAGES section (+ quick-DM button).
	if sy + 24 <= max_sy {
		emit_collapsible_section_header(
			app, c,
			ID_SIDE_SEC_DMS_CHEV, ID_SIDE_SEC_DMS_BTN,
			"sidebar.section_dms", "DIRECT MESSAGES",
			app.sidebar_collapse_dms,
			side_x, sy, side_w,
			has_plus = true,
			plus_icon_id = ID_SIDE_NEW_DM_ICON,
			plus_btn_id = ID_BTN_NEW_DM,
			plus_role = "sidebar.new_dm",
			plus_tip = "New Direct Message",
			plus_active = app.right_panel == .New_DM,
			tip_n = tip_n,
		)
		sy += 24
		app.side_mates.count = 0
		if !app.sidebar_collapse_dms {
			for ch in app.client_state.channels {
				if (ch.kind == "dm" || ch.kind == "group_dm") && !app.client_state.starred_channel_ids[ch.id] {
					emit_sidebar_ch(app, c, ch, &sy, side_x, side_w, max_sy)
				}
			}
			// Teammates you haven't messaged yet, so everyone is one click away.
			mates := collect_sidebar_teammates(app.client_state.actors[:], app.client_state.channels[:], app.client_state.me.id, app.client_state.online_actor_ids)
			mate_names := prefs_name_display(app)
			for a in mates {
				if app.side_mates.count >= MAX_SIDEBAR_TEAMMATES || sy + 32 > max_sy {
					break
				}
				slot := app.side_mates.count
				id_n := min(len(a.id), len(app.side_mates.id_bufs[slot]))
				copy(app.side_mates.id_bufs[slot][:id_n], a.id[:id_n])
				app.side_mates.id_lens[slot] = id_n
				app.side_mates.count += 1

				raw_name := format_actor_label_for_prefs(mate_names, a.display_name, a.handle, context.temp_allocator)
				mate_lbl := fit_sidebar_label(app.side_mates.labels[slot][:], raw_name, 14, max(side_w - 72, 48))
				mate_init := format_initials(app.side_mates.init_bufs[slot][:], raw_name)
				if add_avatar_or_rect(app, c, ID_SIDE_MATE_AV_BASE + dagda.Object_Id(slot), "sidebar.teammate_av", {side_x + 18, sy + 6, 20, 20}, avatar_color_for_name(raw_name), 10, avatar_url_for(app, a.id)) {
					mate_init = ""
				}
				add_label(app, c, ID_SIDE_MATE_INIT_BASE + dagda.Object_Id(slot), "sidebar.teammate_init", mate_init, {side_x + 18, sy + 5, 20, 20}, {
					box = .None, color = {255, 255, 255, 255}, font_size = 9, align = .Center, valign = .Middle, inset = 0,
				})
				add_presence_dot(app, c, ID_SIDE_MATE_DOT_BASE + dagda.Object_Id(slot), "sidebar.teammate_dot", {side_x + 31, sy + 19, 8, 8}, actor_presence_locked(app, a.id), t.bg_sidebar, 1.5)
				add_button(app, c, ID_SIDE_MATE_BTN_BASE + dagda.Object_Id(slot), "sidebar.teammate", mate_lbl, {side_x + 8, sy, side_w - 16, 32}, {
					fill          = nav_clear,
					hover         = nav_hover,
					border        = nav_clear,
					text          = t.text_secondary,
					corner_radius = 7,
					font_size     = 14,
					align         = .Left,
					inset         = 38,
				})
				sy += 33
			}
		}
		sy += 8
	}

	// 7. First-class collapsible AI AGENTS section (+ opens Workspace & Agents admin panel).
	if sy + 24 <= max_sy {
		agents_admin_active := app.right_panel == .Admin && app.admin_tab == .Agents
		emit_collapsible_section_header(
			app, c,
			ID_SIDE_SEC_AGENTS_CHEV, ID_SIDE_SEC_AGENTS_BTN,
			"sidebar.section_agents", "AI AGENTS",
			app.sidebar_collapse_agents,
			side_x, sy, side_w,
			has_plus = true,
			plus_icon_id = ID_SIDE_NEW_AGENT_ICON,
			plus_btn_id = ID_SIDE_BTN_NEW_AGENT,
			plus_role = "sidebar.new_agent",
			plus_tip = "Workspace & AI Agents",
			plus_active = agents_admin_active,
			tip_n = tip_n,
		)
		sy += 24
		if !app.sidebar_collapse_agents {
			agents := collect_workspace_agents(app.client_state.actors[:], context.temp_allocator)
			name_mode := prefs_name_display(app)
			emitted_agents := 0
			for a in agents {
				if a.status != "active" {
					continue
				}
				if app.side.agent_count >= MAX_SIDEBAR_AGENTS || sy + 32 > max_sy {
					break
				}
				slot := app.side.agent_count
				id_n := min(len(a.id), len(app.side.agent_id_bufs[slot]))
				copy(app.side.agent_id_bufs[slot][:id_n], a.id[:id_n])
				app.side.agent_id_lens[slot] = id_n
				app.side.agent_count += 1
				emitted_agents += 1

				raw_name := format_actor_label_for_prefs(name_mode, a.display_name, a.handle, context.temp_allocator)
				ag_max_w := max(side_w - 72, 48)
				ag_lbl := fit_sidebar_label(app.side.agent_labels[slot][:], raw_name, 14, ag_max_w)

				// Draw bot SVG icon + state dot (amber = Paused, accent = Working, green = Active) BEFORE clickable .Button.
				ag_paused := app.client_state.paused_agent_ids[a.id]
				_, ag_working := client.agent_live_status_locked(&app.client_state, a.id, "", now_me_ts)
				ag_dot_col := t.amber_star if ag_paused else (t.accent_hover if ag_working else t.online_green)
				ag_icon_col := t.text_muted if ag_paused else t.accent_hover
				add_svg_icon(app, c, ID_SIDE_AGENT_ICON_BASE + dagda.Object_Id(slot), "sidebar.agent_icon", IMG_ICON_BOT, {side_x + 19, sy + 9, 15, 15}, ag_icon_col)
				add_rect(app, c, ID_SIDE_AGENT_DOT_BASE + dagda.Object_Id(slot), "sidebar.agent_dot", {side_x + side_w - 25, sy + 13, 7, 7}, ag_dot_col, radius = 4)
				add_button(app, c, ID_SIDE_AGENT_BTN_BASE + dagda.Object_Id(slot), "sidebar.agent", ag_lbl, {side_x + 8, sy, side_w - 16, 32}, {
					fill          = nav_clear,
					hover         = nav_hover,
					border        = nav_clear,
					text          = t.text_secondary,
					corner_radius = 7,
					font_size     = 14,
					align         = .Left,
					inset         = 36,
				})
				sy += 33
			}
			if emitted_agents == 0 && sy + 24 <= max_sy {
				add_label(app, c, ID_SIDE_AGENTS_EMPTY_LBL, "sidebar.agents_empty", "No active agents yet", {side_x + 22, sy + 2, side_w - 36, 22}, {
					box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
				})
			}
		}
	}
	sync.mutex_unlock(&app.client_state.mu)

	// 8. Quieter Bottom Account Footer: subtle 1px top hairline, borderless at rest, soft hover tint.
	// ALL decorative elements (avatar circle, initials, dot, name, status) drawn BEFORE ID_ME_PILL_BG!
	me_y := win_h - me_footer_h
	if app.sync_session.active {
		build_sync_sidebar_dock(app, c, side_x, me_y - SYNC_DOCK_HEIGHT - 6, side_w, tip_n)
	}
	add_rect(app, c, ID_SIDE_ME_HAIRLINE, "sidebar.me_hairline", {side_x + 12, me_y, side_w - 24, 1}, t.border_subtle)

	me_active := app.right_panel == .Status
	me_av_col := avatar_color_for_name(me_display)
	me_dot_col := t.amber_star if me_dnd_active else t.online_green
	footer_rect := dagda.Rect{side_x + 8, me_y + 6, max(side_w - 46, 80), 46}

	me_init_shown := me_init_s
	if add_avatar_or_rect(app, c, ID_ME_AVATAR_BG, "sidebar.me_avatar", {side_x + 16, me_y + 15, 28, 28}, me_av_col, 14, app.avatars.me_url) {
		me_init_shown = ""
	}
	add_label(app, c, ID_ME_AVATAR_TXT, "sidebar.me_initials", me_init_shown, {side_x + 16, me_y + 14, 28, 28}, {
		box = .None, color = {255, 255, 255, 255}, font_size = 11, align = .Center, valign = .Middle, inset = 0,
	})
	if me_away {
		add_presence_dot(app, c, ID_ME_DOT, "sidebar.me_dot", {side_x + 36, me_y + 34, 9, 9}, .Away, t.bg_sidebar)
	} else {
		add_rect(app, c, ID_ME_DOT, "sidebar.me_dot", {side_x + 36, me_y + 34, 9, 9}, me_dot_col, t.bg_sidebar, 2, 5)
	}
	me_txt_w := max(footer_rect.x + footer_rect.width - (side_x + 52) - 4, 40)
	add_label(app, c, ID_ME_NAME, "sidebar.me_name", me_name_s, {side_x + 52, me_y + 11, me_txt_w, 19}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
	})
	add_label(app, c, ID_ME_STATUS, "sidebar.me_status", me_stat_s, {side_x + 52, me_y + 29, me_txt_w, 19}, {
		box = .None, color = me_dnd_active ? t.amber_star : t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	add_button(app, c, ID_ME_PILL_BG, "sidebar.me_card", "", footer_rect, {
		fill          = me_active ? nav_active : nav_clear,
		hover         = nav_hover,
		border        = nav_clear,
		text          = nav_clear,
		corner_radius = 8,
		font_size     = 13,
	})
	if tip_n^ < MAX_TOOLTIPS {
		app.tooltips[tip_n^] = {id = ID_ME_PILL_BG, text = "Set Status & Do Not Disturb"}
		tip_n^ += 1
	}

	// Subtle Preferences gear button on the right (SVG icon BEFORE transparent .Button, non-overlapping).
	gear_x := side_x + side_w - 34
	gear_y := me_y + 16
	add_svg_icon(app, c, ID_PREFS_ME_GEAR_ICON, "sidebar.preferences_icon", IMG_ICON_GEAR, {gear_x + 5, gear_y + 5, 16, 16}, app.prefs.open ? t.accent_hover : t.text_muted)
	gear_fill := nav_active if app.prefs.open else nav_clear
	add_button(app, c, ID_PREFS_ME_GEAR_BTN, "sidebar.preferences_btn", "", {gear_x, gear_y, 26, 26}, {
		fill          = gear_fill,
		hover         = nav_hover,
		border        = app.prefs.open ? t.accent : nav_clear,
		text          = nav_clear,
		corner_radius = 6,
		font_size     = 12,
		align         = .Center,
	})
	if tip_n^ < MAX_TOOLTIPS {
		app.tooltips[tip_n^] = {id = ID_PREFS_ME_GEAR_BTN, text = "Preferences (⌘,)" when ODIN_OS == .Darwin else "Preferences (Ctrl+,)"}
		tip_n^ += 1
	}
}

// Handles clicks on #43 collapsible section headers, AI Agents rows, and AI Agents "+" button.
handle_sidebar_polish_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	switch id {
	case ID_SIDE_SEC_STARRED_BTN, ID_SIDE_SEC_STARRED_CHEV:
		app.sidebar_collapse_starred = !app.sidebar_collapse_starred
		return true
	case ID_SIDE_SEC_CHANNELS_BTN, ID_SIDE_SEC_CHANNELS_CHEV:
		app.sidebar_collapse_channels = !app.sidebar_collapse_channels
		return true
	case ID_SIDE_SEC_DMS_BTN, ID_SIDE_SEC_DMS_CHEV:
		app.sidebar_collapse_dms = !app.sidebar_collapse_dms
		return true
	case ID_SIDE_SEC_AGENTS_BTN, ID_SIDE_SEC_AGENTS_CHEV:
		app.sidebar_collapse_agents = !app.sidebar_collapse_agents
		return true
	case ID_SIDE_BTN_NEW_AGENT, ID_SIDE_NEW_AGENT_ICON:
		if app.right_panel == .Admin && app.admin_tab == .Agents {
			app.right_panel = .None
		} else {
			open_admin_panel(app, .Agents)
		}
		return true
	case ID_SIDE_NEW_CH_ICON:
		if app.right_panel == .New_Channel {
			app.right_panel = .None
		} else {
			open_new_channel_panel(app)
		}
		return true
	case ID_SIDE_NEW_DM_ICON:
		if app.right_panel == .New_DM {
			app.right_panel = .None
		} else {
			open_new_dm_panel(app)
		}
		return true
	}

	// Clicking an AI Agent row in the sidebar opens/starts a DM with that agent.
	agent_slot := -1
	if id >= ID_SIDE_AGENT_BTN_BASE && id < ID_SIDE_AGENT_BTN_BASE + dagda.Object_Id(app.side.agent_count) {
		agent_slot = int(id - ID_SIDE_AGENT_BTN_BASE)
	} else if id >= ID_SIDE_AGENT_ICON_BASE && id < ID_SIDE_AGENT_ICON_BASE + dagda.Object_Id(app.side.agent_count) {
		agent_slot = int(id - ID_SIDE_AGENT_ICON_BASE)
	} else if id >= ID_SIDE_AGENT_DOT_BASE && id < ID_SIDE_AGENT_DOT_BASE + dagda.Object_Id(app.side.agent_count) {
		agent_slot = int(id - ID_SIDE_AGENT_DOT_BASE)
	}
	if agent_slot >= 0 && agent_slot < app.side.agent_count {
		aid_len := app.side.agent_id_lens[agent_slot]
		if aid_len > 0 {
			aid := string(app.side.agent_id_bufs[agent_slot][:aid_len])
			_ = cancel_editing_message(app, focus_composer = false)
			enqueue_job(app, {kind = .Create_DM, str1 = aid})
			return true
		}
	}
	return false
}

// #44 Subtle Loading Skeletons: 5 calm placeholder message rows shown while workspace or channel
// history is loading and 0 messages are present yet.
build_timeline_skeleton :: proc(app: ^Desktop_App, c: ^Builder_Cursor, tl_vp: dagda.Rect) {
	t := app.theme
	skel_av := dagda.Color{32, 35, 49, 255} if t.is_dark else dagda.Color{232, 236, 245, 255}
	skel_bar := dagda.Color{30, 33, 46, 255} if t.is_dark else dagda.Color{236, 239, 247, 255}
	skel_sub := dagda.Color{25, 28, 39, 255} if t.is_dark else dagda.Color{242, 244, 250, 255}

	author_ws := [SKEL_ROW_COUNT]f32{118, 92, 146, 108, 134}
	line1_fracs := [SKEL_ROW_COUNT]f32{0.66, 0.50, 0.76, 0.44, 0.60}
	line2_fracs := [SKEL_ROW_COUNT]f32{0.40, 0.28, 0.54, 0.34, 0.46}

	content_x := tl_vp.x + 68
	max_bar_w := max(tl_vp.width - 96, 120)
	ry := tl_vp.y + 18

	for r in 0 ..< SKEL_ROW_COUNT {
		if ry + 58 > tl_vp.y + tl_vp.height {
			break
		}
		aw := min(author_ws[r], max_bar_w)
		w1 := clamp(math.floor(max_bar_w * line1_fracs[r]), 88, max_bar_w)
		w2 := clamp(math.floor(max_bar_w * line2_fracs[r]), 60, max_bar_w)

		add_rect(app, c, ID_SKEL_AVATAR_BASE + dagda.Object_Id(r), "timeline.skel_avatar", {tl_vp.x + 22, ry + 4, 34, 34}, skel_av, radius = 17)
		add_rect(app, c, ID_SKEL_AUTHOR_BASE + dagda.Object_Id(r), "timeline.skel_author", {content_x, ry + 6, aw, 12}, skel_av, radius = 6)
		add_rect(app, c, ID_SKEL_LINE1_BASE + dagda.Object_Id(r), "timeline.skel_line1", {content_x, ry + 26, w1, 12}, skel_bar, radius = 6)
		add_rect(app, c, ID_SKEL_LINE2_BASE + dagda.Object_Id(r), "timeline.skel_line2", {content_x, ry + 44, w2, 11}, skel_sub, radius = 5)
		ry += 76
	}
}

// #44 Expressive 26px reaction chips & Slack-style inline thread reply preview bar.
// All decorative elements (thread icon, bold count + "View thread ›" label) are emitted
// BEFORE the clickable .Button hit target.
build_msg_footer_pills :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	child_n: ^int,
	vis_idx: int,
	item: Timeline_Item,
	rb: ^Msg_Row_Buf,
	content_x, cur_sub_y, content_w: f32,
) {
	t := app.theme
	px := content_x
	max_px := content_x + content_w
	pill_y := cur_sub_y + 3
	pill_h: f32 = 26

	// 1. Expressive 26px reaction chips.
	if item.rx_count > 0 {
		for k in 0 ..< item.rx_count {
			rx := item.rx_pills[k]
			pill := &rb.rx_pills[rb.rx_pill_count]
			lbl := fmt.bprintf(pill.label_buf[:], "%s %d", rx.emoji, rx.count)
			pill_w := max(math.ceil(sdlhost.measure_text(lbl, 12).width) + 22, 48)
			if px + pill_w > max_px && rb.rx_pill_count > 0 {
				break
			}
			pill_w = min(pill_w, max_px - px)
			en := min(len(rx.emoji), len(pill.emoji_buf))
			copy(pill.emoji_buf[:en], rx.emoji[:en])
			pill.emoji_len = en
			pill.has_mine = rx.has_mine
			pill.btn_id = ID_RX_PILL_BASE + dagda.Object_Id(vis_idx * MAX_RX_PILLS_PER_MSG + k)

			pill_style: dagda.Button_Style
			if rx.has_mine {
				pill_style = {
					fill          = t.is_dark ? dagda.Color{46, 51, 108, 255} : dagda.Color{234, 237, 255, 255},
					hover         = t.is_dark ? dagda.Color{58, 64, 134, 255} : dagda.Color{220, 226, 255, 255},
					border        = t.accent,
					text          = t.is_dark ? dagda.Color{199, 210, 254, 255} : t.accent,
					corner_radius = 13,
					font_size     = 12,
				}
			} else {
				pill_style = {
					fill          = t.bg_surface,
					hover         = t.bg_hover,
					border        = t.border,
					text          = t.text_primary,
					corner_radius = 13,
					font_size     = 12,
				}
			}
			add_button(app, c, pill.btn_id, "message.reaction_pill", lbl, {px, pill_y, pill_w, pill_h}, pill_style)
			append_scroll_child(app, child_n, pill.btn_id)
			px += pill_w + 7
			rb.rx_pill_count += 1
		}
		pill_y += pill_h + 6
	}

	// 2. Crisp Slack-style inline thread reply preview bar.
	if item.msg.reply_count > 0 {
		bar_h: f32 = 28
		count_part := fmt.bprintf(rb.thread_lbl_buf[:], "%d %s", item.msg.reply_count, item.msg.reply_count == 1 ? "reply" : "replies")
		cue_part := "   View thread ›"
		full_bar_lbl := fmt.bprintf(app.side.th_bar_bufs[vis_idx][:], "%s%s", count_part, cue_part)

		text_w := math.ceil(sdlhost.measure_text(full_bar_lbl, 12).width * 1.06)
		bar_w := clamp(32 + text_w + 14, 168, min(content_w, 340))
		rb.thread_btn_id = ID_THREAD_PILL_BASE + dagda.Object_Id(vis_idx)

		accent_fg := t.accent_hover if t.is_dark else t.accent
		bar_fill := dagda.Color{99, 102, 241, 18} if t.is_dark else dagda.Color{79, 70, 229, 12}
		bar_hover := dagda.Color{99, 102, 241, 38} if t.is_dark else dagda.Color{79, 70, 229, 26}
		bar_border := dagda.Color{99, 102, 241, 56} if t.is_dark else dagda.Color{79, 70, 229, 44}

		// Decorative thread icon + bold accent count + muted "View thread ›" drawn FIRST.
		th_icon_id := ID_SIDE_TH_ICON_BASE + dagda.Object_Id(vis_idx)
		add_svg_icon(app, c, th_icon_id, "message.thread_icon", IMG_ICON_THREADS, {content_x + 10, pill_y + 7, 14, 14}, accent_fg)
		append_scroll_child(app, child_n, th_icon_id)

		th_lbl_id := ID_SIDE_TH_CUE_BASE + dagda.Object_Id(vis_idx)
		lbl_w := max(bar_w - 34, 96)
		add_label(app, c, th_lbl_id, "message.thread_cue", full_bar_lbl, {content_x + 30 - 16, pill_y + 4, lbl_w + 32, 22}, {
			box = .None, color = accent_fg, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		}, rich = true)
		append_scroll_child(app, child_n, th_lbl_id)
		if c.styled_n < MAX_STYLED_TEXTS {
			app.side.th_bar_spans[vis_idx][0] = {start = 0, end = len(count_part), style = {bold = true, color = accent_fg}}
			app.side.th_bar_spans[vis_idx][1] = {start = len(count_part), end = len(full_bar_lbl), style = {color = t.text_muted}}
			app.styled_texts[c.styled_n] = {id = th_lbl_id, spans = app.side.th_bar_spans[vis_idx][:]}
			c.styled_n += 1
		}

		// Clickable translucent .Button ON TOP so the entire thread preview bar hit-tests cleanly.
		add_button(app, c, rb.thread_btn_id, "message.thread_pill", "", {content_x, pill_y, bar_w, bar_h}, {
			fill          = bar_fill,
			hover         = bar_hover,
			border        = bar_border,
			text          = {0, 0, 0, 0},
			corner_radius = 8,
			font_size     = 12,
		})
		append_scroll_child(app, child_n, rb.thread_btn_id)
	}
}

// #44 Stable Scroll Anchor:
// - Resets & pins to bottom cleanly when switching channels.
// - Targeted row invalidation on footer/attachment height changes (never jumps user to bottom).
// - Distinguishes prepended older history from newly appended messages so "New messages ↓"
//   only counts new tail arrivals and never fires spuriously on Load_Older.
sync_timeline_scroll_stability :: proc(
	app: ^Desktop_App,
	active_cid: string,
	row_w: f32,
	unread_div_row: int,
) -> (channel_changed: bool) {
	if active_cid != app.side.last_scroll_ch_id {
		channel_changed = true
		n := min(len(active_cid), len(app.side.last_scroll_ch_buf))
		copy(app.side.last_scroll_ch_buf[:n], active_cid[:n])
		app.side.last_scroll_ch_id = string(app.side.last_scroll_ch_buf[:n])
		app.side.last_tail_msg_id = ""
		app.unread_below = 0
		app.last_msg_count = 0
		sdlhost.scroll_invalidate_all(ID_SCROLL_TIMELINE)
		_ = sdlhost.scroll_pin_to_bottom(ID_SCROLL_TIMELINE)
	}

	if (app.last_timeline_w > 0 && math.abs(row_w - app.last_timeline_w) > 1) || unread_div_row != app.last_unread_div_row {
		sdlhost.scroll_invalidate_all(ID_SCROLL_TIMELINE)
	}
	app.last_timeline_w = row_w
	app.last_unread_div_row = unread_div_row

	// Targeted row invalidation when attachment image dimensions finish loading.
	if app.side.att_dirty_for_scroll {
		app.side.att_dirty_for_scroll = false
		for item, idx in app.timeline_items {
			if len(item.msg.attachments) > 0 {
				sdlhost.scroll_invalidate_row(ID_SCROLL_TIMELINE, idx)
			}
		}
	}

	// Re-measure any row whose reaction row, thread preview bar, or date/grouped state changed.
	THREAD_KEY_BIT :: dagda.Object_Id(1 << 63)
	DATE_KEY_BIT   :: dagda.Object_Id(1 << 62)
	for item, idx in app.timeline_items {
		has_rx := item.rx_count > 0
		has_th := item.msg.reply_count > 0
		has_date := len(item.date_label) > 0 || !item.grouped
		row_dirty := false

		if prev_rx, had := app.timeline_row_had_footer[item.row_id]; had && prev_rx != has_rx {
			row_dirty = true
		}
		app.timeline_row_had_footer[item.row_id] = has_rx

		th_key := item.row_id ~ THREAD_KEY_BIT
		if prev_th, had := app.timeline_row_had_footer[th_key]; had && prev_th != has_th {
			row_dirty = true
		}
		app.timeline_row_had_footer[th_key] = has_th

		date_key := item.row_id ~ DATE_KEY_BIT
		if prev_d, had := app.timeline_row_had_footer[date_key]; had && prev_d != has_date {
			row_dirty = true
		}
		app.timeline_row_had_footer[date_key] = has_date

		if row_dirty {
			sdlhost.scroll_invalidate_row(ID_SCROLL_TIMELINE, idx)
		}
	}
	return channel_changed
}

// Updates app.unread_below ONLY for genuinely appended tail messages (ignoring prepended older history).
update_timeline_unread_below :: proc(app: ^Desktop_App, pinned: bool, channel_changed: bool) {
	cur_n := len(app.timeline_items)
	if cur_n == 0 {
		app.side.last_tail_msg_id = ""
		app.unread_below = 0
		app.last_msg_count = 0
		return
	}

	new_tail_id := app.timeline_items[cur_n - 1].msg.id
	if pinned || channel_changed {
		app.unread_below = 0
	} else if app.side.last_tail_msg_id != "" && new_tail_id != app.side.last_tail_msg_id {
		// Count only rows strictly AFTER the previous tail message (prepends never inflate unread_below).
		appended := 0
		for i := cur_n - 1; i >= 0; i -= 1 {
			if app.timeline_items[i].msg.id == app.side.last_tail_msg_id {
				break
			}
			appended += 1
		}
		app.unread_below += appended
	}

	tn := min(len(new_tail_id), len(app.side.last_tail_msg_buf))
	copy(app.side.last_tail_msg_buf[:tn], new_tail_id[:tn])
	app.side.last_tail_msg_id = string(app.side.last_tail_msg_buf[:tn])
	app.last_msg_count = cur_n
}
