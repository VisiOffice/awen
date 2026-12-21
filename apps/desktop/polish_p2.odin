package main

// Final P2 Design-Review Polish
//
// Reserved Object_Id range (STRICT): 4_900 .. 4_999
//   1. Smooth short UI transitions (dagda.Element_Transition, respects reduced_motion)
//   2. Unified Rounded Thread Reply Composer Card (matching #40 Unified Composer)
//   3. Saved-Message Indicator at Rest (Clean, Grouped & Compact rows)
//   4. Keyboard Focus Reveal (on_focus_change) + Pointer Cursor Audit (pointer_shape)
//   5. Active Sidebar Channel Pill Alignment polish (in sidebar_polish.odin)

import "core:fmt"
import "core:math"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:protocol"

// Reserved Object_Id allocations (4_900 .. 4_999).
ID_POLISH_THREAD_CARD         :: dagda.Object_Id(4_900)
ID_POLISH_TH_BCAST_BG         :: dagda.Object_Id(4_901)
ID_POLISH_TH_BCAST_BOX        :: dagda.Object_Id(4_902)
ID_POLISH_TH_BCAST_CHK        :: dagda.Object_Id(4_903)
ID_POLISH_TH_BCAST_LBL        :: dagda.Object_Id(4_904)
ID_POLISH_TH_SEND_BG          :: dagda.Object_Id(4_905)
ID_POLISH_TH_SEND_ICON        :: dagda.Object_Id(4_906)

// Per-visible-row saved-message bookmark SVG icon (4_920 .. 4_967, MAX_VISIBLE_MSGS = 48).
ID_POLISH_MSG_SAVED_ICON_BASE :: dagda.Object_Id(4_920)

NUM_UI_TRANSITIONS :: 6

THREAD_COMP_MARGIN_X    :: f32(14)
THREAD_COMP_TOP_PAD     :: f32(8)
THREAD_COMP_BOT_PAD     :: f32(14)
THREAD_COMP_CARD_RADIUS :: f32(10)
THREAD_COMP_BOTTOM_H    :: f32(36)
THREAD_COMP_LINE_H      :: f32(18)
THREAD_COMP_INPUT_VPAD  :: f32(24)
THREAD_COMP_MIN_LINES   :: 1
THREAD_COMP_MAX_LINES   :: 4

Thread_Composer_Layout :: struct {
	card_w:  f32,
	field_w: f32,
	lines:   int,
	input_h: f32,
	card_h:  f32,
	total_h: f32,
}

Polish_P2_State :: struct {
	thread_focused:   bool,
	thread_bcast_buf: [64]u8,
	focused_el_id:    dagda.Object_Id,
	focused_msg_id:   string,
	focused_msg_buf:  [128]u8,
	last_el_count:    int,
	transitions:      [NUM_UI_TRANSITIONS]dagda.Element_Transition,
}

@(private = "file")
p2_copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	if n > 0 {
		copy(dst[:n], src[:n])
	}
	return string(dst[:n])
}

// ============================================================================
// 1. Smooth Short Transitions (dagda.Element_Transition)
// ============================================================================

// Registers short, subtle ease-out transitions for drawers, modals, scrims, and
// the floating hover pill. Newly appearing IDs start at target in Dagda v0.18 so
// headless `--snap` and driver tests never stall or render partial opacity, while
// retargeted state/geometry/color changes animate smoothly and honor reduced_motion.
init_ui_transitions :: proc(app: ^Desktop_App) {
	app.polish.transitions = {
		{
			id         = ID_BG_RIGHT,
			properties = {.Geometry, .Opacity, .Color},
			curve      = dagda.transition_ease_out(130),
		},
		{
			id         = ID_HDR_DRAWER_SCRIM_BG,
			properties = {.Opacity, .Color},
			curve      = dagda.transition_ease_out(120),
		},
		{
			id         = ID_PREFS_CARD,
			properties = {.Geometry, .Opacity, .Color},
			curve      = dagda.transition_ease_out(130),
		},
		{
			id         = ID_PREFS_SCRIM,
			properties = {.Opacity, .Color},
			curve      = dagda.transition_ease_out(120),
		},
		{
			id         = ID_MSG_PILL_BG,
			properties = {.Opacity, .Color},
			curve      = dagda.transition_ease_out(90),
		},
		{
			id         = ID_SIGNIN_MARK_TAIL,
			properties = {.Geometry, .Opacity, .Color},
			curve      = dagda.transition_ease_out(140),
		},
	}
}

// ============================================================================
// 2. Unified Rounded Thread Reply Composer Card (matching #40)
// ============================================================================

thread_composer_can_send :: proc(app: ^Desktop_App) -> bool {
	return len(strings.trim_space(app.thread_text)) > 0
}

compute_thread_composer_layout :: proc(app: ^Desktop_App, panel_w: f32, is_external := false) -> Thread_Composer_Layout {
	card_w := max(panel_w - THREAD_COMP_MARGIN_X * 2, 180)
	field_w := max(card_w - 10, 120)
	lines := clamp(compute_composer_visual_lines(app.thread_text, field_w), THREAD_COMP_MIN_LINES, THREAD_COMP_MAX_LINES)
	input_h := max(f32(lines) * THREAD_COMP_LINE_H + THREAD_COMP_INPUT_VPAD, 48)
	mode_h: f32 = EXT_MODE_ROW_H if is_external else 0
	card_h := mode_h + input_h + THREAD_COMP_BOTTOM_H
	total_h := THREAD_COMP_TOP_PAD + card_h + THREAD_COMP_BOT_PAD
	return {
		card_w  = card_w,
		field_w = field_w,
		lines   = lines,
		input_h = input_h,
		card_h  = card_h,
		total_h = total_h,
	}
}

// Renders the mini Unified Rounded Composer Card pinned at the bottom of the Thread panel.
// Strict Dagda hit-testing invariant: every decorative .Rectangle/.Image/.Label is
// emitted BEFORE its interactive transparent .Button (`ID_THREAD_BROADCAST`, `ID_THREAD_SEND`).
build_unified_thread_composer :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	tip_n: ^int,
	panel_x, comp_y, panel_w: f32,
	ch_name, ch_kind: string,
	is_external := false,
	ext_meta := protocol.External_Thread{},
) {
	sync_composer_field_colors(app)

	t := app.theme
	lay := compute_thread_composer_layout(app, panel_w, is_external)
	internal_mode := is_external && app.ext_ui.thread_internal_mode
	mode_h: f32 = EXT_MODE_ROW_H if is_external else 0

	// Update thread composer placeholder for external threads / internal note mode.
	if app.placeholders[3].id == ID_THREAD_FIELD {
		if internal_mode {
			app.placeholders[3].text = "Write an internal note… (not sent to visitor)"
		} else if is_external {
			if ext_meta.state == "resolved" {
				app.placeholders[3].text = "Reply to reopen & message visitor… (// for note)"
			} else {
				app.placeholders[3].text = "Reply to visitor… (type // for internal note)"
			}
		} else {
			app.placeholders[3].text = "Reply in thread…"
		}
	}

	// Top hairline separating replies list from thread composer area.
	add_rect(app, c, ID_THREAD_COMP_DIV, "thread.comp_div", {panel_x + 1, comp_y, panel_w - 1, 1}, t.border_subtle)

	card_x := panel_x + THREAD_COMP_MARGIN_X
	card_y := comp_y + THREAD_COMP_TOP_PAD
	card_w := lay.card_w
	card_h := lay.card_h

	// 1. Rounded outer composer card container (radius=10, accent border when focused, amber tint in internal note mode).
	card_fill := t.bg_surface
	card_border := t.accent if app.polish.thread_focused else t.border
	if internal_mode {
		nbg, nborder, _, _ := internal_note_colors(t)
		card_fill = nbg
		card_border = nborder
	}
	add_rect(
		app, c,
		ID_POLISH_THREAD_CARD, "thread.composer_card",
		{card_x, card_y, card_w, card_h},
		card_fill, card_border, 1, THREAD_COMP_CARD_RADIUS,
	)

	// 1b. Segmented Reply / Internal note toggle inside the top of external thread composer cards.
	if is_external {
		build_thread_composer_mode_toggle(app, c, internal_mode, card_x, card_y, card_w)
	}

	// 2. Seamless borderless inner multiline thread input (`ID_THREAD_FIELD`),
	//    inset cleanly inside the corner_radius=10 outer card border so the
	//    blended focus border never clips the card's rounded top corners.
	add_el(app, c, {
		info   = {id = ID_THREAD_FIELD, role = "thread.composer"},
		kind   = .Label,
		text   = app.thread_text,
		bounds = {card_x + 5, card_y + mode_h + 3, lay.field_w, lay.input_h - 3},
	})
	add_composer_mention_highlights(app, c, ID_THREAD_FIELD, app.thread_text, app.thread_mention_spans[:])

	// 3. Integrated bottom row inside the card:
	//    Left:  styled pill/checkbox toggle `Also send to #channel` (`ID_THREAD_BROADCAST`) (hidden in internal note mode)
	//    Right: muted-when-empty `IMG_ICON_SEND` button (`ID_THREAD_SEND`)
	bot_y := card_y + mode_h + lay.input_h
	clear_col := dagda.Color{0, 0, 0, 0}
	glass_hover := dagda.Color{255, 255, 255, 18} if t.is_dark else dagda.Color{15, 23, 42, 12}

	// 3a. Right-side Send button geometry (34x28 pill).
	send_w: f32 = 34
	send_h: f32 = 28
	send_x := card_x + card_w - 8 - send_w
	send_y := bot_y + 3

	// 3b. Left-side "Also send to #channel" styled checkbox pill toggle (omitted for internal notes).
	if !internal_mode {
		bcast_x := card_x + 8
		bcast_y := bot_y + 4
		bcast_h: f32 = 26
		max_bcast_w := max(send_x - bcast_x - 8, 96)

		bcast_txt: string
		if ch_kind == "dm" || ch_kind == "group_dm" || ch_name == "" {
			bcast_txt = fmt.bprintf(app.polish.thread_bcast_buf[:], "Also send to %s", ch_name != "" ? "DM" : "channel")
		} else {
			max_ch_chars := max(int((max_bcast_w - 108) / 6.8), 6)
			short_ch := truncate_preview(ch_name, min(max_ch_chars, 18), context.temp_allocator)
			bcast_txt = fmt.bprintf(app.polish.thread_bcast_buf[:], "Also send to #%s", short_ch)
		}
		lbl_measured_w := math.ceil(sdlhost.measure_text(bcast_txt, 11).width) + 6
		bcast_w := clamp(28 + lbl_measured_w + 8, 108, max_bcast_w)

		checked := app.thread_broadcast
		bcast_bg_fill := t.accent_soft if checked else clear_col
		bcast_bg_border := t.accent if checked else clear_col
		bcast_bg_sw: f32 = 1 if checked else 0
		box_fill := t.accent if checked else t.bg_card
		box_border := t.accent if checked else t.text_muted
		bcast_txt_col := (t.accent_hover if t.is_dark else t.accent) if checked else t.text_secondary

		// Decorative broadcast layers FIRST (underneath `ID_THREAD_BROADCAST`).
		add_rect(app, c, ID_POLISH_TH_BCAST_BG, "thread.broadcast_bg", {bcast_x, bcast_y, bcast_w, bcast_h}, bcast_bg_fill, bcast_bg_border, bcast_bg_sw, 7)
		box_x := bcast_x + 7
		box_y := bcast_y + 6
		add_rect(app, c, ID_POLISH_TH_BCAST_BOX, "thread.broadcast_box", {box_x, box_y, 14, 14}, box_fill, box_border, 1.5, 4)
		if checked {
			add_label(app, c, ID_POLISH_TH_BCAST_CHK, "thread.broadcast_chk", "✓", {box_x, box_y - 1, 14, 15}, {
				box = .None, color = {255, 255, 255, 255}, font_size = 10, align = .Center, valign = .Middle, inset = 0,
			})
		}
		add_label(app, c, ID_POLISH_TH_BCAST_LBL, "thread.broadcast_lbl", bcast_txt, {bcast_x + 26, bcast_y + 2, max(bcast_w - 32, 48), bcast_h - 4}, {
			box = .None, color = bcast_txt_col, font_size = 11, align = .Left, valign = .Middle, inset = 0,
		})

		// Interactive transparent .Button ON TOP (`ID_THREAD_BROADCAST`).
		add_button(app, c, ID_THREAD_BROADCAST, "thread.broadcast", "", {bcast_x, bcast_y, bcast_w, bcast_h}, {
			fill          = clear_col,
			hover         = glass_hover,
			border        = clear_col,
			text          = clear_col,
			corner_radius = 7,
			font_size     = 11,
		})
		if tip_n != nil && tip_n^ < MAX_TOOLTIPS {
			app.tooltips[tip_n^] = {id = ID_THREAD_BROADCAST, text = "Also post this reply to the channel"}
			tip_n^ += 1
		}
	}

	// 3c. Right-side muted-when-empty Send icon button (`ID_THREAD_SEND`).
	can_send := thread_composer_can_send(app)
	send_fill := t.accent if can_send else t.bg_card
	send_stroke := t.accent if can_send else t.border
	send_fg := dagda.Color{255, 255, 255, 255} if can_send else t.text_muted
	send_hover := dagda.Color{255, 255, 255, 36} if can_send else glass_hover

	// Decorative Send bg & SVG icon FIRST (underneath `ID_THREAD_SEND`).
	add_rect(app, c, ID_POLISH_TH_SEND_BG, "thread.send_bg", {send_x, send_y, send_w, send_h}, send_fill, send_stroke, 1, 7)
	add_svg_icon(app, c, ID_POLISH_TH_SEND_ICON, "thread.send_icon", IMG_ICON_SEND, {send_x + math.floor((send_w - 14) / 2) + 1, send_y + 7, 14, 14}, send_fg)

	// Interactive transparent .Button ON TOP (`ID_THREAD_SEND`).
	add_button(app, c, ID_THREAD_SEND, "thread.send", "", {send_x, send_y, send_w, send_h}, {
		fill          = clear_col,
		hover         = send_hover,
		border        = clear_col,
		text          = clear_col,
		corner_radius = 7,
		font_size     = 12,
	})
	if tip_n != nil && tip_n^ < MAX_TOOLTIPS {
		if prefs_enter_sends(app) {
			app.tooltips[tip_n^] = {id = ID_THREAD_SEND, text = "Send reply (Enter)"}
		} else {
			app.tooltips[tip_n^] = {id = ID_THREAD_SEND, text = "Send reply (⌘Enter)" when ODIN_OS == .Darwin else "Send reply (Ctrl+Enter)"}
		}
		tip_n^ += 1
	}
}

// ============================================================================
// 4a. Keyboard Focus Reveal (on_focus_change)
// ============================================================================

// Reveals and pins the hovered highlight + floating action pill whenever keyboard
// focus moves onto a message row's interactive element (avatar button, author link,
// reaction pill, thread preview bar, attachment, or floating hover pill button),
// and clears cleanly once focus leaves the timeline.
on_focus_change :: proc(ud: rawptr, change: sdlhost.Focus_Change) -> bool {
	if change.is_scope {
		return false
	}
	app := (^Desktop_App)(ud)
	if !app.signed_in {
		if app.polish.focused_msg_id != "" || app.polish.focused_el_id != 0 {
			app.polish.focused_msg_id = ""
			app.polish.focused_el_id = 0
		}
		return false
	}

	popover_locked := app.emoji_picker_open || app.msg_more_menu_open ||
		(app.msg_popover_mode == .Profile_Card && app.msg_pill.profile_pinned_click)

	if !change.entered {
		if app.polish.focused_el_id == change.id {
			app.polish.focused_el_id = 0
		}
		if app.polish.focused_msg_id != "" {
			app.polish.focused_msg_id = ""
			if !popover_locked && app.hovered_msg_id != "" {
				app.hovered_msg_id = ""
				return true
			}
		}
		return false
	}

	// Focus entered `change.id`.
	app.polish.focused_el_id = change.id

	// 1. Focus entered one of the floating hover pill buttons -> keep its owning row revealed.
	if is_msg_pill_element(change.id) {
		mid := app.msg_pill.pill_msg_id
		if mid != "" {
			app.polish.focused_msg_id = p2_copy_into(app.polish.focused_msg_buf[:], mid)
			if app.hovered_msg_id != mid {
				app.hovered_msg_id = p2_copy_into(app.hovered_msg_buf[:], mid)
				return true
			}
		}
		return false
	}

	// 2. Focus entered an interactive element belonging to a visible message row
	//    (avatar button, author link, reaction pill, thread preview bar, attachment).
	if slot, _, ok := resolve_hovered_timeline_row(app, change.id); ok {
		new_mid := app.msg_pill.vis_msg_ids[slot]
		if new_mid != "" {
			app.polish.focused_msg_id = p2_copy_into(app.polish.focused_msg_buf[:], new_mid)
			if app.hovered_msg_id != new_mid {
				app.hovered_msg_id = p2_copy_into(app.hovered_msg_buf[:], new_mid)
				return true
			}
		}
		return false
	}

	// 3. Focus moved to a non-timeline control (sidebar, header, composer, modal, etc.):
	//    clear keyboard-revealed highlight cleanly unless a message popover locks it.
	changed := false
	if app.polish.focused_msg_id != "" {
		app.polish.focused_msg_id = ""
		changed = true
	}
	if !popover_locked && app.hovered_msg_id != "" {
		app.hovered_msg_id = ""
		changed = true
	}
	return changed
}

// ============================================================================
// 4b. Pointer Cursor Audit (pointer_shape)
// ============================================================================

@(private = "file")
is_msg_unfurl_element :: proc(id: dagda.Object_Id) -> bool {
	if id >= ID_MSG_CARD_BASE && id < ID_MSG_CARD_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS * 12) {
		off := int(id - ID_MSG_CARD_BASE) % 12
		return off == 7 || off == 8 || off == 9
	}
	return false
}

@(private = "file")
is_msg_author_label_element :: proc(id: dagda.Object_Id) -> bool {
	if id >= ID_MSG_CARD_BASE && id < ID_MSG_CARD_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS * 12) {
		return int(id - ID_MSG_CARD_BASE) % 12 == 4
	}
	return false
}

@(private = "file")
is_clickable_popover_item_id :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	for pop in app.popovers {
		if pop.info.id == 0 {
			continue
		}
		for item_id in pop.items {
			if item_id == id {
				return true
			}
		}
	}
	return false
}

@(private = "file")
is_known_text_link_action_id :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	if id >= ID_MSG_HOVER_AUTHOR_BASE && id < ID_MSG_HOVER_AUTHOR_BASE + dagda.Object_Id(MAX_VISIBLE_MSGS) {
		return true
	}
	for i in 0 ..< min(app.inline_target_n, MAX_TEXT_LINKS) {
		if app.inline_targets[i].action_id == id {
			return true
		}
	}
	return false
}

// Returns the appropriate cursor shape for every surface in the desktop app:
//   - .Hand (SDL_SYSTEM_CURSOR_POINTER) over ALL .Buttons (including collapsible
//     sidebar headers, attachment chips/previews, hover pill actions, avatar buttons,
//     reaction pills, thread bars, composer controls), clickable author names,
//     popover items, and unfurl cards.
//   - .Text (I-beam) over all editable text fields.
//   - .Auto over read-only labels so Dagda's hover_shape returns .Hand over exact
//     inline Text_Links (#channels, @mentions, URLs), .Text over selectable message
//     bodies, and .Default over non-selectable labels.
//   - .Default over empty background and non-interactive surfaces.
on_pointer_shape :: proc(ud: rawptr, ev: sdlhost.Hover_Event) -> sdlhost.Pointer_Shape {
	app := (^Desktop_App)(ud)
	if !ev.has_target {
		return .Default
	}
	id := ev.target_id

	// 1. Editable text fields always show I-beam (.Text).
	for eid in app.editable_targets {
		if eid == id {
			return .Text
		}
	}

	// 2. Clickable popover menu items -> Hand cursor.
	if is_clickable_popover_item_id(app, id) {
		return .Hand
	}

	// 3. Message link unfurl cards -> Hand cursor.
	if is_msg_unfurl_element(id) {
		return .Hand
	}

	// 4. Message author name labels (100% covered by author Text_Link) -> Hand cursor.
	if is_msg_author_label_element(id) {
		return .Hand
	}

	// 5. Inspect emitted canvas element kind for this frame.
	n := min(app.polish.last_el_count, MAX_ELEMENTS)
	for i in 0 ..< n {
		el := app.elements[i]
		if el.info.id == id {
			#partial switch el.kind {
			case .Button:
				return .Hand
			case .Label:
				// Delegate to Dagda's hover_shape:
				//   - inline Text_Link hit -> .Hand
				//   - selectable read-only label -> .Text
				//   - plain read-only label -> .Default
				return .Auto
			case:
				return .Default
			}
		}
	}

	// 6. Direct Text_Link action_id fallback.
	if is_known_text_link_action_id(app, id) {
		return .Hand
	}

	return .Default
}
