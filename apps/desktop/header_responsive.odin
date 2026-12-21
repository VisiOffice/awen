package main

// #41 Simplified Channel Header & #42 Typography Hierarchy + Responsive Tiling Layout
//
// Reserved Object_Id range: 4_600 .. 4_699 (strictly owned by this file).
// Reuses existing header interactive IDs (ID_BTN_STAR, ID_CH_TITLE, ID_CH_TOPIC,
// ID_CH_DET_NOTIF_BTN, ID_BTN_PINS, ID_BTN_SEARCH, ID_BTN_JAM) so all existing
// actions, popovers, shortcuts, and tests stay 100% wired.
//
// Critical Dagda Hit-Testing Rule:
//   Decorative .Rectangle, .Image, and .Label elements are ALWAYS emitted FIRST
//   (underneath), and the transparent clickable .Button (fill = {0,0,0,0}, subtle
//   translucent hover) is ALWAYS emitted LAST (on top) so every pixel hits .Button.

import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:protocol"

// Responsive layout thresholds (logical pixels).
RESPONSIVE_SIDEBAR_COLLAPSE_W :: f32(860)
RESPONSIVE_OVERLAY_DRAWER_W   :: f32(1040)
HEADER_OVERFLOW_MAIN_W        :: f32(540)
HEADER_ICON_BTN_SZ            :: f32(30)
HEADER_ICON_SZ                :: f32(16)

// Reserved Object_Id allocations (4_600 .. 4_699).
ID_HDR_SIDEBAR_BG       :: dagda.Object_Id(4_600)
ID_HDR_SIDEBAR_ICON     :: dagda.Object_Id(4_601)
ID_HDR_SIDEBAR_BTN      :: dagda.Object_Id(4_602)

ID_HDR_STAR_BG          :: dagda.Object_Id(4_604)
ID_HDR_STAR_ICON        :: dagda.Object_Id(4_605)

ID_HDR_TITLE_BG         :: dagda.Object_Id(4_608)
ID_HDR_TITLE_LBL        :: dagda.Object_Id(4_609)
ID_HDR_TITLE_CHEVRON    :: dagda.Object_Id(4_610)

ID_HDR_NOTIF_BG         :: dagda.Object_Id(4_612)
ID_HDR_NOTIF_ICON       :: dagda.Object_Id(4_613)
ID_HDR_NOTIF_DOT        :: dagda.Object_Id(4_614)

ID_HDR_PINS_BG          :: dagda.Object_Id(4_616)
ID_HDR_PINS_ICON        :: dagda.Object_Id(4_617)

ID_HDR_SEARCH_BG        :: dagda.Object_Id(4_618)
ID_HDR_SEARCH_ICON      :: dagda.Object_Id(4_619)

ID_HDR_JAM_BG           :: dagda.Object_Id(4_620)
ID_HDR_JAM_ICON         :: dagda.Object_Id(4_621)
ID_HDR_JAM_LIVE_LBL     :: dagda.Object_Id(4_622)

// Narrow header overflow menu (⋯) + anchored popover (`app.popovers[5]`).
ID_HDR_OVERFLOW_BG      :: dagda.Object_Id(4_630)
ID_HDR_OVERFLOW_ICON    :: dagda.Object_Id(4_631)
ID_HDR_OVERFLOW_BTN     :: dagda.Object_Id(4_632)
ID_HDR_OVERFLOW_POP     :: dagda.Object_Id(4_633)
ID_HDR_OVERFLOW_NOTIFS  :: dagda.Object_Id(4_634)
ID_HDR_OVERFLOW_PINS    :: dagda.Object_Id(4_635)
ID_HDR_OVERFLOW_DETAILS :: dagda.Object_Id(4_636)

// Elevated right-panel overlay drawer scrim (when win_w < 1040).
ID_HDR_DRAWER_SCRIM_BG  :: dagda.Object_Id(4_650)
ID_HDR_DRAWER_SCRIM_BTN :: dagda.Object_Id(4_651)

// Computed pane geometry shared identically by build_canvas and vlist_measure_row.
Responsive_Layout :: struct {
	win_w:                  f32,
	compact:                bool, // win_w < 1040
	auto_collapsed_sidebar: bool, // win_w < 860
	sidebar_visible:        bool,
	show_sidebar_toggle:    bool,
	rail_w:                 f32,
	side_x:                 f32,
	side_w:                 f32,
	main_x:                 f32,
	main_w:                 f32,
	right_panel_open:       bool,
	right_is_overlay:       bool, // true when right_panel_open && win_w < 1040
	right_x:                f32,
	right_w:                f32,
	hdr_w:                  f32,  // uncovered header span available to channel title/buttons
	header_overflow:        bool, // true when main_w < 540 or uncovered hdr_w < 540
}

// Host-thread state owned by #41/#42 (zero heap allocations).
Header_Responsive_State :: struct {
	narrow_sidebar_override: bool,
	was_narrow:              bool,
	overflow_open:           bool,
	overflow_active:         bool,
	right_is_overlay:        bool,
	last_win_w:              f32,
	title_span:              [1]dagda.Text_Style_Span,
	overflow_content:        [3]dagda.Object_Id,
	overflow_items:          [3]dagda.Object_Id,
	// Deterministic viewport override for unit tests (always 0 in production).
	test_win_w:              f32,
	test_win_h:              f32,
}

// Pure responsive tiling geometry calculation for wide, half-screen tiled (~960px),
// and narrow (<860px) Linux/macOS/Windows windows.
compute_responsive_layout :: proc(
	win_w: f32,
	has_rail: bool,
	user_sidebar_hidden: bool,
	right_panel_open: bool,
	narrow_sidebar_override := false,
) -> Responsive_Layout {
	w := max(win_w, 320)
	compact := w < RESPONSIVE_OVERLAY_DRAWER_W
	auto_collapsed := w < RESPONSIVE_SIDEBAR_COLLAPSE_W

	sidebar_visible := narrow_sidebar_override if auto_collapsed else !user_sidebar_hidden
	show_sidebar_toggle := !sidebar_visible || auto_collapsed

	rail_w := (sidebar_visible && has_rail) ? RAIL_W : f32(0)
	side_w := sidebar_visible ? (compact ? f32(216) : SIDEBAR_W) : f32(0)
	side_x := rail_w
	main_x := rail_w + side_w

	right_is_overlay := right_panel_open && compact
	right_w: f32 = 0
	right_x: f32 = w
	main_w: f32 = 0

	if !right_panel_open {
		main_w = max(w - main_x, 300)
		right_x = main_x + main_w
	} else if right_is_overlay {
		// Overlay drawer floats on the right edge; main_w stays full width underneath
		// so conversation text never wraps to narrow unreadable columns.
		right_w = clamp(w - 80, 280, f32(340))
		right_x = max(w - right_w, 0)
		main_w = max(w - main_x, 300)
	} else {
		// Classic side-by-side docked right panel above 1040px.
		right_w = RIGHT_PANEL_W
		main_w = max(w - main_x - right_w, 340)
		right_x = main_x + main_w
	}

	hdr_w := right_is_overlay ? max(right_x - main_x, 200) : main_w
	header_overflow := main_w < HEADER_OVERFLOW_MAIN_W || hdr_w < HEADER_OVERFLOW_MAIN_W

	return {
		win_w                  = w,
		compact                = compact,
		auto_collapsed_sidebar = auto_collapsed,
		sidebar_visible        = sidebar_visible,
		show_sidebar_toggle    = show_sidebar_toggle,
		rail_w                 = rail_w,
		side_x                 = side_x,
		side_w                 = side_w,
		main_x                 = main_x,
		main_w                 = main_w,
		right_panel_open       = right_panel_open,
		right_is_overlay       = right_is_overlay,
		right_x                = right_x,
		right_w                = right_w,
		hdr_w                  = hdr_w,
		header_overflow        = header_overflow,
	}
}

effective_win_size :: proc(app: ^Desktop_App) -> dagda.Size {
	if app.hdr.test_win_w > 0 && app.hdr.test_win_h > 0 {
		return {app.hdr.test_win_w, app.hdr.test_win_h}
	}
	vp, has_vp := sdlhost.current_viewport()
	return has_vp ? vp : dagda.Size{DEFAULT_WIN_W, DEFAULT_WIN_H}
}

responsive_layout_for_app :: proc(app: ^Desktop_App) -> Responsive_Layout {
	win := effective_win_size(app)
	return compute_responsive_layout(
		win.width,
		app.rail_ws_count > 1,
		app.sidebar_hidden,
		app.right_panel != .None,
		app.hdr.narrow_sidebar_override,
	)
}

// Toggles sidebar cleanly in both narrow (<860px auto-collapsed) and wide (>=860px) modes.
toggle_sidebar_responsive :: proc(app: ^Desktop_App) {
	win := effective_win_size(app)
	if win.width < RESPONSIVE_SIDEBAR_COLLAPSE_W {
		app.hdr.narrow_sidebar_override = !app.hdr.narrow_sidebar_override
	} else {
		app.sidebar_hidden = !app.sidebar_hidden
	}
}

// Emits a crisp 30x30 monochrome SVG icon button adhering strictly to Dagda's hit-testing order:
//   1. .Rectangle background (bg_id)
//   2. .Image monochrome SVG icon (icon_id)
//   3. optional tiny status dot (.Rectangle)
//   4. transparent clickable .Button ON TOP (btn_id, fill={0,0,0,0}, subtle translucent hover)
@(private = "file")
emit_hdr_icon_button :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	tip_n: ^int,
	bg_id, icon_id, btn_id: dagda.Object_Id,
	role_prefix: string,
	img_id: u64,
	x, y: f32,
	icon_tint: dagda.Color,
	active: bool,
	tip_text: string,
	active_bg: dagda.Color = {},
	active_border: dagda.Color = {},
	dot_id: dagda.Object_Id = 0,
	dot_color: dagda.Color = {},
) {
	t := app.theme
	clear_col := dagda.Color{0, 0, 0, 0}
	glass_hover := dagda.Color{255, 255, 255, 20} if t.is_dark else dagda.Color{15, 23, 42, 14}
	sz := HEADER_ICON_BTN_SZ
	rect := dagda.Rect{x, y, sz, sz}

	fill_col := clear_col
	stroke_col := clear_col
	stroke_w: f32 = 0
	if active {
		fill_col = active_bg.a > 0 ? active_bg : t.accent_soft
		if active_border.a > 0 {
			stroke_col = active_border
			stroke_w = 1
		}
	}

	add_rect(app, c, bg_id, fmt.tprintf("%s.bg", role_prefix), rect, fill_col, stroke_col, stroke_w, 7)

	ic_off := math.floor((sz - HEADER_ICON_SZ) / 2)
	add_svg_icon(app, c, icon_id, fmt.tprintf("%s.icon", role_prefix), img_id, {x + ic_off, y + ic_off, HEADER_ICON_SZ, HEADER_ICON_SZ}, icon_tint)

	if dot_id != 0 && dot_color.a > 0 {
		add_rect(app, c, dot_id, fmt.tprintf("%s.dot", role_prefix), {x + sz - 9, y + 5, 5, 5}, dot_color, radius = 3)
	}

	// Transparent .Button emitted LAST so 100% of the 30x30 rect (including dead-center icon) hits .Button.
	add_button(app, c, btn_id, role_prefix, "", rect, {
		fill          = clear_col,
		hover         = glass_hover,
		border        = clear_col,
		text          = clear_col,
		corner_radius = 7,
		font_size     = 12,
		align         = .Center,
	})

	if tip_text != "" && tip_n^ < MAX_TOOLTIPS {
		tip_s := fmt.bprintf(app.tooltip_bufs[tip_n^][:], "%s", tip_text)
		app.tooltips[tip_n^] = {id = btn_id, text = tip_s}
		tip_n^ += 1
	}
}

// Renders the calm Slack-inspired single-row channel header:
//   [Sidebar toggle if collapsed]  ☆  # general ⌄   Channel topic          🔔  📌  🔍  🎧
// Collapses Notifs & Pins into a single ⋯ overflow popover button when main_w/hdr_w < 540.
build_channel_header :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	layout: Responsive_Layout,
	top_y: f32,
	active_ch: protocol.Channel,
	has_active: bool,
	is_starred: bool,
	tip_n: ^int,
) {
	t := app.theme
	main_x := layout.main_x
	main_w := layout.main_w
	clear_col := dagda.Color{0, 0, 0, 0}
	glass_hover := dagda.Color{255, 255, 255, 20} if t.is_dark else dagda.Color{15, 23, 42, 14}
	mod_s := "⌘" when ODIN_OS == .Darwin else "Ctrl+"

	// Full-width header background & hairline divider.
	add_rect(app, c, ID_BG_HEADER, "header.bg", {main_x, top_y, main_w, HEADER_H}, t.bg_header)
	add_rect(app, c, ID_DIVIDER_HEADER, "header.divider", {main_x, top_y + HEADER_H - 1, main_w, 1}, t.border)

	// Snapshot active Sync & per-channel notification level under lock.
	has_active_jam := false
	notif_level := "all"
	if has_active {
		sync.mutex_lock(&app.client_state.mu)
		if j, ok := app.client_state.active_jam_by_channel[active_ch.id]; ok && j.id != "" {
			has_active_jam = true
		}
		notif_level = effective_channel_notif_level(app, app.client_state.notif_level_by_channel[active_ch.id])
		sync.mutex_unlock(&app.client_state.mu)
	}

	btn_y := top_y + math.floor((HEADER_H - HEADER_ICON_BTN_SZ) / 2)
	gap: f32 = 4

	// 1. Right-aligned action cluster (inside uncovered hdr_w so buttons stay visible beside overlay drawers).
	rx := main_x + layout.hdr_w - 14

	// 1a. Sync (quiet monochrome headphones icon at rest; vibrant live green pill when active!).
	if has_active_jam {
		pill_w: f32 = 92
		rx -= pill_w
		live_bg := dagda.Color{22, 163, 74, 255} if !t.is_dark else dagda.Color{22, 163, 74, 235}
		live_border := dagda.Color{34, 197, 94, 255}
		live_hover := dagda.Color{255, 255, 255, 30}
		add_rect(app, c, ID_HDR_JAM_BG, "header.jam_live_bg", {rx, btn_y, pill_w, HEADER_ICON_BTN_SZ}, live_bg, live_border, 1, 15)
		add_svg_icon(app, c, ID_HDR_JAM_ICON, "header.jam_icon", IMG_ICON_HEADPHONES, {rx + 10, btn_y + 7, 15, 15}, {255, 255, 255, 255})
		add_label(app, c, ID_HDR_JAM_LIVE_LBL, "header.jam_live_lbl", "Sync live", {rx + 28, btn_y, pill_w - 34, HEADER_ICON_BTN_SZ}, {
			box = .None, color = {255, 255, 255, 255}, font_size = 12, align = .Left, valign = .Middle, inset = 0,
		})
		add_button(app, c, ID_BTN_JAM, "header.jam", "", {rx, btn_y, pill_w, HEADER_ICON_BTN_SZ}, {
			fill = clear_col, hover = live_hover, border = clear_col, text = clear_col, corner_radius = 15, font_size = 12,
		})
		if tip_n^ < MAX_TOOLTIPS {
			tip_s := fmt.bprintf(app.tooltip_bufs[tip_n^][:], "Sync live: join the call in this channel (%s⇧H)", mod_s)
			app.tooltips[tip_n^] = {id = ID_BTN_JAM, text = tip_s}
			tip_n^ += 1
		}
	} else {
		rx -= HEADER_ICON_BTN_SZ
		jam_tip := fmt.tprintf("Start a Sync: a live voice and video call with this channel (%sShift+H)", mod_s) when ODIN_OS != .Darwin else "Start a Sync: a live voice and video call with this channel (⌘⇧H)"
		emit_hdr_icon_button(
			app, c, tip_n,
			ID_HDR_JAM_BG, ID_HDR_JAM_ICON, ID_BTN_JAM,
			"header.jam", IMG_ICON_HEADPHONES,
			rx, btn_y, t.text_secondary, false, jam_tip,
		)
	}
	rx -= gap

	// 1b. Search icon button.
	rx -= HEADER_ICON_BTN_SZ
	search_active := app.right_panel == .Search
	search_tip := fmt.tprintf("Search messages (%sG)", mod_s)
	emit_hdr_icon_button(
		app, c, tip_n,
		ID_HDR_SEARCH_BG, ID_HDR_SEARCH_ICON, ID_BTN_SEARCH,
		"header.search", IMG_ICON_SEARCH,
		rx, btn_y, search_active ? t.accent_hover : t.text_secondary, search_active, search_tip,
		active_bg = t.accent_soft, active_border = t.accent,
	)
	rx -= gap

	if layout.header_overflow {
		// 1c (narrow): Collapse Notifs & Pins into a single ⋯ overflow icon button (popovers[5]).
		rx -= HEADER_ICON_BTN_SZ
		ov_active := app.hdr.overflow_open || app.ch_det.notif_menu_open || app.right_panel == .Pins
		emit_hdr_icon_button(
			app, c, tip_n,
			ID_HDR_OVERFLOW_BG, ID_HDR_OVERFLOW_ICON, ID_HDR_OVERFLOW_BTN,
			"header.overflow", IMG_ICON_MORE,
			rx, btn_y, ov_active ? t.accent_hover : t.text_secondary, ov_active,
			"More channel actions",
			active_bg = t.accent_soft, active_border = t.accent,
		)
	} else {
		// 1c (normal): Pinned messages icon button.
		rx -= HEADER_ICON_BTN_SZ
		pins_active := app.right_panel == .Pins
		emit_hdr_icon_button(
			app, c, tip_n,
			ID_HDR_PINS_BG, ID_HDR_PINS_ICON, ID_BTN_PINS,
			"header.pins", IMG_ICON_PIN,
			rx, btn_y, pins_active ? t.accent_hover : t.text_secondary, pins_active,
			"Pinned messages",
			active_bg = t.accent_soft, active_border = t.accent,
		)
		rx -= gap

		// 1d (normal): Per-channel Notifications bell icon button (preserves ID_CH_DET_NOTIF_BTN).
		rx -= HEADER_ICON_BTN_SZ
		notif_active := app.ch_det.notif_menu_open
		notif_tint := t.text_secondary
		notif_dot_id := dagda.Object_Id(0)
		notif_dot_col := dagda.Color{}
		if notif_active {
			notif_tint = t.accent_hover
		} else if notif_level == "mentions" {
			notif_tint = t.accent_hover
			notif_dot_id = ID_HDR_NOTIF_DOT
			notif_dot_col = t.accent
		} else if notif_level == "muted" {
			notif_tint = t.amber_star
			notif_dot_id = ID_HDR_NOTIF_DOT
			notif_dot_col = t.amber_star
		}
		notif_tip := fmt.tprintf("Notifications: %s", notif_level_desc(notif_level))
		emit_hdr_icon_button(
			app, c, tip_n,
			ID_HDR_NOTIF_BG, ID_HDR_NOTIF_ICON, ID_CH_DET_NOTIF_BTN,
			"header.notifications", IMG_ICON_ACTIVITY,
			rx, btn_y, notif_tint, notif_active, notif_tip,
			active_bg = t.accent_soft, active_border = t.accent,
			dot_id = notif_dot_id, dot_color = notif_dot_col,
		)
	}

	right_cluster_left := rx

	// 2. Left-aligned navigation & channel identity cluster.
	lx := main_x + 12

	// 2a. Sidebar toggle icon button when sidebar is collapsed or window is narrow (<860px).
	if layout.show_sidebar_toggle {
		side_tip := fmt.tprintf("Toggle sidebar (%sShift+D)", mod_s) when ODIN_OS != .Darwin else "Toggle sidebar (⌘⇧D)"
		side_open_narrow := layout.auto_collapsed_sidebar && layout.sidebar_visible
		emit_hdr_icon_button(
			app, c, tip_n,
			ID_HDR_SIDEBAR_BG, ID_HDR_SIDEBAR_ICON, ID_HDR_SIDEBAR_BTN,
			"header.sidebar_toggle", IMG_ICON_SIDEBAR,
			lx, btn_y, side_open_narrow ? t.accent_hover : t.text_secondary, side_open_narrow, side_tip,
			active_bg = t.accent_soft, active_border = t.accent,
		)
		lx += HEADER_ICON_BTN_SZ + 4
	}

	// 2b. Star channel toggle (monochrome SVG star tinted amber when starred).
	star_x := lx
	star_bg := dagda.Color{245, 158, 11, 26} if t.is_dark else dagda.Color{217, 119, 6, 20}
	star_rect := dagda.Rect{star_x, btn_y, HEADER_ICON_BTN_SZ, HEADER_ICON_BTN_SZ}
	star_ic_off := math.floor((HEADER_ICON_BTN_SZ - HEADER_ICON_SZ) / 2)
	add_rect(app, c, ID_HDR_STAR_BG, "header.star.bg", star_rect, is_starred ? star_bg : clear_col, clear_col, 0, 7)
	add_svg_icon(app, c, ID_HDR_STAR_ICON, "header.star.icon", IMG_ICON_STAR, {star_x + star_ic_off, btn_y + star_ic_off, HEADER_ICON_SZ, HEADER_ICON_SZ}, is_starred ? t.amber_star : t.text_muted)
	lx += HEADER_ICON_BTN_SZ + 6

	// 2c. Clickable Channel Title `# general ⌄` (17px bold, opens Channel Details).
	is_active_dm := has_active && (active_ch.kind == "dm" || active_ch.kind == "group_dm")
	raw_name := active_ch.name if has_active else "general"
	max_title_btn_w := max(right_cluster_left - lx - 10, 76)
	chevron_pad: f32 = 30 // 10px left pad + 4px gap + 12px chevron + 4px right pad

	raw_title := raw_name if is_active_dm else fmt.tprintf("# %s", raw_name)
	title_disp := raw_title
	bold_w := math.ceil(sdlhost.measure_text(title_disp, 17).width * 1.05) + 2
	if bold_w + chevron_pad > max_title_btn_w && len(title_disp) > 4 {
		cut := max(int((max_title_btn_w - chevron_pad) / 9.5), 4)
		for cut > 3 {
			cand := truncate_preview(raw_title, cut, context.temp_allocator)
			cw := math.ceil(sdlhost.measure_text(cand, 17).width * 1.05) + 2
			if cw + chevron_pad <= max_title_btn_w || cut <= 4 {
				title_disp = cand
				bold_w = cw
				break
			}
			cut -= 1
		}
	}
	ch_hdr := fmt.bprintf(app.ch_title_buf[:], "%s", title_disp)
	title_btn_w := clamp(bold_w + chevron_pad, 64, max_title_btn_w)
	title_y := top_y + math.floor((HEADER_H - 32) / 2)
	det_active := app.right_panel == .Channel_Details

	// Strict hit-testing order: emit ALL decorative bg/text/icon elements FIRST,
	// then emit transparent clickable .Button elements ON TOP so zero .Label/.Image ever obscures any button.
	add_rect(
		app, c, ID_HDR_TITLE_BG, "header.title_bg",
		{lx, title_y, title_btn_w, 32},
		det_active ? t.accent_soft : clear_col,
		det_active ? t.accent : clear_col,
		det_active ? f32(1) : f32(0),
		7,
	)
	text_x := lx + 10
	text_w := max(title_btn_w - chevron_pad + 4, 24)
	add_label(app, c, ID_HDR_TITLE_LBL, "header.title_text", ch_hdr, {text_x - 16, title_y, text_w + 32, 32}, {
		box = .None, color = t.text_primary, font_size = 17, align = .Left, valign = .Middle, inset = 0,
	}, rich = true)
	if len(ch_hdr) > 0 && c.styled_n < MAX_STYLED_TEXTS {
		app.hdr.title_span[0] = {start = 0, end = len(ch_hdr), style = {bold = true, color = t.text_primary}}
		app.styled_texts[c.styled_n] = {id = ID_HDR_TITLE_LBL, spans = app.hdr.title_span[:]}
		c.styled_n += 1
	}
	add_svg_icon(
		app, c, ID_HDR_TITLE_CHEVRON, "header.title_chevron", IMG_ICON_CHEVRON,
		{lx + title_btn_w - 17, title_y + 10, 12, 12},
		det_active ? t.accent_hover : t.text_muted,
	)
	add_button(app, c, ID_BTN_STAR, "header.star", "", star_rect, {
		fill          = clear_col,
		hover         = glass_hover,
		border        = clear_col,
		text          = clear_col,
		corner_radius = 7,
		font_size     = 12,
		align         = .Center,
	})
	if tip_n^ < MAX_TOOLTIPS {
		tip_s := fmt.bprintf(app.tooltip_bufs[tip_n^][:], "%s", is_starred ? "Unstar channel" : "Star channel")
		app.tooltips[tip_n^] = {id = ID_BTN_STAR, text = tip_s}
		tip_n^ += 1
	}
	add_button(app, c, ID_CH_TITLE, "channel.title", "", {lx, title_y, title_btn_w, 32}, {
		fill          = clear_col,
		hover         = glass_hover,
		border        = clear_col,
		text          = clear_col,
		corner_radius = 7,
		font_size     = 17,
		align         = .Left,
	})
	if tip_n^ < MAX_TOOLTIPS {
		app.tooltips[tip_n^] = {id = ID_CH_TITLE, text = "Channel details & members"}
		tip_n^ += 1
	}
	lx += title_btn_w + 10

	// 2d. Calm inline channel topic (shown only when there is clean room without button collision).
	topic_w := right_cluster_left - lx - 12
	if has_active && strings.trim_space(active_ch.topic) != "" && topic_w >= 84 {
		raw_topic := strings.trim_space(active_ch.topic)
		topic_disp := raw_topic
		tw := math.ceil(sdlhost.measure_text(topic_disp, 12).width)
		if tw > topic_w {
			cut := max(int(topic_w / 6.8), 6)
			for cut > 3 {
				cand := truncate_preview(raw_topic, cut, context.temp_allocator)
				cw := math.ceil(sdlhost.measure_text(cand, 12).width)
				if cw <= topic_w || cut <= 4 {
					topic_disp = cand
					break
				}
				cut -= 1
			}
		}
		ch_top := fmt.bprintf(app.ch_topic_buf[:], "%s", topic_disp)
		if ch_top != "" {
			add_label(app, c, ID_CH_TOPIC, "channel.topic", ch_top, {lx, top_y + math.floor((HEADER_H - 22) / 2), topic_w, 22}, {
				box = .None, color = t.text_muted, font_size = 12, align = .Left, valign = .Middle, inset = 0,
			})
		}
	}
}

// Re-anchors the existing Channel Notifications popover (`popovers[3]`) to `ID_HDR_OVERFLOW_BTN`
// when narrow overflow mode hid `ID_CH_DET_NOTIF_BTN`, so Notifications stays fully functional.
sync_narrow_notif_popover_anchor :: proc(app: ^Desktop_App, layout: Responsive_Layout) {
	if layout.header_overflow && app.popovers[3].anchor == .Element && app.popovers[3].anchor_id == ID_CH_DET_NOTIF_BTN {
		app.popovers[3].anchor_id = ID_HDR_OVERFLOW_BTN
	}
}

// Emits the narrow header overflow menu popover (`app.popovers[5]`).
build_header_overflow_popover :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	layout: Responsive_Layout,
) {
	if !layout.header_overflow {
		app.hdr.overflow_open = false
		app.popovers[5] = {}
		return
	}
	if !app.hdr.overflow_open {
		app.popovers[5] = {}
		return
	}
	t := app.theme
	pop_w: f32 = 224
	pad: f32 = 6
	row_h: f32 = 34

	py := pad
	add_label(app, c, ID_HDR_OVERFLOW_NOTIFS, "hdr_overflow.notifs", "Channel Notifications…", {pad, py, pop_w - 2 * pad, row_h}, {
		box = .None, color = t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 10,
	})
	py += row_h
	add_label(app, c, ID_HDR_OVERFLOW_PINS, "hdr_overflow.pins", "Pinned Messages", {pad, py, pop_w - 2 * pad, row_h}, {
		box = .None, color = app.right_panel == .Pins ? t.accent_hover : t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 10,
	})
	py += row_h
	add_label(app, c, ID_HDR_OVERFLOW_DETAILS, "hdr_overflow.details", "Channel Details", {pad, py, pop_w - 2 * pad, row_h}, {
		box = .None, color = app.right_panel == .Channel_Details ? t.accent_hover : t.text_primary, font_size = 13, align = .Left, valign = .Middle, inset = 10,
	})
	py += row_h

	app.hdr.overflow_content = {
		ID_HDR_OVERFLOW_NOTIFS,
		ID_HDR_OVERFLOW_PINS,
		ID_HDR_OVERFLOW_DETAILS,
	}
	app.hdr.overflow_items = {
		ID_HDR_OVERFLOW_NOTIFS,
		ID_HDR_OVERFLOW_PINS,
		ID_HDR_OVERFLOW_DETAILS,
	}
	app.popovers[5] = {
		info      = {id = ID_HDR_OVERFLOW_POP, role = "header.overflow_popover"},
		anchor    = .Element,
		anchor_id = ID_HDR_OVERFLOW_BTN,
		side      = .Below,
		size      = {pop_w, py + pad},
		content   = app.hdr.overflow_content[:],
		items     = app.hdr.overflow_items[:],
	}
}

// Emits a subtle dim scrim over the conversation area left of the elevated overlay drawer
// so clicking the conversation area cleanly closes the drawer.
build_right_panel_overlay_scrim :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	layout: Responsive_Layout,
	top_y, content_h: f32,
) {
	scrim_x := layout.main_x
	scrim_y := top_y + HEADER_H
	scrim_w := max(layout.right_x - layout.main_x, 0)
	scrim_h := max(content_h - HEADER_H, 0)
	if scrim_w <= 0 || scrim_h <= 0 {
		return
	}
	t := app.theme
	scrim_col := dagda.Color{0, 0, 0, 92} if t.is_dark else dagda.Color{15, 23, 42, 46}
	clear_col := dagda.Color{0, 0, 0, 0}

	add_rect(app, c, ID_HDR_DRAWER_SCRIM_BG, "panel.overlay_scrim", {scrim_x, scrim_y, scrim_w, scrim_h}, scrim_col)
	add_button(app, c, ID_HDR_DRAWER_SCRIM_BTN, "panel.overlay_dismiss", "", {scrim_x, scrim_y, scrim_w, scrim_h}, {
		fill          = clear_col,
		hover         = clear_col,
		border        = clear_col,
		text          = clear_col,
		corner_radius = 0,
		font_size     = 1,
	})
}

// Click handler for #41/#42 header & overlay drawer controls.
handle_header_responsive_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	switch id {
	case ID_HDR_SIDEBAR_BTN:
		app.hdr.overflow_open = false
		toggle_sidebar_responsive(app)
		return true

	case ID_HDR_OVERFLOW_BTN:
		app.hdr.overflow_open = !app.hdr.overflow_open
		if app.hdr.overflow_open {
			app.ws_picker_open = false
			app.emoji_picker_open = false
			app.emoji_picker_msg_id = ""
			app.ch_det.notif_menu_open = false
			close_msg_popovers(app)
		}
		return true

	case ID_HDR_DRAWER_SCRIM_BTN:
		app.right_panel = .None
		return true
	}
	return false
}

// Popover event handler for the narrow header overflow menu (`popovers[5]`).
handle_header_overflow_popover :: proc(app: ^Desktop_App, ev: sdlhost.Popover_Event) -> bool {
	if ev.popover_id != ID_HDR_OVERFLOW_POP {
		return false
	}
	switch ev.kind {
	case .Highlight:
		return false
	case .Dismiss:
		app.hdr.overflow_open = false
		return true
	case .Accept:
		app.hdr.overflow_open = false
		switch ev.item_id {
		case ID_HDR_OVERFLOW_NOTIFS:
			app.ws_picker_open = false
			app.emoji_picker_open = false
			app.emoji_picker_msg_id = ""
			close_msg_popovers(app)
			app.ch_det.notif_menu_open = true
		case ID_HDR_OVERFLOW_PINS:
			app.right_panel = app.right_panel == .Pins ? .None : .Pins
		case ID_HDR_OVERFLOW_DETAILS:
			toggle_channel_details_panel(app)
		}
		return true
	}
	return false
}
