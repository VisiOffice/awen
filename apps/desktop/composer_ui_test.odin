#+test
package main

import "core:strings"
import "core:testing"
import sdl "vendor:sdl3"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

@(private = "file")
comp_make_test_app :: proc() -> ^Desktop_App {
	app := new(Desktop_App)
	client.state_init(&app.client_state)
	app.jobs = make([dynamic]Net_Job)
	app.search_hits = make([dynamic]protocol.Search_Hit)
	app.timeline_items = make([dynamic]Timeline_Item)
	app.timeline_id_to_idx = make(map[dagda.Object_Id]int)
	app.timeline_row_had_footer = make(map[dagda.Object_Id]bool)
	app.pending_attachments = make([dynamic]Pending_Attachment)
	admin_ext_init(app)
	init_schedule_forward_drafts(app)
	init_preferences(app)
	app.drafts_persist_disabled = true
	app.prefs.persist_disabled = true
	register_ui_svg_icons(app)
	apply_scheme(app, .Dark)

	app.placeholders[2] = {id = ID_COMPOSER_FIELD, text = "Message #general"}
	sync_composer_field_colors(app)

	app.signed_in = true
	app.composer_dismiss = -1
	app.ac_token_at = -1
	app.client_state.has_me = true
	app.client_state.me = {
		id           = "u1",
		kind         = "human",
		handle       = "alice",
		display_name = "Alice Johnson",
		status       = "active",
	}
	app.client_state.active_workspace_id = "ws1"
	append(&app.client_state.workspaces, protocol.Workspace{
		id   = "ws1",
		slug = "acme",
		name = "Acme Corp",
		role = "owner",
	})
	append(&app.client_state.actors, app.client_state.me)
	append(&app.client_state.actors, protocol.Actor{
		id           = "u2",
		kind         = "human",
		handle       = "bob",
		display_name = "Bob Smith",
		status       = "active",
	})
	append(&app.client_state.channels, protocol.Channel{
		id           = "ch1",
		workspace_id = "ws1",
		kind         = "public",
		name         = "general",
	})
	app.client_state.active_channel_id = "ch1"
	return app
}

@(private = "file")
comp_destroy_test_app :: proc(app: ^Desktop_App) {
	for j in app.jobs {
		if j.str1 != "" { delete(j.str1) }
		if j.str2 != "" { delete(j.str2) }
		if j.str3 != "" { delete(j.str3) }
		for k in 0 ..< j.att_count {
			if j.att_ids[k] != "" { delete(j.att_ids[k]) }
		}
	}
	clear(&app.jobs)
	admin_ext_destroy(app)
	destroy_schedule_forward_drafts(app)
	destroy_attachment_state(app)
	client.state_destroy(&app.client_state)
	delete(app.jobs)
	delete(app.search_hits)
	delete(app.timeline_items)
	delete(app.timeline_id_to_idx)
	delete(app.timeline_row_had_footer)
	free(app)
}

@(private = "file")
comp_rects_overlap :: proc(a, b: dagda.Rect) -> bool {
	return a.x < b.x + b.width && a.x + a.width > b.x && a.y < b.y + b.height && a.y + a.height > b.y
}

@(private = "file")
comp_find_element :: proc(canvas: dagda.Canvas, id: dagda.Object_Id) -> (el: dagda.Canvas_Element, idx: int, ok: bool) {
	for e, i in canvas.elements {
		if e.info.id == id {
			return e, i, true
		}
	}
	return {}, -1, false
}

@(private = "file")
comp_find_graphic :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> (g: sdlhost.Graphic, ok: bool) {
	for entry in app.graphics {
		if entry.id == id {
			return entry, true
		}
	}
	return {}, false
}

@(test)
test_unified_composer_ids_and_svg_icons_reserved :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := comp_make_test_app()
	defer comp_destroy_test_app(app)

	comp_ids := [?]dagda.Object_Id{
		ID_COMP_FMT_DIV,
		ID_COMP_MENTION_BTN,
		ID_COMP_MENTION_ICON,
		ID_COMP_EMOJI_BTN,
		ID_COMP_EMOJI_ICON,
		ID_COMP_SEND_PILL_BG,
		ID_COMP_SEND_ICON,
		ID_COMP_SEND_DIV,
		ID_COMP_ATTACH_CIRCLE,
		ID_COMP_SCHED_ACTIVE,
	}
	for id in comp_ids {
		testing.expectf(t, id >= 4_500 && id <= 4_599, "ID_COMP_* %d must stay within 4_500..4_599", id)
	}

	testing.expect(t, NUM_UI_ICONS >= 16, "NUM_UI_ICONS covers composer SVG icon slots")
	testing.expect_value(t, IMG_ICON_SEND, u64(14))
	testing.expect_value(t, IMG_ICON_SMILE, u64(15))
	testing.expect_value(t, IMG_ICON_AT, u64(16))

	base := MAX_CACHED_IMAGES
	testing.expect_value(t, app.dagda_images[base + 13].id, IMG_ICON_SEND)
	testing.expect_value(t, app.dagda_images[base + 14].id, IMG_ICON_SMILE)
	testing.expect_value(t, app.dagda_images[base + 15].id, IMG_ICON_AT)
	testing.expect(t, len(app.dagda_images[base + 13].bytes) > 32, "SEND svg registered")
	testing.expect(t, len(app.dagda_images[base + 14].bytes) > 32, "SMILE svg registered")
	testing.expect(t, len(app.dagda_images[base + 15].bytes) > 32, "AT svg registered")
}

@(test)
test_unified_composer_auto_grow_and_timeline_clearance :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := comp_make_test_app()
	defer comp_destroy_test_app(app)

	// 1. Empty / single-line text -> 1 line.
	app.composer_text = ""
	l1 := compute_composer_layout(app, 900)
	testing.expect_value(t, l1.lines, 1)
	c1 := build_canvas(app)
	vp1_h := app.scroll_containers[0].viewport.height
	card1, _, ok1 := comp_find_element(c1, ID_COMPOSER_CARD)
	testing.expect(t, ok1)
	testing.expect(t, app.scroll_containers[0].viewport.y + vp1_h <= card1.bounds.y, "timeline must stay above composer card (1 line)")

	// 2. Three explicit lines -> 3 lines, taller card, shorter timeline viewport (never overlapping).
	copy(app.composer_buf[:], "Line 1\nLine 2\nLine 3")
	app.composer_text = string(app.composer_buf[:len("Line 1\nLine 2\nLine 3")])
	l3 := compute_composer_layout(app, 900)
	testing.expect_value(t, l3.lines, 3)
	testing.expect(t, l3.card_h > l1.card_h, "3-line composer must grow taller than 1-line")
	testing.expect_value(t, l3.input_h - l1.input_h, f32(2) * COMPOSER_LINE_H)

	c3 := build_canvas(app)
	vp3_h := app.scroll_containers[0].viewport.height
	card3, _, ok3 := comp_find_element(c3, ID_COMPOSER_CARD)
	testing.expect(t, ok3)
	testing.expect(t, vp3_h < vp1_h, "timeline viewport must shrink cleanly as composer grows")
	testing.expect(t, app.scroll_containers[0].viewport.y + vp3_h <= card3.bounds.y, "timeline must not overlap 3-line composer card")

	// 3. Eight lines -> clamped cleanly at 5 lines max.
	eight := "1\n2\n3\n4\n5\n6\n7\n8"
	copy(app.composer_buf[:], eight)
	app.composer_text = string(app.composer_buf[:len(eight)])
	l8 := compute_composer_layout(app, 900)
	testing.expect_value(t, l8.lines, 5)
	testing.expect_value(t, l8.input_h, f32(5) * COMPOSER_LINE_H + COMPOSER_INPUT_VPAD)

	// 4. Long single-paragraph text wraps and grows (up to 5 lines).
	long_txt := strings.repeat("hello world ", 40, context.temp_allocator)
	n_copy := min(len(long_txt), len(app.composer_buf))
	copy(app.composer_buf[:n_copy], long_txt[:n_copy])
	app.composer_text = string(app.composer_buf[:n_copy])
	lw := compute_composer_layout(app, 600)
	testing.expect(t, lw.lines >= 3 && lw.lines <= 5, "wrapped prose must auto-grow and clamp at 5 lines")
}

@(test)
test_unified_composer_muted_vs_active_send_split_button :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := comp_make_test_app()
	defer comp_destroy_test_app(app)

	// 1. Empty / whitespace-only -> can_send is false -> muted neutral fill + muted icon.
	copy(app.composer_buf[:], "   \n  ")
	app.composer_text = string(app.composer_buf[:len("   \n  ")])
	testing.expect(t, !composer_can_send(app, 0, false))
	_ = build_canvas(app)
	g_pill_idle, ok_pi := comp_find_graphic(app, ID_COMP_SEND_PILL_BG)
	g_icon_idle, ok_ii := comp_find_graphic(app, ID_COMP_SEND_ICON)
	testing.expect(t, ok_pi && ok_ii)
	testing.expect_value(t, g_pill_idle.fill, app.theme.bg_card)
	testing.expect_value(t, g_pill_idle.stroke, app.theme.border)
	testing.expect_value(t, g_icon_idle.image_tint, app.theme.text_muted)

	// 2. Active text -> can_send is true -> vibrant accent fill + crisp white icon.
	copy(app.composer_buf[:], "Ship it!")
	app.composer_text = string(app.composer_buf[:len("Ship it!")])
	testing.expect(t, composer_can_send(app, 0, false))
	_ = build_canvas(app)
	g_pill_act, ok_pa := comp_find_graphic(app, ID_COMP_SEND_PILL_BG)
	g_icon_act, ok_ia := comp_find_graphic(app, ID_COMP_SEND_ICON)
	testing.expect(t, ok_pa && ok_ia)
	testing.expect_value(t, g_pill_act.fill, app.theme.accent)
	testing.expect_value(t, g_icon_act.image_tint, dagda.Color{255, 255, 255, 255})

	// 3. Pending attachment alone enables Send even with empty text.
	app.composer_text = ""
	testing.expect(t, composer_can_send(app, 1, false))

	// 4. Inline edit mode shows "Save" on ID_COMPOSER_SEND with accent fill.
	copy(app.editing_msg_buf[:], "m1")
	app.editing_msg_id = string(app.editing_msg_buf[:2])
	copy(app.editing_channel_buf[:], "ch1")
	app.editing_channel_id = string(app.editing_channel_buf[:3])
	// Add message to channel so auto-cancel doesn't clear edit mode during build_canvas.
	msgs := make([dynamic]protocol.Message)
	append(&msgs, protocol.Message{id = "m1", channel_id = "ch1", author_id = "u1", body = "old"})
	app.client_state.messages_by_channel["ch1"] = msgs
	copy(app.composer_buf[:], "edited")
	app.composer_text = string(app.composer_buf[:len("edited")])

	c_edit := build_canvas(app)
	send_el, _, ok_se := comp_find_element(c_edit, ID_COMPOSER_SEND)
	testing.expect(t, ok_se)
	testing.expect_value(t, send_el.text, "Save")
	g_pill_edit, ok_pe := comp_find_graphic(app, ID_COMP_SEND_PILL_BG)
	testing.expect(t, ok_pe)
	testing.expect_value(t, g_pill_edit.fill, app.theme.accent)
}

@(test)
test_unified_composer_fmt_bar_toggle_and_no_hint_strip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := comp_make_test_app()
	defer comp_destroy_test_app(app)

	// Default: formatting toolbar ON, permanent hint strip REMOVED.
	testing.expect(t, prefs_show_fmt_toolbar(app))
	c_on := build_canvas(app)
	card_on, _, ok_on := comp_find_element(c_on, ID_COMPOSER_CARD)
	_, _, has_bold_on := comp_find_element(c_on, ID_FMT_BOLD)
	_, _, has_div_on := comp_find_element(c_on, ID_COMP_FMT_DIV)
	_, _, has_hint_on := comp_find_element(c_on, ID_COMPOSER_HINT)
	testing.expect(t, ok_on)
	testing.expect(t, has_bold_on, "formatting buttons present when show_formatting_bar=true")
	testing.expect(t, has_div_on, "internal hairline divider present when show_formatting_bar=true")
	testing.expect(t, !has_hint_on, "permanent shortcut hint strip must be removed")
	vp_on_h := app.scroll_containers[0].viewport.height

	// Toggle formatting bar OFF: buttons + divider omitted, card shrinks cleanly, timeline grows.
	app.prefs.data.show_fmt_toolbar = false
	c_off := build_canvas(app)
	card_off, _, ok_off := comp_find_element(c_off, ID_COMPOSER_CARD)
	_, _, has_bold_off := comp_find_element(c_off, ID_FMT_BOLD)
	_, _, has_div_off := comp_find_element(c_off, ID_COMP_FMT_DIV)
	_, _, has_hint_off := comp_find_element(c_off, ID_COMPOSER_HINT)
	testing.expect(t, ok_off)
	testing.expect(t, !has_bold_off, "formatting buttons hidden when show_formatting_bar=false")
	testing.expect(t, !has_div_off, "internal hairline divider hidden when show_formatting_bar=false")
	testing.expect(t, !has_hint_off, "shortcut hint strip remains absent")
	testing.expect_value(t, card_on.bounds.height - card_off.bounds.height, COMPOSER_FMT_BAR_H)
	testing.expect(t, app.scroll_containers[0].viewport.height > vp_on_h, "timeline viewport reclaims space when formatting bar is off")
}

@(test)
test_unified_composer_dagda_hit_testing_no_overlays_on_buttons :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := comp_make_test_app()
	defer comp_destroy_test_app(app)

	// Test both idle + scheduled-open + active states so every decorative element is exercised.
	for phase in 0 ..< 3 {
		if phase == 0 {
			app.composer_text = ""
			app.right_panel = .None
		} else if phase == 1 {
			app.composer_text = ""
			app.right_panel = .Scheduled
		} else {
			copy(app.composer_buf[:], "Ready to send")
			app.composer_text = string(app.composer_buf[:len("Ready to send")])
			app.right_panel = .None
		}

		canvas := build_canvas(app)

		// Verify zero duplicate Object_Ids in entire canvas.
		seen := make(map[dagda.Object_Id]bool, len(canvas.elements), context.temp_allocator)
		for el in canvas.elements {
			testing.expectf(t, !(el.info.id in seen), "phase %d: duplicate Object_Id %d (%s)", phase, el.info.id, el.info.role)
			seen[el.info.id] = true
		}

		composer_btns := [?]dagda.Object_Id{
			ID_FMT_BOLD,
			ID_FMT_ITALIC,
			ID_FMT_STRIKE,
			ID_FMT_CODE,
			ID_FMT_QUOTE,
			ID_FMT_BULLET,
			ID_COMPOSER_ATTACH,
			ID_COMP_MENTION_BTN,
			ID_COMP_EMOJI_BTN,
			ID_COMPOSER_SEND,
			ID_COMPOSER_SCHEDULE,
		}

		for btn_id in composer_btns {
			btn_el, btn_idx, found := comp_find_element(canvas, btn_id)
			testing.expectf(t, found, "phase %d: expected composer button %d", phase, btn_id)
			testing.expect_value(t, btn_el.kind, dagda.Element_Kind.Button)

			// No .Image, .Label, or .Rectangle emitted AFTER this button may overlap its bounds.
			for j := btn_idx + 1; j < len(canvas.elements); j += 1 {
				later := canvas.elements[j]
				if later.kind == .Image || later.kind == .Label || later.kind == .Rectangle {
					testing.expectf(
						t,
						!comp_rects_overlap(btn_el.bounds, later.bounds),
						"phase %d: non-interactive %v id=%d (%s) drawn ON TOP of composer button id=%d (%s)",
						phase, later.kind, later.info.id, later.info.role, btn_el.info.id, btn_el.info.role,
					)
				}
			}
		}
	}
}

@(test)
test_unified_composer_toolbar_actions_and_seamless_focus_border :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := comp_make_test_app()
	defer comp_destroy_test_app(app)

	// 1. Unfocused seamless field styling: transparent background & border, card border = t.border.
	app.composer_focused = false
	_ = build_canvas(app)
	testing.expect_value(t, app.composer_field_colors[0].id, ID_COMPOSER_FIELD)
	bg0, has_bg := app.composer_field_colors[0].background.?
	bd0, has_bd := app.composer_field_colors[0].border.?
	testing.expect(t, has_bg && bg0.a == 0, "ID_COMPOSER_FIELD background must be transparent")
	testing.expect(t, has_bd && bd0.a == 0, "ID_COMPOSER_FIELD unfocused border must be transparent")
	g_card_unfocused, ok_cu := comp_find_graphic(app, ID_COMPOSER_CARD)
	testing.expect(t, ok_cu)
	testing.expect_value(t, g_card_unfocused.stroke, app.theme.border)
	testing.expect_value(t, app.palette.field_focus_border, app.tokens.accent)

	// 2. Clicking '@' inserts '@' (without leading space on empty composer), focuses composer, and opens Mention autocomplete!
	testing.expect(t, on_handle(app, ID_COMP_MENTION_BTN, .Activate))
	testing.expect_value(t, app.composer_text, "@")
	testing.expect(t, app.composer_focused)
	testing.expect_value(t, app.composer_caret, 1)

	_ = build_canvas(app)
	testing.expect_value(t, app.ac_kind, Autocomplete_Kind.Mention)
	// Everyone but you: Alice (signed in) is left out, Bob is listed.
	testing.expect_value(t, app.ac_count, 1)
	testing.expect_value(t, strings.trim_right(string(app.ac_inserts[0][:]), "\x00"), "@bob ")
	g_card_focused, ok_cf := comp_find_graphic(app, ID_COMPOSER_CARD)
	testing.expect(t, ok_cf)
	testing.expect_value(t, g_card_focused.stroke, app.theme.accent)
	testing.expect_value(t, app.palette.field_focus_border, app.tokens.accent)

	// Clicking '@' twice in a row does not double-insert '@@'.
	testing.expect(t, on_handle(app, ID_COMP_MENTION_BTN, .Activate))
	testing.expect_value(t, app.composer_text, "@")

	// 3. Clicking '😊' after text inserts ' :' with a leading space and opens Emoji autocomplete!
	copy(app.composer_buf[:], "Nice work")
	app.composer_text = string(app.composer_buf[:len("Nice work")])
	app.composer_caret = len(app.composer_text)
	app.composer_anchor = app.composer_caret
	testing.expect(t, on_handle(app, ID_COMP_EMOJI_BTN, .Activate))
	testing.expect_value(t, app.composer_text, "Nice work :")
	testing.expect(t, app.composer_focused)
	testing.expect_value(t, app.composer_caret, len("Nice work :"))

	_ = build_canvas(app)
	testing.expect_value(t, app.ac_kind, Autocomplete_Kind.Emoji)
	testing.expect(t, app.ac_count > 0, "emoji autocomplete must open immediately on ':'")

	// 4. Clicking Schedule half of split pill still opens & toggles Scheduled Messages panel.
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.None)
	testing.expect(t, on_handle(app, ID_COMPOSER_SCHEDULE, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.Scheduled)
	testing.expect(t, on_handle(app, ID_COMPOSER_SCHEDULE, .Activate))
	testing.expect_value(t, app.right_panel, Right_Panel_Mode.None)

	// 5. Light theme sync keeps placeholder muted & field text dark.
	apply_scheme(app, .Light)
	_ = build_canvas(app)
	ph_col, has_ph := app.placeholders[2].color.?
	testing.expect(t, has_ph)
	testing.expect_value(t, ph_col.r, app.theme.text_muted.r)
	testing.expect_value(t, ph_col.g, app.theme.text_muted.g)
	testing.expect_value(t, ph_col.b, app.theme.text_muted.b)
}

@(test)
test_composer_drag_across_mention :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := comp_make_test_app()
	defer comp_destroy_test_app(app)
	app.composer_text = "@alice hello world"
	app.client_state.me.id = "someone_else" // you aren't suggested to yourself

	// Start at the end of the mention, with a suggestion showing.
	testing.expect(t, on_text_selection(app, {active = true, id = ID_COMPOSER_FIELD, anchor = 6, caret = 6}))
	refresh_composer_autocomplete(app)
	testing.expect(t, app.ac_count > 0)
	// The first selected letter closes suggestions. Continue without rebuilding.
	testing.expect(t, on_text_selection(app, {active = true, id = ID_COMPOSER_FIELD, anchor = 6, caret = 5}))
	refresh_composer_autocomplete(app)
	testing.expect_value(t, app.ac_count, 0)
	for caret in ([]int{3, 0, 12, 18}) {
		testing.expect(t, !on_text_selection(app, {active = true, id = ID_COMPOSER_FIELD, anchor = 6, caret = caret}))
		testing.expect_value(t, app.composer_anchor, 6)
		testing.expect_value(t, app.composer_caret, caret)
	}
	// A forward selection ending inside the token must survive unrelated rebuilds.
	_ = on_text_selection(app, {active = true, id = ID_COMPOSER_FIELD, anchor = 0, caret = 3})
	refresh_composer_autocomplete(app)
	testing.expect_value(t, app.ac_count, 0)
	testing.expect(t, on_text_selection(app, {active = true, id = ID_COMPOSER_FIELD, anchor = 3, caret = 3}))
	refresh_composer_autocomplete(app)
	testing.expect(t, app.ac_count > 0)
}

@(test)
test_composer_drag_survives_empty_ime_update :: proc(t: ^testing.T) {
	id := dagda.Object_Id(ID_COMPOSER_FIELD)
	elements := []dagda.Resolved_Element{{info = {id = id}, text = "@robert"}}
	frame := dagda.Frame{elements = elements}
	cfg := sdlhost.Editable_Text_Config{enabled = true, target_id = id}
	te := sdlhost.Text_Edit_State{focused = true, active_id = id, dragging = true, drag_target_id = id}
	dagda.text_session_init(&te.session, elements[0].text, context.allocator, true)
	defer sdlhost.text_edit_destroy(&te)
	te.session.anchor, te.session.caret = 7, 6

	// An empty preedit notification after moving one character must not end the drag.
	ev: sdl.Event
	ev.type = .TEXT_EDITING
	ev.edit.text = ""
	_ = sdlhost.text_edit_handle_event(&te, nil, nil, frame, cfg, nil, &ev)
	testing.expect(t, te.dragging && te.drag_target_id == id)
	testing.expect_value(t, te.session.anchor, 7)
	testing.expect_value(t, te.session.caret, 6)

	// Real composition still takes control of the field.
	ev.edit.text = "a"
	_ = sdlhost.text_edit_handle_event(&te, nil, nil, frame, cfg, nil, &ev)
	testing.expect(t, !te.dragging && dagda.is_composing(&te.session))
}
