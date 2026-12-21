package main

// #37 Native In-App LiveKit Audio/Video Syncs (UI Panel & Compact Sidebar Dock)
//
// Reserved Object_Id range: 7_000 .. 7_299 (ID_SYNC_*)
//
// Provides:
//   - Right_Panel_Mode.Sync: full in-app Sync drawer with connection status,
//     optional live video/screen-share stage, 2-column participant tiles with
//     speaking indicators, Mic/Cam/Screen/Browser/Leave/End controls, live
//     `jam.transcript` feed, and manual transcript note submission.
//   - Compact sidebar Sync dock bar (64px tall) anchored right above the bottom
//     account footer whenever a Sync is active, giving 1-click Mute, Open Panel,
//     and Leave even while browsing other channels or threads.

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"

// ============================================================================
// Reserved Object_Id Allocations: 7_000 .. 7_299
// ============================================================================

// Right-panel Sync header & status card (7_000 .. 7_019)
ID_SYNC_HDR_CARD       :: dagda.Object_Id(7_000)
ID_SYNC_HDR_DOT        :: dagda.Object_Id(7_001)
ID_SYNC_HDR_TITLE      :: dagda.Object_Id(7_002)
ID_SYNC_HDR_STATUS     :: dagda.Object_Id(7_003)
ID_SYNC_HDR_ERR        :: dagda.Object_Id(7_004)
ID_SYNC_BROWSER_BTN    :: dagda.Object_Id(7_005)

// Video / screen-share stage (7_020 .. 7_029)
ID_SYNC_VIDEO_CARD     :: dagda.Object_Id(7_020)
ID_SYNC_VIDEO_IMG      :: dagda.Object_Id(7_021)
ID_SYNC_VIDEO_BADGE_BG :: dagda.Object_Id(7_022)
ID_SYNC_VIDEO_BADGE    :: dagda.Object_Id(7_023)

// Controls strip (7_030 .. 7_049)
ID_SYNC_CTRL_MIC       :: dagda.Object_Id(7_030)
ID_SYNC_CTRL_CAM       :: dagda.Object_Id(7_031)
ID_SYNC_CTRL_SCREEN    :: dagda.Object_Id(7_032)
ID_SYNC_CTRL_LEAVE     :: dagda.Object_Id(7_033)
ID_SYNC_CTRL_END       :: dagda.Object_Id(7_034)
ID_SYNC_CTRL_DIV       :: dagda.Object_Id(7_035)

// Participant grid (7_050 .. 7_149 — up to 8 visible tiles * 5 sub-elements)
MAX_SYNC_VISIBLE_TILES :: 8
ID_SYNC_PART_HDR       :: dagda.Object_Id(7_050)
ID_SYNC_TILE_BG_BASE   :: dagda.Object_Id(7_060) // 7_060 .. 7_067
ID_SYNC_TILE_AV_BASE   :: dagda.Object_Id(7_070) // 7_070 .. 7_077
ID_SYNC_TILE_INIT_BASE :: dagda.Object_Id(7_080) // 7_080 .. 7_087
ID_SYNC_TILE_NAME_BASE :: dagda.Object_Id(7_090) // 7_090 .. 7_097
ID_SYNC_TILE_META_BASE :: dagda.Object_Id(7_100) // 7_100 .. 7_107

// Live transcript & notes feed (7_150 .. 7_249)
MAX_SYNC_TRANSCRIPT_ROWS :: 16
ID_SYNC_TR_HDR           :: dagda.Object_Id(7_150)
ID_SYNC_TR_EMPTY         :: dagda.Object_Id(7_151)
ID_SYNC_TR_CARD_BASE     :: dagda.Object_Id(7_160) // 7_160 .. 7_175
ID_SYNC_TR_META_BASE     :: dagda.Object_Id(7_180) // 7_180 .. 7_195
ID_SYNC_TR_BODY_BASE     :: dagda.Object_Id(7_200) // 7_200 .. 7_215

// Manual transcript note composer (7_250 .. 7_259)
ID_SYNC_NOTE_CARD      :: dagda.Object_Id(7_250)
ID_SYNC_NOTE_FLD       :: dagda.Object_Id(7_251)
ID_SYNC_NOTE_SEND_BTN  :: dagda.Object_Id(7_252)

// Compact sidebar docked Sync mini-bar (7_260 .. 7_279)
ID_SYNC_DOCK_CARD      :: dagda.Object_Id(7_260)
ID_SYNC_DOCK_DOT       :: dagda.Object_Id(7_261)
ID_SYNC_DOCK_TITLE     :: dagda.Object_Id(7_262)
ID_SYNC_DOCK_SUB       :: dagda.Object_Id(7_263)
ID_SYNC_DOCK_MIC_BTN   :: dagda.Object_Id(7_264)
ID_SYNC_DOCK_OPEN_BTN  :: dagda.Object_Id(7_265)
ID_SYNC_DOCK_LEAVE_BTN :: dagda.Object_Id(7_266)

SYNC_DOCK_HEIGHT       :: f32(66)
IMG_SYNC_VIDEO_STAGE   :: u64(999_001)
SYNC_VIDEO_IMG_SLOT    :: MAX_CACHED_IMAGES + NUM_UI_ICONS

Sync_UI_Buffers :: struct {
	hdr_title:   [128]u8,
	hdr_status:  [128]u8,
	hdr_err:     [192]u8,
	part_hdr:    [64]u8,
	video_badge: [128]u8,
	tile_init:   [MAX_SYNC_VISIBLE_TILES][4]u8,
	tile_name:   [MAX_SYNC_VISIBLE_TILES][64]u8,
	tile_meta:   [MAX_SYNC_VISIBLE_TILES][64]u8,
	tr_hdr:      [64]u8,
	tr_meta:     [MAX_SYNC_TRANSCRIPT_ROWS][96]u8,
	tr_body:     [MAX_SYNC_TRANSCRIPT_ROWS][256]u8,
	dock_title:  [96]u8,
	dock_sub:    [96]u8,
}

@(private = "file")
sync_conn_label :: proc(st: Sync_Conn_State, native_ok: bool) -> string {
	switch st {
	case .Idle:             return "Not connected"
	case .Connecting:       return "Connecting native audio..."
	case .Connected:        return "Connected · Native LiveKit"
	case .Reconnecting:     return "Reconnecting..."
	case .Browser_Fallback: return "In-app transcripts · Browser media" if !native_ok else "Browser media mode"
	case .Error:            return "Connection issue"
	}
	return "Sync"
}

// Renders the compact docked Sync control bar right above the sidebar account footer.
build_sync_sidebar_dock :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	side_x, dock_y, side_w: f32,
	tip_n: ^int,
) {
	s := &app.sync_session
	sync.mutex_lock(&s.mu)
	active := s.active
	conn := s.conn_state
	mic_on := s.mic_on
	p_count := s.participant_count
	ch_name := sync_str(s.channel_name_buf[:], s.channel_name_len)
	sync.mutex_unlock(&s.mu)

	if !active {
		return
	}

	t := app.theme
	u := &app.sync_ui
	card_x := side_x + 8
	card_w := max(side_w - 16, 120)

	card_bg := dagda.Color{21, 34, 32, 255} if t.is_dark else dagda.Color{232, 248, 240, 255}
	card_bd := dagda.Color{42, 118, 92, 255} if t.is_dark else dagda.Color{134, 212, 178, 255}
	add_rect(app, c, ID_SYNC_DOCK_CARD, "sync.dock_card", {card_x, dock_y, card_w, SYNC_DOCK_HEIGHT}, card_bg, card_bd, 1, 10)

	dot_col := t.online_green if (conn == .Connected || conn == .Browser_Fallback) else (t.amber_star if conn == .Connecting || conn == .Reconnecting else t.danger)
	add_rect(app, c, ID_SYNC_DOCK_DOT, "sync.dock_dot", {card_x + 10, dock_y + 12, 8, 8}, dot_col, radius = 4)

	ch_disp := ch_name if ch_name != "" else "channel"
	title_s := fmt.bprintf(u.dock_title[:], "In Sync · #%s", ch_disp)
	add_label(app, c, ID_SYNC_DOCK_TITLE, "sync.dock_title", title_s, {card_x + 24, dock_y + 6, card_w - 32, 19}, {
		box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
	})

	mic_word := "Mic on" if mic_on else "Muted"
	sub_s := fmt.bprintf(u.dock_sub[:], "%s · %d in call", mic_word, max(p_count, 1))
	add_label(app, c, ID_SYNC_DOCK_SUB, "sync.dock_sub", sub_s, {card_x + 24, dock_y + 22, card_w - 32, 15}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})

	btn_y := dock_y + 39
	btn_h: f32 = 22
	gap: f32 = 5
	usable_w := card_w - 16
	btn_w := (usable_w - gap * 2) / 3

	mic_bg := t.accent if mic_on else t.bg_card
	mic_fg := dagda.Color{255, 255, 255, 255} if mic_on else t.text_secondary
	add_button(app, c, ID_SYNC_DOCK_MIC_BTN, "sync.dock_mic", "Mute" if mic_on else "Unmute", {card_x + 8, btn_y, btn_w, btn_h}, {
		fill = mic_bg, hover = t.accent_hover if mic_on else t.bg_hover, border = mic_bg, text = mic_fg, corner_radius = 6, font_size = 11,
	})
	open_bg := t.bg_card if app.right_panel != .Sync else t.bg_active
	add_button(app, c, ID_SYNC_DOCK_OPEN_BTN, "sync.dock_open", "Panel", {card_x + 8 + btn_w + gap, btn_y, btn_w, btn_h}, {
		fill = open_bg, hover = t.bg_hover, border = t.border_subtle, text = t.text_primary, corner_radius = 6, font_size = 11,
	})
	leave_bg := dagda.Color{164, 42, 54, 255}
	leave_hv := dagda.Color{194, 52, 66, 255}
	add_button(app, c, ID_SYNC_DOCK_LEAVE_BTN, "sync.dock_leave", "Leave", {card_x + 8 + (btn_w + gap) * 2, btn_y, btn_w, btn_h}, {
		fill = leave_bg, hover = leave_hv, border = leave_bg, text = {255, 255, 255, 255}, corner_radius = 6, font_size = 11,
	})

	if tip_n^ < MAX_TOOLTIPS {
		mod_hint := "⌘⇧Space" when ODIN_OS == .Darwin else "Ctrl+Shift+Space"
		app.tooltips[tip_n^] = {id = ID_SYNC_DOCK_MIC_BTN, text = fmt.tprintf("Toggle microphone (%s)", mod_hint)}
		tip_n^ += 1
	}
}

// Renders the full in-app Sync right panel (Right_Panel_Mode.Sync).
build_sync_panel :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	x, y, w, h: f32,
	tip_n: ^int,
) {
	t := app.theme
	u := &app.sync_ui
	s := &app.sync_session

	sync.mutex_lock(&s.mu)
	active := s.active
	conn := s.conn_state
	native_ok := s.native_available
	mic_on := s.mic_on
	cam_on := s.cam_on
	screen_on := s.screen_on
	jam_id := strings.clone(sync_str(s.jam_id_buf[:], s.jam_id_len), context.temp_allocator)
	ch_name := strings.clone(sync_str(s.channel_name_buf[:], s.channel_name_len), context.temp_allocator)
	err_msg := strings.clone(sync_str(s.error_buf[:], s.error_len), context.temp_allocator)
	browser_url := strings.clone(sync_str(s.browser_url_buf[:], s.browser_url_len), context.temp_allocator)
	p_count := s.participant_count
	parts_snap: [MAX_SYNC_PARTICIPANTS]Sync_Participant
	for i in 0 ..< min(p_count, MAX_SYNC_PARTICIPANTS) {
		parts_snap[i] = s.participants[i]
	}
	has_video := s.video_w > 0 && s.video_h > 0 && len(s.video_rgba) >= s.video_w * s.video_h * 4
	vid_w := s.video_w
	vid_h := s.video_h
	vid_img_id := IMG_SYNC_VIDEO_STAGE + (s.video_seq % 4)
	vid_is_screen := s.video_is_screen
	vid_owner := strings.clone(sync_str(s.video_owner_buf[:], s.video_owner_len), context.temp_allocator)
	if has_video {
		app.dagda_images[SYNC_VIDEO_IMG_SLOT] = sdlhost.Image_Source{
			id       = vid_img_id,
			format   = .RGBA,
			width    = vid_w,
			height   = vid_h,
			bytes    = s.video_rgba[:vid_w * vid_h * 4],
			sampling = .Smooth,
		}
	} else {
		app.dagda_images[SYNC_VIDEO_IMG_SLOT] = {}
	}
	sync.mutex_unlock(&s.mu)

	px := x + 14
	pw := max(w - 28, 120)
	cy := y + 60

	// 1. Status Header Card
	hdr_h: f32 = 56 if err_msg == "" else 74
	hdr_bg := dagda.Color{20, 32, 30, 255} if (active && t.is_dark) else (dagda.Color{232, 248, 240, 255} if active else t.bg_card)
	hdr_bd := dagda.Color{44, 122, 94, 255} if active else t.border_subtle
	add_rect(app, c, ID_SYNC_HDR_CARD, "sync.hdr_card", {px, cy, pw, hdr_h}, hdr_bg, hdr_bd, 1, 10)

	dot_col := t.online_green if (active && (conn == .Connected || conn == .Browser_Fallback)) else (t.amber_star if active && (conn == .Connecting || conn == .Reconnecting) else t.text_muted)
	add_rect(app, c, ID_SYNC_HDR_DOT, "sync.hdr_dot", {px + 12, cy + 14, 9, 9}, dot_col, radius = 5)

	hdr_title_s := fmt.bprintf(u.hdr_title[:], "Live Sync · #%s", ch_name if ch_name != "" else "channel") if active else "No active Sync"
	add_label(app, c, ID_SYNC_HDR_TITLE, "sync.hdr_title", hdr_title_s, {px + 28, cy + 8, pw - 116, 20}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 0,
	})

	status_s := fmt.bprintf(u.hdr_status[:], "%s", sync_conn_label(conn, native_ok))
	add_label(app, c, ID_SYNC_HDR_STATUS, "sync.hdr_status", status_s, {px + 28, cy + 28, pw - 116, 18}, {
		box = .None, color = t.text_secondary, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})

	if active && browser_url != "" {
		add_button(app, c, ID_SYNC_BROWSER_BTN, "sync.open_browser", "Browser ↗", {px + pw - 86, cy + 14, 76, 26}, {
			fill = t.bg_card, hover = t.bg_hover, border = t.border, text = t.text_primary, corner_radius = 6, font_size = 11,
		})
		if tip_n != nil && tip_n^ < MAX_TOOLTIPS {
			app.tooltips[tip_n^] = {id = ID_SYNC_BROWSER_BTN, text = "Open this Sync in your web browser"}
			tip_n^ += 1
		}
	}

	if err_msg != "" {
		err_s := fmt.bprintf(u.hdr_err[:], "%s", err_msg)
		add_label(app, c, ID_SYNC_HDR_ERR, "sync.hdr_error", err_s, {px + 12, cy + 50, pw - 24, 18}, {
			box = .None, color = t.danger, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
	}
	cy += hdr_h + 10

	// 2. Live Video / Screen-Share Stage (when an active frame is available)
	if active && has_video && cy + 168 < y + h - 180 {
		stage_h: f32 = 158
		add_rect(app, c, ID_SYNC_VIDEO_CARD, "sync.video_card", {px, cy, pw, stage_h}, {8, 9, 14, 255}, t.border, 1, 10)
		add_el(app, c, {
			info   = {id = ID_SYNC_VIDEO_IMG, role = "sync.video_frame"},
			kind   = .Image,
			bounds = {px + 2, cy + 2, pw - 4, stage_h - 4},
		})
		if c.gr_n < MAX_GRAPHICS {
			app.graphics[c.gr_n] = {
				id        = ID_SYNC_VIDEO_IMG,
				image_id  = vid_img_id,
				image_fit = .Fit,
			}
			c.gr_n += 1
		}
		badge_txt := fmt.bprintf(u.video_badge[:], "%s · %s", vid_owner if vid_owner != "" else "Live", "Screen" if vid_is_screen else "Camera")
		add_rect(app, c, ID_SYNC_VIDEO_BADGE_BG, "sync.video_badge_bg", {px + 8, cy + stage_h - 26, min(pw - 16, 170), 20}, {13, 14, 20, 210}, radius = 6)
		add_label(app, c, ID_SYNC_VIDEO_BADGE, "sync.video_badge", badge_txt, {px + 14, cy + stage_h - 26, min(pw - 28, 158), 20}, {
			box = .None, color = {239, 240, 246, 255}, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})
		cy += stage_h + 10
	}

	// 3. Controls Strip (Mic / Cam / Screen / Leave / End)
	if active {
		gap: f32 = 6
		btn_w := (pw - gap * 2) / 3
		btn_h: f32 = 30

		mic_bg := t.accent if mic_on else t.bg_card
		mic_fg := dagda.Color{255, 255, 255, 255} if mic_on else t.text_secondary
		add_button(app, c, ID_SYNC_CTRL_MIC, "sync.ctrl_mic", "Mic On" if mic_on else "Muted", {px, cy, btn_w, btn_h}, {
			fill = mic_bg, hover = t.accent_hover if mic_on else t.bg_hover, border = mic_bg if mic_on else t.border, text = mic_fg, corner_radius = 7, font_size = 12,
		})

		cam_bg := t.accent if cam_on else t.bg_card
		cam_fg := dagda.Color{255, 255, 255, 255} if cam_on else t.text_secondary
		add_button(app, c, ID_SYNC_CTRL_CAM, "sync.ctrl_cam", "Cam On" if cam_on else "Camera", {px + btn_w + gap, cy, btn_w, btn_h}, {
			fill = cam_bg, hover = t.accent_hover if cam_on else t.bg_hover, border = cam_bg if cam_on else t.border, text = cam_fg, corner_radius = 7, font_size = 12,
		})

		scr_bg := t.online_green if screen_on else t.bg_card
		scr_fg := dagda.Color{10, 18, 14, 255} if screen_on else t.text_secondary
		add_button(app, c, ID_SYNC_CTRL_SCREEN, "sync.ctrl_screen", "Sharing" if screen_on else "Screen", {px + (btn_w + gap) * 2, cy, btn_w, btn_h}, {
			fill = scr_bg, hover = t.bg_hover if !screen_on else scr_bg, border = scr_bg if screen_on else t.border, text = scr_fg, corner_radius = 7, font_size = 12,
		})

		if tip_n != nil && tip_n^ < MAX_TOOLTIPS {
			mod_hint := "⌘⇧Space" when ODIN_OS == .Darwin else "Ctrl+Shift+Space"
			app.tooltips[tip_n^] = {id = ID_SYNC_CTRL_MIC, text = fmt.tprintf("Mute or unmute microphone (%s)", mod_hint)}
			tip_n^ += 1
		}

		cy += btn_h + 6
		half_w := (pw - gap) / 2
		leave_bg := dagda.Color{164, 42, 54, 255}
		leave_hv := dagda.Color{194, 52, 66, 255}
		add_button(app, c, ID_SYNC_CTRL_LEAVE, "sync.ctrl_leave", "Leave Sync", {px, cy, half_w, 28}, {
			fill = leave_bg, hover = leave_hv, border = leave_bg, text = {255, 255, 255, 255}, corner_radius = 7, font_size = 12,
		})
		add_button(app, c, ID_SYNC_CTRL_END, "sync.ctrl_end", "End for All", {px + half_w + gap, cy, half_w, 28}, {
			fill = t.bg_card, hover = leave_bg, border = t.border, text = t.text_secondary, corner_radius = 7, font_size = 12,
		})
		cy += 36
		add_rect(app, c, ID_SYNC_CTRL_DIV, "sync.ctrl_div", {px, cy, pw, 1}, t.border_subtle)
		cy += 10
	}

	// 4. Participant Tiles (2-column grid with speaking rings & colored avatars)
	part_hdr_s := fmt.bprintf(u.part_hdr[:], "PARTICIPANTS (%d)", p_count)
	add_label(app, c, ID_SYNC_PART_HDR, "sync.part_hdr", part_hdr_s, {px, cy, pw, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cy += 22

	visible_tiles := min(p_count, MAX_SYNC_VISIBLE_TILES)
	if visible_tiles > 0 {
		tile_gap: f32 = 8
		tile_w := (pw - tile_gap) / 2
		tile_h: f32 = 54
		max_tile_y := y + h - 220
		for i in 0 ..< visible_tiles {
			col := i % 2
			row := i / 2
			tx := px + f32(col) * (tile_w + tile_gap)
			ty := cy + f32(row) * (tile_h + tile_gap)
			if ty + tile_h > max_tile_y {
				break
			}
			p := &parts_snap[i]
			pname := sync_participant_name(p)
			border_col := t.online_green if p.is_speaking else t.border_subtle
			border_w: f32 = 2 if p.is_speaking else 1
			add_rect(app, c, ID_SYNC_TILE_BG_BASE + dagda.Object_Id(i), "sync.tile_bg", {tx, ty, tile_w, tile_h}, t.bg_card, border_col, border_w, 9)

			av_col := avatar_color_for_name(pname)
			tile_photo := add_avatar_or_rect(app, c, ID_SYNC_TILE_AV_BASE + dagda.Object_Id(i), "sync.tile_av", {tx + 8, ty + 11, 32, 32}, av_col, 8, avatar_url_for(app, sync_participant_identity(p)))
			init_s := "" if tile_photo else sync_format_initials(u.tile_init[i][:], pname)
			add_label(app, c, ID_SYNC_TILE_INIT_BASE + dagda.Object_Id(i), "sync.tile_init", init_s, {tx + 8, ty + 11, 32, 32}, {
				box = .None, color = {255, 255, 255, 255}, font_size = 12, align = .Center, valign = .Middle, inset = 0,
			})

			disp_name := fmt.bprintf(u.tile_name[i][:], "%s (You)", pname) if p.is_local else fmt.bprintf(u.tile_name[i][:], "%s", pname)
			add_label(app, c, ID_SYNC_TILE_NAME_BASE + dagda.Object_Id(i), "sync.tile_name", disp_name, {tx + 46, ty + 9, tile_w - 52, 18}, {
				box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
			})

			meta_s := sync_format_participant_meta(u.tile_meta[i][:], p)
			meta_col := t.online_green if p.is_speaking else t.text_muted
			add_label(app, c, ID_SYNC_TILE_META_BASE + dagda.Object_Id(i), "sync.tile_meta", meta_s, {tx + 46, ty + 27, tile_w - 52, 16}, {
				box = .None, color = meta_col, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
		}
		rows := (visible_tiles + 1) / 2
		used_h := f32(rows) * (tile_h + tile_gap)
		if cy + used_h <= max_tile_y + tile_gap {
			cy += used_h + 6
		} else {
			cy = max_tile_y + 6
		}
	}

	// 5. Live Transcript & Notes Feed + Manual Note Input
	note_area_h: f32 = 56
	note_y := y + h - note_area_h - 10
	transcripts := client.state_list_jam_transcripts(&app.client_state, jam_id, context.temp_allocator)
	tr_hdr_s := fmt.bprintf(u.tr_hdr[:], "LIVE TRANSCRIPT & NOTES (%d)", len(transcripts))
	add_label(app, c, ID_SYNC_TR_HDR, "sync.tr_hdr", tr_hdr_s, {px, cy, pw, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
	cy += 22

	feed_bottom := note_y - 10
	if len(transcripts) == 0 {
		if cy + 36 <= feed_bottom {
			add_label(app, c, ID_SYNC_TR_EMPTY, "sync.tr_empty", "Live speech transcripts and manual notes appear here.", {px, cy + 4, pw, 32}, {
				box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Top, inset = 0,
			})
		}
	} else {
		row_h: f32 = 46
		row_gap: f32 = 6
		max_rows := min(len(transcripts), MAX_SYNC_TRANSCRIPT_ROWS)
		fit_rows := int((feed_bottom - cy) / (row_h + row_gap))
		show_n := min(max_rows, max(fit_rows, 1))
		start_idx := max(0, len(transcripts) - show_n)
		ry := cy
		for slot in 0 ..< show_n {
			tr := transcripts[start_idx + slot]
			if ry + row_h > feed_bottom {
				break
			}
			add_rect(app, c, ID_SYNC_TR_CARD_BASE + dagda.Object_Id(slot), "sync.tr_card", {px, ry, pw, row_h}, t.bg_card, t.border_subtle, 1, 8)
			time_buf: [24]u8
			ts_s := format_unix_local_time(time_buf[:], tr.created_at, prefs_time_format(app)) if tr.created_at > 0 else "now"
			spk := tr.speaker_label if tr.speaker_label != "" else "Speaker"
			meta_s := fmt.bprintf(u.tr_meta[slot][:], "%s · %s", spk, ts_s)
			add_label(app, c, ID_SYNC_TR_META_BASE + dagda.Object_Id(slot), "sync.tr_meta", meta_s, {px + 10, ry + 5, pw - 20, 15}, {
				box = .None, color = t.accent_hover, font_size = 11, align = .Left, valign = .Middle, inset = 0,
			})
			body_prev := truncate_preview(tr.text, 110, context.temp_allocator)
			body_s := fmt.bprintf(u.tr_body[slot][:], "%s", body_prev)
			add_label(app, c, ID_SYNC_TR_BODY_BASE + dagda.Object_Id(slot), "sync.tr_body", body_s, {px + 10, ry + 21, pw - 20, 20}, {
				box = .None, color = t.text_primary, font_size = 12, align = .Left, valign = .Middle, inset = 0,
			})
			ry += row_h + row_gap
		}
	}

	// Manual transcript note input card anchored at panel bottom
	add_rect(app, c, ID_SYNC_NOTE_CARD, "sync.note_card", {px, note_y, pw, note_area_h}, t.bg_surface, t.border, 1, 10)
	send_w: f32 = 58
	fld_w := max(pw - send_w - 20, 60)
	add_el(app, c, {
		info   = {id = ID_SYNC_NOTE_FLD, role = "sync.note_input"},
		kind   = .Label,
		text   = app.sync_session.note_text,
		bounds = {px + 8, note_y + 10, fld_w, 36},
	})
	has_note := len(strings.trim_space(app.sync_session.note_text)) > 0
	send_bg := t.accent if has_note else t.bg_card
	send_fg := dagda.Color{255, 255, 255, 255} if has_note else t.text_muted
	add_button(app, c, ID_SYNC_NOTE_SEND_BTN, "sync.note_send", "Add", {px + pw - send_w - 8, note_y + 13, send_w, 30}, {
		fill = send_bg, hover = t.accent_hover if has_note else t.bg_hover, border = send_bg, text = send_fg, corner_radius = 7, font_size = 12,
	})
}

@(private = "file")
sync_format_initials :: proc(buf: []u8, name: string) -> string {
	clean := strings.trim_space(name)
	if clean == "" {
		return "?"
	}
	first := clean[0]
	if first >= 'a' && first <= 'z' {
		first -= 32
	}
	second: u8 = 0
	in_space := false
	for i in 1 ..< len(clean) {
		ch := clean[i]
		if ch == ' ' || ch == '-' || ch == '_' {
			in_space = true
		} else if in_space {
			second = ch
			if second >= 'a' && second <= 'z' {
				second -= 32
			}
			break
		}
	}
	if second != 0 {
		buf[0] = first
		buf[1] = second
		return string(buf[:2])
	}
	buf[0] = first
	return string(buf[:1])
}

@(private = "file")
sync_format_participant_meta :: proc(buf: []u8, p: ^Sync_Participant) -> string {
	if p.is_speaking {
		return fmt.bprintf(buf, "Speaking%s", " · Screen" if p.screen_on else (" · Cam" if p.cam_on else ""))
	}
	mic_s := "Mic on" if p.mic_on else "Muted"
	if p.screen_on {
		return fmt.bprintf(buf, "%s · Screen", mic_s)
	}
	if p.cam_on {
		return fmt.bprintf(buf, "%s · Cam", mic_s)
	}
	return fmt.bprintf(buf, "%s", mic_s)
}

// Submits the manual transcript note from ID_SYNC_NOTE_FLD to POST /v1/jams/:id/transcripts.
submit_sync_note :: proc(app: ^Desktop_App) -> bool {
	s := &app.sync_session
	note := strings.trim_space(s.note_text)
	if note == "" {
		return false
	}
	sync.mutex_lock(&s.mu)
	active := s.active
	jam_id := strings.clone(sync_str(s.jam_id_buf[:], s.jam_id_len), context.temp_allocator)
	joined_at := s.joined_at_ms
	sync.mutex_unlock(&s.mu)

	if !active || jam_id == "" {
		return false
	}

	elapsed_ms := max(i64(0), (time.now()._nsec / 1_000_000) - joined_at)
	enqueue_job(app, {
		kind = .Post_Jam_Transcript,
		str1 = jam_id,
		str2 = note,
		num  = elapsed_ms,
	})
	s.note_text = string(s.note_buf[:0])
	_ = sdlhost.request_text_selection(ID_SYNC_NOTE_FLD, 0, 0)
	return true
}

handle_sync_text_changed :: proc(app: ^Desktop_App, id: dagda.Object_Id, new_text: string) -> bool {
	if id != ID_SYNC_NOTE_FLD {
		return false
	}
	n := min(len(new_text), len(app.sync_session.note_buf))
	copy(app.sync_session.note_buf[:n], new_text[:n])
	app.sync_session.note_text = string(app.sync_session.note_buf[:n])
	return true
}

handle_sync_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	if id < dagda.Object_Id(7_000) || id > dagda.Object_Id(7_299) {
		return false
	}
	switch id {
	case ID_SYNC_CTRL_MIC, ID_SYNC_DOCK_MIC_BTN:
		if sync_media_toggle_mic(app) {
			set_status_banner(app, "Sync microphone %s", "unmuted" if app.sync_session.mic_on else "muted")
		}
		return true

	case ID_SYNC_CTRL_CAM:
		if sync_media_toggle_camera(app) {
			set_status_banner(app, "Sync camera %s", "on" if app.sync_session.cam_on else "off")
		}
		return true

	case ID_SYNC_CTRL_SCREEN:
		if sync_media_toggle_screen(app) {
			set_status_banner(app, "Screen sharing %s", "started" if app.sync_session.screen_on else "stopped")
		}
		return true

	case ID_SYNC_BROWSER_BTN:
		sync.mutex_lock(&app.sync_session.mu)
		url := strings.clone(sync_str(app.sync_session.browser_url_buf[:], app.sync_session.browser_url_len), context.temp_allocator)
		sync.mutex_unlock(&app.sync_session.mu)
		if url != "" {
			open_external_url(url)
			set_status_banner(app, "Opened Sync in browser")
		}
		return true

	case ID_SYNC_DOCK_OPEN_BTN:
		app.right_panel = .Sync
		return true

	case ID_SYNC_CTRL_LEAVE, ID_SYNC_DOCK_LEAVE_BTN:
		sync_media_leave(app)
		if app.right_panel == .Sync {
			app.right_panel = .None
		}
		set_status_banner(app, "Left Sync")
		return true

	case ID_SYNC_CTRL_END:
		sync.mutex_lock(&app.sync_session.mu)
		ch_id := strings.clone(sync_str(app.sync_session.channel_id_buf[:], app.sync_session.channel_id_len), context.temp_allocator)
		sync.mutex_unlock(&app.sync_session.mu)
		sync_media_leave(app)
		if app.right_panel == .Sync {
			app.right_panel = .None
		}
		if ch_id != "" {
			enqueue_job(app, {kind = .Leave_Jam, str1 = ch_id})
		}
		return true

	case ID_SYNC_NOTE_SEND_BTN:
		return submit_sync_note(app)
	}
	return false
}
