package main

// #40 Unified Rounded Slack-Style Message Composer
//
// Replaces the 4 disconnected bottom widgets (+ button, rectangular input,
// clock button, purple Send button, plus permanent shortcut hint strip) with
// one cohesive Slack-style rounded card:
//   - Optional integrated top formatting bar (honoring prefs.show_formatting_bar)
//     with subtle internal hairline divider
//   - Seamless borderless auto-growing multiline input (1..5 lines)
//   - Integrated bottom toolbar (+, @, 😊) and muted-when-empty Send | Schedule split pill

import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "core:slice"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

// Reserved Object_Id range: 4_500 .. 4_599 (STRICT ownership for #40).
ID_COMP_FMT_DIV       :: dagda.Object_Id(4_500)
ID_COMP_MENTION_BTN   :: dagda.Object_Id(4_501)
ID_COMP_MENTION_ICON  :: dagda.Object_Id(4_502)
ID_COMP_EMOJI_BTN     :: dagda.Object_Id(4_503)
ID_COMP_EMOJI_ICON    :: dagda.Object_Id(4_504)
ID_COMP_SEND_PILL_BG  :: dagda.Object_Id(4_505)
ID_COMP_SEND_ICON     :: dagda.Object_Id(4_506)
ID_COMP_SEND_DIV      :: dagda.Object_Id(4_507)
ID_COMP_ATTACH_CIRCLE :: dagda.Object_Id(4_508)
ID_COMP_SCHED_ACTIVE  :: dagda.Object_Id(4_509)

COMPOSER_CARD_MARGIN_X :: f32(16)
COMPOSER_OUTER_TOP_PAD :: f32(4)
COMPOSER_OUTER_BOT_PAD :: f32(14)
COMPOSER_CARD_RADIUS   :: f32(12)
COMPOSER_FMT_BAR_H     :: f32(32)
COMPOSER_BOTTOM_BAR_H  :: f32(38)
COMPOSER_LINE_H        :: f32(19) // Matches Dagda multiline ceil(14 * 1.35)
COMPOSER_INPUT_VPAD    :: f32(24) // Matches Dagda multiline 2 * pad_y (12px top + 12px bottom)
COMPOSER_MIN_LINES     :: 1
COMPOSER_MAX_LINES     :: 5

Composer_Layout :: struct {
	card_w:   f32,
	field_w:  f32,
	show_fmt: bool,
	fmt_h:    f32,
	lines:    int,
	input_h:  f32,
	card_h:   f32,
	total_h:  f32,
}

@(private = "file")
Standard_Emoji_Entry :: struct {
	slug:  string,
	emoji: string,
}

@(private = "file")
STANDARD_EMOJI_SHORTCODES := [?]Standard_Emoji_Entry{
	{"thumbsup", "👍"},
	{"heart",    "❤️"},
	{"rocket",   "🚀"},
	{"tada",     "🎉"},
	{"fire",     "🔥"},
	{"eyes",     "👀"},
	{"check",    "✅"},
	{"smile",    "😊"},
	{"joy",      "😂"},
	{"clap",     "👏"},
	{"sparkles", "✨"},
	{"wave",     "👋"},
	{"thinking", "🤔"},
	{"bulb",     "💡"},
	{"100",      "💯"},
}

// Appends matching standard Unicode emoji shortcodes to the composer `:emoji`
// autocomplete popover after any custom workspace emoji.
composer_append_standard_emoji_ac :: proc(app: ^Desktop_App, q: string) {
	for entry in STANDARD_EMOJI_SHORTCODES {
		if app.ac_count >= MAX_POPOVER_ITEMS {
			break
		}
		if q == "" || strings.contains(entry.slug, q) {
			_ = fmt.bprintf(app.ac_labels[app.ac_count][:], "%s  :%s:", entry.emoji, entry.slug)
			_ = fmt.bprintf(app.ac_inserts[app.ac_count][:], "%s ", entry.emoji)
			app.ac_count += 1
		}
	}
}

// Computes the number of visual lines (1..5) needed for `text` inside an editable
// multiline field of width `field_w` at 14pt.
compute_composer_visual_lines :: proc(text: string, field_w: f32) -> int {
	if len(text) == 0 {
		return COMPOSER_MIN_LINES
	}
	view_w := max(field_w - 32, 120)
	hard_lines := count_display_lines(text)

	if m, ok := sdlhost.measure_text_metrics(text, 14, max_width = view_w); ok {
		return clamp(max(m.line_count, hard_lines), COMPOSER_MIN_LINES, COMPOSER_MAX_LINES)
	}

	// Deterministic fallback when no SDL font is loaded (e.g., headless unit tests).
	chars_per_line := max(int(math.floor(view_w / 7.8)), 14)
	total_lines := 0
	p := 0
	for p <= len(text) {
		nl := strings.index_byte(text[p:], '\n')
		seg := text[p:] if nl < 0 else text[p:p + nl]
		vis_chars := 0
		for i in 0 ..< len(seg) {
			if (seg[i] & 0xC0) != 0x80 {
				vis_chars += 1
			}
		}
		seg_lines := max((vis_chars + chars_per_line - 1) / chars_per_line, 1)
		total_lines += seg_lines
		if nl < 0 {
			break
		}
		p += nl + 1
	}
	return clamp(max(total_lines, hard_lines), COMPOSER_MIN_LINES, COMPOSER_MAX_LINES)
}

// Computes full geometry for the unified composer card given current text,
// formatting-bar preference, and main pane width.
compute_composer_layout :: proc(app: ^Desktop_App, main_w: f32) -> Composer_Layout {
	card_w := max(main_w - COMPOSER_CARD_MARGIN_X * 2, 240)
	field_w := max(card_w - 4, 120)
	show_fmt := prefs_show_fmt_toolbar(app)
	fmt_h := show_fmt ? COMPOSER_FMT_BAR_H : f32(0)
	lines := compute_composer_visual_lines(app.composer_text, field_w)
	input_h := f32(lines) * COMPOSER_LINE_H + COMPOSER_INPUT_VPAD
	card_h := fmt_h + input_h + COMPOSER_BOTTOM_BAR_H
	total_h := COMPOSER_OUTER_TOP_PAD + card_h + COMPOSER_OUTER_BOT_PAD
	return {
		card_w   = card_w,
		field_w  = field_w,
		show_fmt = show_fmt,
		fmt_h    = fmt_h,
		lines    = lines,
		input_h  = input_h,
		card_h   = card_h,
		total_h  = total_h,
	}
}

compute_composer_total_height :: proc(app: ^Desktop_App, main_w: f32) -> f32 {
	return compute_composer_layout(app, main_w).total_h
}

// Determines whether the Send split button should be active (accent) vs muted (idle).
composer_can_send :: proc(app: ^Desktop_App, pending_n: int, is_editing: bool) -> bool {
	return len(strings.trim_space(app.composer_text)) > 0 || pending_n > 0 || is_editing
}

// Configures Dagda v0.19 Field_Style entries:
//   - Borderless + rounded-clip (`box = .None, corner_radius = 8`) for unified card composers
//   - Rounded corners (`corner_radius = 8`) for all standalone inputs & modal fields
init_desktop_field_styles :: proc(app: ^Desktop_App) {
	app.field_styles = {
		{id = ID_SIGNIN_SERVER_FLD,        font_size = 14, corner_radius = 8},
		{id = ID_SIGNIN_TOKEN_FLD,         font_size = 14, corner_radius = 8},
		{id = ID_COMPOSER_FIELD,           font_size = 14, corner_radius = 8, box = .None},
		{id = ID_THREAD_FIELD,             font_size = 13, corner_radius = 8, box = .None},
		{id = ID_SEARCH_FIELD,             font_size = 13, corner_radius = 8},
		{id = ID_AGENT_HANDLE_FLD,         font_size = 13, corner_radius = 8},
		{id = ID_AGENT_NAME_FLD,           font_size = 13, corner_radius = 8},
		{id = ID_WS_NAME_FLD,              font_size = 13, corner_radius = 8},
		{id = ID_NEW_CH_NAME_FLD,          font_size = 13, corner_radius = 8},
		{id = ID_NEW_CH_TOPIC_FLD,         font_size = 13, corner_radius = 8},
		{id = ID_NEW_DM_FILTER_FLD,        font_size = 13, corner_radius = 8},
		// #36 Admin Tabs & Custom Emoji
		{id = ID_CEMOJI_SLUG_FLD,          font_size = 13, corner_radius = 8},
		// #32 Channel Details
		{id = ID_CH_DET_NAME_FLD,          font_size = 13, corner_radius = 8},
		{id = ID_CH_DET_TOPIC_FLD,         font_size = 13, corner_radius = 8},
		// #33 Status & Reminders
		{id = ID_STATUS_EMOJI_FLD,         font_size = 14, corner_radius = 8},
		{id = ID_STATUS_TEXT_FLD,          font_size = 13, corner_radius = 8},
		{id = ID_REM_TEXT_FLD,             font_size = 13, corner_radius = 8},
		// #34 Search, Schedule, Forward & Drafts
		{id = ID_SCHED_BODY_FLD,           font_size = 13, corner_radius = 8},
		{id = ID_SCHED_MINS_FLD,           font_size = 13, corner_radius = 8},
		{id = ID_FWD_NOTE_FLD,             font_size = 13, corner_radius = 8},
		// #45 Notifications Preferences v2
		{id = ID_PREFS_NOTIF_KEYWORDS_FLD, font_size = 13, corner_radius = 8},
		// #59 Agents
		{id = ID_DRAFT_EDIT_FLD,           font_size = 12, corner_radius = 8},
		{id = ID_SPAWN_INSTR_FLD,          font_size = 12, corner_radius = 8},
		{id = ID_AG_SET_INSTR_FLD,         font_size = 12, corner_radius = 8},
		{id = ID_AG_SET_MODEL_FLD,         font_size = 12, corner_radius = 8},
		{id = ID_AG_SET_BUDGET_FLD,        font_size = 12, corner_radius = 8},
		{id = ID_AG_SET_AUTO_SCHED_FLD,    font_size = 12, corner_radius = 8},
		{id = ID_AG_SET_AUTO_TZ_FLD,       font_size = 12, corner_radius = 8},
		{id = ID_AG_SET_AUTO_PROMPT_FLD,   font_size = 12, corner_radius = 8},
		// #37 Native LiveKit Syncs
		{id = ID_SYNC_NOTE_FLD,            font_size = 12, corner_radius = 8},
	}
}

// Keeps ID_COMPOSER_FIELD and ID_THREAD_FIELD seamless inside their unified cards:
//   - Dagda v0.19 `Field_Style{box = .None}` natively suppresses fill, resting border,
//     and sharp focus border while keeping global `field_focus_border` crisp for other fields.
//   - Explicit muted placeholder color so borderless cards keep consistent contrast in Light/Dark.
sync_composer_field_colors :: proc(app: ^Desktop_App) {
	t := app.theme
	app.composer_field_colors[0] = {
		id         = ID_COMPOSER_FIELD,
		text       = {t.text_primary.r, t.text_primary.g, t.text_primary.b, t.text_primary.a},
		background = {0, 0, 0, 0},
		border     = {0, 0, 0, 0},
	}
	app.composer_field_colors[1] = {
		id         = ID_THREAD_FIELD,
		text       = {t.text_primary.r, t.text_primary.g, t.text_primary.b, t.text_primary.a},
		background = {0, 0, 0, 0},
		border     = {0, 0, 0, 0},
	}
	if app.placeholders[2].id == ID_COMPOSER_FIELD {
		app.placeholders[2].color = {t.text_muted.r, t.text_muted.g, t.text_muted.b, 255}
	}
	if app.placeholders[3].id == ID_THREAD_FIELD {
		app.placeholders[3].color = {t.text_muted.r, t.text_muted.g, t.text_muted.b, 255}
	}
	app.palette.field_focus_border = app.tokens.accent
}

is_unified_composer_keep_focus_id :: proc(id: dagda.Object_Id) -> bool {
	return id == ID_COMP_MENTION_BTN || id == ID_COMP_EMOJI_BTN
}

// Inserts an autocomplete trigger (`@` or `:`) at the composer caret (with a
// leading space when immediately following non-whitespace), focuses the composer,
// and resets any dismissed autocomplete so the popover opens immediately.
insert_composer_trigger :: proc(app: ^Desktop_App, trigger: string) -> bool {
	if !app.signed_in || len(trigger) == 0 {
		return false
	}
	text := app.composer_text
	n := len(text)
	lo, hi: int
	if app.composer_focused {
		a := clamp(app.composer_anchor, 0, n)
		c := clamp(app.composer_caret, 0, n)
		lo = min(a, c)
		hi = max(a, c)
	} else {
		lo = n
		hi = n
	}

	// Avoid double-inserting the same trigger if the user clicks twice in a row.
	if lo == hi && lo >= len(trigger) && text[lo - len(trigger):lo] == trigger {
		app.composer_focused = true
		app.composer_anchor = lo
		app.composer_caret = lo
		app.composer_dismiss = -1
		_ = sdlhost.request_text_selection(ID_COMPOSER_FIELD, lo, lo)
		return true
	}

	need_space := lo > 0 && text[lo - 1] != ' ' && text[lo - 1] != '\n' && text[lo - 1] != '\t' && text[lo - 1] != '\r'
	prefix := " " if need_space else ""
	next := strings.concatenate({text[:lo], prefix, trigger, text[hi:]}, context.temp_allocator)
	copied := min(len(next), len(app.composer_buf))
	copy(app.composer_buf[:copied], next[:copied])
	app.composer_text = string(app.composer_buf[:copied])

	was_focused := app.composer_focused
	new_pos := clamp(lo + len(prefix) + len(trigger), 0, copied)
	app.composer_focused = true
	app.composer_anchor = new_pos
	app.composer_caret = new_pos
	app.composer_dismiss = -1

	if app.editing_msg_id == "" {
		if cid := app.draft_active_ch_id; cid != "" {
			set_channel_draft(app, cid, app.composer_text)
		}
	}
	_ = sdlhost.request_text_selection(ID_COMPOSER_FIELD, new_pos, new_pos)
	// When clicking @ or 😊 while unfocused, Dagda applies request_text_selection
	// right after this frame rebuild; request one follow-up rebuild so the
	// caret-anchored autocomplete popover opens immediately once focus lands.
	if !was_focused {
		_ = sdlhost.request_rebuild(app.rebuild_handle)
	}
	return true
}

handle_unified_composer_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	switch id {
	case ID_COMP_MENTION_BTN, ID_COMP_MENTION_ICON:
		return insert_composer_trigger(app, "@")
	case ID_COMP_EMOJI_BTN, ID_COMP_EMOJI_ICON:
		return insert_composer_trigger(app, ":")
	}
	return false
}

// Renders the single cohesive Slack-style rounded message composer card.
// Strict Dagda hit-testing invariant: every decorative .Rectangle/.Image is
// emitted BEFORE its interactive transparent .Button so 100% of every button
// (including dead center on icons) clicks reliably.
build_unified_composer :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	tip_n: ^int,
	main_x, comp_y, main_w: f32,
	pending_n: int,
	is_editing: bool,
) {
	sync_composer_field_colors(app)

	t := app.theme
	lay := compute_composer_layout(app, main_w)

	card_x := main_x + COMPOSER_CARD_MARGIN_X
	card_y := comp_y + COMPOSER_OUTER_TOP_PAD
	card_w := lay.card_w
	card_h := lay.card_h

	// 1. Single rounded outer composer card container.
	card_border := t.accent if app.composer_focused else t.border
	add_rect(
		app, c,
		ID_COMPOSER_CARD, "composer.card",
		{card_x, card_y, card_w, card_h},
		t.bg_surface, card_border, 1, COMPOSER_CARD_RADIUS,
	)

	// 2. Integrated top formatting bar (when prefs.show_formatting_bar is enabled) + hairline divider.
	if lay.show_fmt {
		build_composer_formatting_strip(app, c, tip_n, card_x + 10, card_y + 4)
		add_rect(
			app, c,
			ID_COMP_FMT_DIV, "composer.fmt_divider",
			{card_x + 1, card_y + lay.fmt_h, card_w - 2, 1},
			t.border_subtle,
		)
	}

	// 3. Seamless borderless auto-growing multiline text input (1..5 lines).
	input_y := card_y + lay.fmt_h
	add_el(app, c, {
		info   = {id = ID_COMPOSER_FIELD, role = "composer.input"},
		kind   = .Label,
		text   = app.composer_text,
		bounds = {card_x + 2, input_y, lay.field_w, lay.input_h},
	})
	add_composer_mention_highlights(app, c, ID_COMPOSER_FIELD, app.composer_text, app.composer_mention_spans[:])

	// 4. Integrated bottom action toolbar.
	bot_y := input_y + lay.input_h
	icon_btn_y := bot_y + 4
	clear_col := dagda.Color{0, 0, 0, 0}
	icon_hover := dagda.Color{255, 255, 255, 20} if t.is_dark else dagda.Color{15, 23, 42, 14}
	attach_circle_bg := dagda.Color{255, 255, 255, 16} if t.is_dark else dagda.Color{15, 23, 42, 11}

	// Left-side compact 28x28 icon buttons: +, @, 😊
	ix := card_x + 10

	// 4a. Attach (+) circular icon button
	attach_rect := dagda.Rect{ix, icon_btn_y, 28, 28}
	add_rect(app, c, ID_COMP_ATTACH_CIRCLE, "composer.attach_bg", attach_rect, attach_circle_bg, radius = 14)
	add_svg_icon(app, c, ID_COMPOSER_ATTACH_ICON, "composer.attach_icon", IMG_ICON_PLUS, {ix + 7, icon_btn_y + 7, 14, 14}, t.text_secondary)
	add_button(app, c, ID_COMPOSER_ATTACH, "composer.attach", "", attach_rect, {
		fill = clear_col, hover = icon_hover, border = clear_col, text = clear_col, corner_radius = 14, font_size = 14,
	})
	if tip_n^ < MAX_TOOLTIPS {
		app.tooltips[tip_n^] = {id = ID_COMPOSER_ATTACH, text = "Attach file (⌘U)" when ODIN_OS == .Darwin else "Attach file (Ctrl+U)"}
		tip_n^ += 1
	}
	ix += 34

	// 4b. Mention (@) icon button
	mention_rect := dagda.Rect{ix, icon_btn_y, 28, 28}
	add_svg_icon(app, c, ID_COMP_MENTION_ICON, "composer.mention_icon", IMG_ICON_AT, {ix + 6, icon_btn_y + 6, 16, 16}, t.text_secondary)
	add_button(app, c, ID_COMP_MENTION_BTN, "composer.mention", "", mention_rect, {
		fill = clear_col, hover = icon_hover, border = clear_col, text = clear_col, corner_radius = 6, font_size = 14,
	})
	if tip_n^ < MAX_TOOLTIPS {
		app.tooltips[tip_n^] = {id = ID_COMP_MENTION_BTN, text = "Mention someone (@)"}
		tip_n^ += 1
	}
	ix += 32

	// 4c. Emoji (😊) icon button
	emoji_rect := dagda.Rect{ix, icon_btn_y, 28, 28}
	add_svg_icon(app, c, ID_COMP_EMOJI_ICON, "composer.emoji_icon", IMG_ICON_SMILE, {ix + 6, icon_btn_y + 6, 16, 16}, t.text_secondary)
	add_button(app, c, ID_COMP_EMOJI_BTN, "composer.emoji", "", emoji_rect, {
		fill = clear_col, hover = icon_hover, border = clear_col, text = clear_col, corner_radius = 6, font_size = 14,
	})
	if tip_n^ < MAX_TOOLTIPS {
		app.tooltips[tip_n^] = {id = ID_COMP_EMOJI_BTN, text = "Insert emoji (:)"}
		tip_n^ += 1
	}

	// 5. Right-side Muted-when-empty Split Send | Schedule Pill Button
	can_send := composer_can_send(app, pending_n, is_editing)
	sched_open := app.right_panel == .Scheduled

	pill_h: f32 = 30
	send_w: f32 = is_editing ? 52 : 36
	sched_w: f32 = 28
	pill_w := send_w + sched_w
	pill_x := card_x + card_w - 10 - pill_w
	pill_y := bot_y + 3

	pill_fill := t.accent if can_send else t.bg_card
	pill_stroke := t.accent if can_send else t.border
	div_col := dagda.Color{255, 255, 255, 76} if can_send else t.border
	send_fg := dagda.Color{255, 255, 255, 255} if can_send else t.text_muted
	sched_fg := dagda.Color{255, 255, 255, 235} if can_send else (t.accent_hover if sched_open else t.text_muted)
	send_hover := dagda.Color{255, 255, 255, 36} if can_send else (dagda.Color{255, 255, 255, 10} if t.is_dark else dagda.Color{15, 23, 42, 8})
	sched_hover := dagda.Color{255, 255, 255, 36} if can_send else icon_hover

	// Decorative layers FIRST (underneath both interactive buttons):
	add_rect(app, c, ID_COMP_SEND_PILL_BG, "composer.send_pill_bg", {pill_x, pill_y, pill_w, pill_h}, pill_fill, pill_stroke, 1, 8)
	if sched_open && !can_send {
		add_rect(app, c, ID_COMP_SCHED_ACTIVE, "composer.schedule_active", {pill_x + send_w + 1, pill_y + 1, sched_w - 2, pill_h - 2}, t.accent_soft, radius = 6)
	}
	add_rect(app, c, ID_COMP_SEND_DIV, "composer.send_div", {pill_x + send_w, pill_y + 5, 1, pill_h - 10}, div_col)

	if !is_editing {
		add_svg_icon(app, c, ID_COMP_SEND_ICON, "composer.send_icon", IMG_ICON_SEND, {pill_x + math.floor((send_w - 15) / 2) + 1, pill_y + 8, 15, 15}, send_fg)
	}
	add_svg_icon(app, c, ID_COMPOSER_SCHED_ICON, "composer.schedule_icon", IMG_ICON_CHEVRON, {pill_x + send_w + math.floor((sched_w - 13) / 2), pill_y + 9, 13, 13}, sched_fg)

	// Interactive transparent .Button hit targets LAST (on top):
	send_rect := dagda.Rect{pill_x, pill_y, send_w, pill_h}
	add_button(app, c, ID_COMPOSER_SEND, "composer.send", is_editing ? "Save" : "", send_rect, {
		fill = clear_col, hover = send_hover, border = clear_col, text = send_fg, corner_radius = 7, font_size = 12, align = .Center,
	})
	if tip_n^ < MAX_TOOLTIPS {
		if is_editing {
			app.tooltips[tip_n^] = {id = ID_COMPOSER_SEND, text = "Save changes"}
		} else if prefs_enter_sends(app) {
			app.tooltips[tip_n^] = {id = ID_COMPOSER_SEND, text = "Send message (Enter)"}
		} else {
			app.tooltips[tip_n^] = {id = ID_COMPOSER_SEND, text = "Send message (⌘Enter)" when ODIN_OS == .Darwin else "Send message (Ctrl+Enter)"}
		}
		tip_n^ += 1
	}

	sched_rect := dagda.Rect{pill_x + send_w, pill_y, sched_w, pill_h}
	add_button(app, c, ID_COMPOSER_SCHEDULE, "composer.schedule", "", sched_rect, {
		fill = clear_col, hover = sched_hover, border = clear_col, text = clear_col, corner_radius = 7, font_size = 12, align = .Center,
	})
	if tip_n^ < MAX_TOOLTIPS {
		app.tooltips[tip_n^] = {id = ID_COMPOSER_SCHEDULE, text = "Schedule message for later"}
		tip_n^ += 1
	}
}

// Highlights each @mention in a message box as it's typed, the same way a sent
// message shows it: an @handle of someone in the workspace, or @channel / @here /
// @everyone. Only styles the text, so caret movement and deleting stay normal.
add_composer_mention_highlights :: proc(app: ^Desktop_App, c: ^Builder_Cursor, field: dagda.Object_Id, text: string, spans: []dagda.Text_Style_Span) {
	if len(text) == 0 || c.styled_n >= MAX_STYLED_TEXTS || strings.index_byte(text, '@') < 0 {
		return
	}
	t := app.theme
	n := 0
	sync.mutex_lock(&app.client_state.mu)
	defer sync.mutex_unlock(&app.client_state.mu)
	p := 0
	for p < len(text) && n < len(spans) {
		at := strings.index_byte(text[p:], '@')
		if at < 0 {
			break
		}
		start := p + at
		p = start + 1
		if start > 0 && !(text[start - 1] == ' ' || text[start - 1] == '\n' || text[start - 1] == '(') {
			continue
		}
		end := start + 1
		for end < len(text) && is_ident_char(text[end]) {
			end += 1
		}
		for end > start + 1 && (text[end - 1] == '.' || text[end - 1] == '-') {
			end -= 1
		}
		handle := text[start + 1:end]
		if handle == "" || !composer_mention_is_known(app, handle) {
			continue
		}
		spans[n] = {start = start, end = end, style = {color = t.mention_fg, background = t.mention_bg}}
		n += 1
		p = end
	}
	if n > 0 {
		app.styled_texts[c.styled_n] = {id = field, spans = spans[:n]}
		c.styled_n += 1
	}
}

// Caller holds app.client_state.mu.
@(private = "file")
composer_mention_is_known :: proc(app: ^Desktop_App, handle: string) -> bool {
	switch strings.to_lower(handle, context.temp_allocator) {
	case "channel", "here", "everyone":
		return true
	}
	for a in app.client_state.actors {
		if a.status != "revoked" && strings.equal_fold(a.handle, handle) {
			return true
		}
	}
	return false
}

// One row of the @mention list.
Mention_Row :: struct {
	is_person:  bool, // false for @channel / @here / @everyone
	is_agent:   bool,
	presence:   Presence,
	handle_len: int, // bytes of the handle at the start of the label, drawn bold
	initials:   [8]u8,
	init_len:   int,
	color:      dagda.Color,
}

ID_AC_AV_BASE   :: dagda.Object_Id(4_520) // 4_520 .. 4_527
ID_AC_INIT_BASE :: dagda.Object_Id(4_528) // 4_528 .. 4_535
ID_AC_DOT_BASE  :: dagda.Object_Id(4_536) // 4_536 .. 4_543
ID_AC_TEXT_BASE :: dagda.Object_Id(4_544) // 4_544 .. 4_551

// Fills the @mention list: everyone but you whose handle starts with, or name
// contains, the query. Handle matches first, then people online, then people
// before agents, then by name. @channel, @here and @everyone follow when they match.
fill_mention_suggestions :: proc(app: ^Desktop_App, q: string) {
	Cand :: struct {
		a:      protocol.Actor,
		prefix: bool,
		online: bool,
	}
	sync.mutex_lock(&app.client_state.mu)
	defer sync.mutex_unlock(&app.client_state.mu)
	me_id := app.client_state.me.id if app.client_state.has_me else ""
	cands := make([dynamic]Cand, 0, 16, context.temp_allocator)
	for a in app.client_state.actors {
		if a.status == "revoked" || a.id == me_id {
			continue
		}
		lh := strings.to_lower(a.handle, context.temp_allocator)
		ld := strings.to_lower(a.display_name, context.temp_allocator)
		prefix := q == "" || strings.has_prefix(lh, q)
		if prefix || strings.contains(ld, q) {
			append(&cands, Cand{a, prefix, app.client_state.online_actor_ids[a.id]})
		}
	}
	slice.sort_by(cands[:], proc(x, y: Cand) -> bool {
		if x.prefix != y.prefix {return x.prefix}
		if x.online != y.online {return x.online}
		xa, ya := x.a.kind == "agent", y.a.kind == "agent"
		if xa != ya {return !xa}
		return strings.to_lower(x.a.display_name, context.temp_allocator) < strings.to_lower(y.a.display_name, context.temp_allocator)
	})
	for cd in cands {
		if app.ac_count >= MAX_POPOVER_ITEMS {
			break
		}
		a := cd.a
		k := app.ac_count
		if a.kind == "agent" {
			paused_s := " [Paused]" if app.client_state.paused_agent_ids[a.id] else ""
			role_line := ""
			if prof, ok := app.client_state.agent_profiles_by_id[a.id]; ok {
				role_line = client.get_agent_role_summary(prof.instructions, 38, context.temp_allocator)
			}
			if role_line != "" {
				_ = fmt.bprintf(app.ac_labels[k][:], "%s  %s [AI]%s — %s", a.handle, a.display_name, paused_s, role_line)
			} else {
				_ = fmt.bprintf(app.ac_labels[k][:], "%s  %s [AI]%s", a.handle, a.display_name, paused_s)
			}
		} else if strings.equal_fold(a.display_name, a.handle) || a.display_name == "" {
			_ = fmt.bprintf(app.ac_labels[k][:], "%s", a.handle)
		} else {
			_ = fmt.bprintf(app.ac_labels[k][:], "%s  %s", a.handle, a.display_name)
		}
		_ = fmt.bprintf(app.ac_inserts[k][:], "@%s ", a.handle)
		name := a.display_name if a.display_name != "" else a.handle
		row := &app.ac_people[k]
		row.is_person = true
		row.is_agent = a.kind == "agent"
		row.presence = actor_presence_locked(app, a.id)
		row.handle_len = min(len(a.handle), len(app.ac_labels[k]))
		row.init_len = len(format_initials(row.initials[:], name))
		row.color = avatar_color_for_name(name)
		app.ac_count += 1
	}
	Special :: struct {
		handle, what: string,
	}
	specials := [?]Special{
		{"channel", "Notify everyone in this channel"},
		{"here", "Notify everyone online in this channel"},
		{"everyone", "Notify everyone in the workspace"},
	}
	if q != "" {
		for sp in specials {
			if app.ac_count >= MAX_POPOVER_ITEMS {
				break
			}
			if strings.has_prefix(sp.handle, q) {
				k := app.ac_count
				_ = fmt.bprintf(app.ac_labels[k][:], "%s  %s", sp.handle, sp.what)
				_ = fmt.bprintf(app.ac_inserts[k][:], "@%s ", sp.handle)
				app.ac_people[k] = {handle_len = len(sp.handle), init_len = 1, color = app.theme.bg_card}
				app.ac_people[k].initials[0] = '@'
				app.ac_count += 1
			}
		}
	}
}
