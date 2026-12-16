#+test
package main

import "core:strings"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

@(test)
test_composer_formatting_wrap_insert_and_toggle :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Collapsed caret inserts paired delimiters with caret centered inside.
	r1, a1, c1 := format_composer_text("", 0, 0, .Bold)
	testing.expect_value(t, r1, "****")
	testing.expect_value(t, a1, 2)
	testing.expect_value(t, c1, 2)

	r2, a2, c2 := format_composer_text("hi ", 3, 3, .Italic)
	testing.expect_value(t, r2, "hi __")
	testing.expect_value(t, a2, 4)
	testing.expect_value(t, c2, 4)

	r3, a3, c3 := format_composer_text("ab", 1, 1, .Strike)
	testing.expect_value(t, r3, "a~~~~b")
	testing.expect_value(t, a3, 3)
	testing.expect_value(t, c3, 3)

	r4, a4, c4 := format_composer_text("", 0, 0, .Code)
	testing.expect_value(t, r4, "``")
	testing.expect_value(t, a4, 1)
	testing.expect_value(t, c4, 1)

	// Selection wrapping (forward and backward anchor > caret) keeps inner text selected.
	w1, wa1, wc1 := format_composer_text("hello world", 6, 11, .Bold)
	testing.expect_value(t, w1, "hello **world**")
	testing.expect_value(t, wa1, 8)
	testing.expect_value(t, wc1, 13)

	// Re-applying bold on inner selection unwraps cleanly (smart toggle).
	u1, ua1, uc1 := format_composer_text(w1, wa1, wc1, .Bold)
	testing.expect_value(t, u1, "hello world")
	testing.expect_value(t, ua1, 6)
	testing.expect_value(t, uc1, 11)

	// Backward selection wrapping for italic, strike, code.
	w2, wa2, wc2 := format_composer_text("say hi!", 6, 4, .Italic)
	testing.expect_value(t, w2, "say _hi_!")
	testing.expect_value(t, wa2, 5)
	testing.expect_value(t, wc2, 7)

	w3, wa3, wc3 := format_composer_text("old text", 0, 3, .Strike)
	testing.expect_value(t, w3, "~~old~~ text")
	testing.expect_value(t, wa3, 2)
	testing.expect_value(t, wc3, 5)

	w4, wa4, wc4 := format_composer_text("run fmt.println", 4, 15, .Code)
	testing.expect_value(t, w4, "run `fmt.println`")
	testing.expect_value(t, wa4, 5)
	testing.expect_value(t, wc4, 16)

	// Blockquote and bulleted list on empty text and multiline selection.
	q0, qa0, qc0 := format_composer_text("", 0, 0, .Quote)
	testing.expect_value(t, q0, "> ")
	testing.expect_value(t, qa0, 2)
	testing.expect_value(t, qc0, 2)

	q1, qa1, qc1 := format_composer_text("line one\nline two", 0, 17, .Quote)
	testing.expect_value(t, q1, "> line one\n> line two")
	testing.expect_value(t, qa1, 2)
	testing.expect_value(t, qc1, 21)

	// Toggling quote again removes "> " from both lines.
	q2, _, _ := format_composer_text(q1, qa1, qc1, .Quote)
	testing.expect_value(t, q2, "line one\nline two")

	b1, _, _ := format_composer_text("alpha\nbeta", 0, 10, .Bullet)
	testing.expect_value(t, b1, "- alpha\n- beta")
}

@(test)
test_block_markdown_code_quote_and_lists :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	app := new(Desktop_App)
	defer free(app)
	app.theme = awen_dark_theme()

	raw := strings.join({
		"Here is an update:",
		"```odin",
		"fmt.println(\"#not_a_channel @not_a_mention\")",
		"x := 42",
		"```",
		"> Ship **fast** with `dagda`",
		"- First *bullet* item",
		"* Second _italic_ item",
		"  - Nested bullet",
		"1. Numbered step with ~~old~~ text",
		"2. Ping @alice in #general and keep snake_case",
	}, "\n", context.temp_allocator)

	rb: Msg_Row_Buf
	link_n := 0
	rendered := format_and_parse_message_body(app, dagda.Object_Id(999), raw, &rb, &link_n)

	// Fence markers stripped cleanly; code lines preserved verbatim.
	testing.expect(t, !strings.contains(rendered, "```"), "fence markers must be stripped")
	testing.expect(t, strings.contains(rendered, "fmt.println(\"#not_a_channel @not_a_mention\")"), "code line 1 preserved")
	testing.expect(t, strings.contains(rendered, "x := 42"), "code line 2 preserved")

	// Blockquote rendered with vertical bar prefix and stripped inline delimiters.
	testing.expect(t, strings.contains(rendered, "│ Ship fast with dagda"), "blockquote prefix and inline strip")

	// Bulleted & numbered lists rendered crisply with clean indentation.
	testing.expect(t, strings.contains(rendered, "  •  First bullet item"), "dash bullet rendered")
	testing.expect(t, strings.contains(rendered, "  •  Second italic item"), "asterisk bullet rendered")
	testing.expect(t, strings.contains(rendered, "    •  Nested bullet"), "nested bullet indented")
	testing.expect(t, strings.contains(rendered, "  1. Numbered step with old text"), "numbered list rendered")
	testing.expect(t, strings.contains(rendered, "snake_case"), "snake_case untouched")

	// Verify styled spans exist for fenced code block (monospace + code_bg/code_fg),
	// blockquote (muted + italic), and bullet accent.
	found_code_block_span := false
	found_quote_italic_span := false
	found_bold_span := false
	found_strike_span := false
	for sp in rb.spans[:rb.span_count] {
		if fam, ok := sp.style.font_family.?; ok && fam == "monospace" {
			if bg, has_bg := sp.style.background.?; has_bg && bg == app.theme.code_bg {
				if strings.contains(rendered[sp.start:sp.end], "x := 42") {
					found_code_block_span = true
				}
			}
		}
		if it, ok := sp.style.italic.?; ok && it {
			if col, has_c := sp.style.color.?; has_c && col == app.theme.text_muted {
				if strings.contains(rendered[sp.start:sp.end], "Ship fast") {
					found_quote_italic_span = true
				}
			}
		}
		if b, ok := sp.style.bold.?; ok && b && rendered[sp.start:sp.end] == "fast" {
			found_bold_span = true
		}
		if st, ok := sp.style.strikethrough.?; ok && st && rendered[sp.start:sp.end] == "old" {
			found_strike_span = true
		}
	}
	testing.expect(t, found_code_block_span, "fenced code block should have monospace + code_bg span")
	testing.expect(t, found_quote_italic_span, "blockquote should have italic + muted span")
	testing.expect(t, found_bold_span, "inline bold inside blockquote should have bold span")
	testing.expect(t, found_strike_span, "inline strike inside numbered list should have strikethrough span")

	// Code ranges must block #not_a_channel and @not_a_mention from becoming clickable links,
	// while @alice and #general in prose still link cleanly.
	testing.expect_value(t, link_n, 2)
	testing.expect_value(t, app.inline_targets[0].kind, Inline_Target_Kind.Mention)
	testing.expect_value(t, app.inline_targets[0].value, "alice")
	testing.expect_value(t, app.inline_targets[1].kind, Inline_Target_Kind.Channel)
	testing.expect_value(t, app.inline_targets[1].value, "general")

	// strip_markdown_for_measure must match format_and_parse_message_body output identically.
	measured_plain := strip_markdown_for_measure(raw, context.allocator)
	defer delete(measured_plain)
	testing.expect_value(t, measured_plain, rendered)
}

@(test)
test_multiline_block_markdown_height_measurement :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	one_line := "Hello team!"
	code_block := "Check this:\n```odin\nline1()\nline2()\nline3()\nline4()\n```\nDone."
	bullet_list := "- Alpha\n- Beta\n- Gamma\n- Delta\n- Epsilon"

	h_one := measure_message_body_height(one_line, 600)
	h_code := measure_message_body_height(code_block, 600)
	h_list := measure_message_body_height(bullet_list, 600)

	// 1 line vs 6 lines (Check this + 4 code lines + Done) vs 5 list lines.
	testing.expect(t, h_code >= h_one * 4, "6-line fenced code block must measure tall enough without clipping")
	testing.expect(t, h_list >= h_one * 3.5, "5-line bulleted list must measure tall enough without clipping")
	testing.expect_value(t, count_display_lines(strip_markdown_for_measure(code_block)), 6)
	testing.expect_value(t, count_display_lines(strip_markdown_for_measure(bullet_list)), 5)
}

@(test)
test_unread_channel_cycling_and_mark_all_read :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	channels := [?]protocol.Channel{
		{id = "ch_1", name = "general", last_message_seq = 10},
		{id = "ch_2", name = "eng",     last_message_seq = 25, unread_count = 3},
		{id = "ch_3", name = "muted",   last_message_seq = 30, unread_count = 5},
		{id = "ch_4", name = "design",  last_message_seq = 40, unread_count = 1},
	}
	unread := make(map[string]int)
	defer delete(unread)
	unread["ch_2"] = 3
	unread["ch_3"] = 5
	unread["ch_4"] = 1

	notifs := make(map[string]string)
	defer delete(notifs)
	notifs["ch_3"] = "muted"

	// Forward from ch_1 -> ch_2 (next unread)
	t1, ok1 := find_next_unread_channel(channels[:], unread, notifs, "ch_1", +1)
	testing.expect(t, ok1)
	testing.expect_value(t, t1, "ch_2")

	// Forward from ch_2 skips muted ch_3 -> ch_4
	t2, ok2 := find_next_unread_channel(channels[:], unread, notifs, "ch_2", +1)
	testing.expect(t, ok2)
	testing.expect_value(t, t2, "ch_4")

	// Forward from ch_4 wraps around -> ch_2
	t3, ok3 := find_next_unread_channel(channels[:], unread, notifs, "ch_4", +1)
	testing.expect(t, ok3)
	testing.expect_value(t, t3, "ch_2")

	// Backward from ch_2 wraps around -> ch_4 (skipping ch_1 read and ch_3 muted)
	t4, ok4 := find_next_unread_channel(channels[:], unread, notifs, "ch_2", -1)
	testing.expect(t, ok4)
	testing.expect_value(t, t4, "ch_4")

	// All caught up returns ok=false
	clear(&unread)
	_, ok_none := find_next_unread_channel(channels[:], unread, notifs, "ch_1", +1)
	testing.expect(t, !ok_none)

	// Verify trigger_mark_all_read clears local unread counts, dividers, and enqueues Mark_All_Read job.
	app := new(Desktop_App)
	defer free(app)
	client.state_init(&app.client_state)
	defer client.state_destroy(&app.client_state)
	app.jobs = make([dynamic]Net_Job)
	defer {
		for j in app.jobs {
			if j.str1 != "" { delete(j.str1) }
			if j.str2 != "" { delete(j.str2) }
			if j.str3 != "" { delete(j.str3) }
		}
		delete(app.jobs)
	}
	app.signed_in = true
	app.unread_below = 4
	for ch in channels {
		append(&app.client_state.channels, ch)
	}
	app.client_state.unread_by_channel["ch_2"] = 3
	app.client_state.unread_by_channel["ch_4"] = 1
	app.client_state.channel_unread_divider_seq["ch_1"] = 8

	testing.expect(t, trigger_mark_all_read(app))
	testing.expect_value(t, len(app.client_state.unread_by_channel), 0)
	testing.expect_value(t, len(app.client_state.channel_unread_divider_seq), 0)
	testing.expect_value(t, app.unread_below, 0)
	testing.expect_value(t, client.state_total_unread(&app.client_state), 0)
	testing.expect_value(t, len(app.jobs), 1)
	testing.expect_value(t, app.jobs[0].kind, Net_Job_Kind.Mark_All_Read)
	testing.expect(t, strings.contains(app.jobs[0].str1, "ch_2=25"), "ch_2 seq encoded")
	testing.expect(t, strings.contains(app.jobs[0].str1, "ch_4=40"), "ch_4 seq encoded")
}

@(test)
test_keymap_parses_cleanly_and_ids_in_reserved_range :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Verify reserved Object_Ids 3_700 .. 3_799.
	ids := [?]dagda.Object_Id{ID_FMT_BOLD, ID_FMT_ITALIC, ID_FMT_STRIKE, ID_FMT_CODE, ID_FMT_QUOTE, ID_FMT_BULLET, ID_FMT_SEP}
	for id in ids {
		testing.expect(t, id >= 3_700 && id <= 3_799, "ID_FMT_* must stay within 3_700..3_799")
	}

	// 2. Verify AWEN_KEYMAP parses with zero errors in Dagda v0.18.
	km: dagda.Keymap
	defer dagda.keymap_destroy(&km)
	err, ok := dagda.keymap_parse(&km, AWEN_KEYMAP, .App)
	defer delete(err.message)
	testing.expectf(t, ok, "AWEN_KEYMAP parse failed at binding %d: %s", err.binding, err.message)

	// 3. Verify every app action bound in AWEN_KEYMAP is registered in app.actions & app.palette_info.
	app := new(Desktop_App)
	defer free(app)
	init_menus_and_actions(app)

	required_actions := [?]string{
		"awen.fmt_bold",
		"awen.fmt_italic",
		"awen.fmt_strike",
		"awen.fmt_code",
		"awen.send_message",
		"awen.send_thread_reply",
		"awen.prev_unread_channel",
		"awen.next_unread_channel",
		"awen.mark_all_read",
	}
	for req in required_actions {
		bound := false
		for b in km.bindings {
			if b.action == req {
				bound = true
				break
			}
		}
		testing.expectf(t, bound, "expected keymap binding for %s", req)
	}

	for b in km.bindings {
		if strings.has_prefix(b.action, "dagda.") {
			continue
		}
		declared := false
		for a in app.actions {
			if a.name == b.action {
				declared = true
				break
			}
		}
		testing.expectf(t, declared, "keymap action %s missing from app.actions", b.action)

		in_palette := false
		for p in app.palette_info {
			if p.name == b.action {
				in_palette = true
				break
			}
		}
		testing.expectf(t, in_palette, "keymap action %s missing from app.palette_info", b.action)
	}

	// 4. Verify keymap_lookup resolves composer shortcuts, Enter vs Shift+Enter,
	//    Alt+Shift+Up/Down, and Shift+Esc accurately.
	idx: dagda.Keymap_Index
	defer dagda.keymap_index_destroy(&idx)
	maps := [1]^dagda.Keymap{&km}
	_ = dagda.keymap_index_build(&idx, maps[:])
	allow_all :: proc(_: rawptr, _: string) -> bool { return true }
	prim := dagda.primary_key_modifier()
	comp_ctx := [1]string{"composer"}

	// Plain Enter in composer claims awen.send_message.
	enter_s := [1]dagda.Keystroke{{mods = {}, key = "enter"}}
	r_enter := dagda.keymap_lookup(&idx, comp_ctx[:], enter_s[:], allow_all, nil)
	testing.expect(t, r_enter.exact)
	testing.expect_value(t, r_enter.binding.action, "awen.send_message")

	// Shift+Enter in composer is unclaimed so Dagda multiline inserts '\n' natively,
	// and on_text_before_commit returns .Accept for .Return in ID_COMPOSER_FIELD.
	shift_enter_s := [1]dagda.Keystroke{{mods = {.Shift}, key = "enter"}}
	r_senter := dagda.keymap_lookup(&idx, comp_ctx[:], shift_enter_s[:], allow_all, nil)
	testing.expect(t, !r_senter.exact, "Shift+Enter must fall through to multiline newline insertion")

	dec := on_text_before_commit(app, sdlhost.Text_Edit_Proposal{
		field_id      = ID_COMPOSER_FIELD,
		source        = .Return,
		current_text  = "line 1",
		inserted_text = "\n",
		proposed_text = "line 1\n",
	})
	testing.expect_value(t, dec.kind, sdlhost.Text_Edit_Decision_Kind.Accept)

	// Composer formatting chords.
	b_s := [1]dagda.Keystroke{{mods = {prim}, key = "b"}}
	testing.expect_value(t, dagda.keymap_lookup(&idx, comp_ctx[:], b_s[:], allow_all, nil).binding.action, "awen.fmt_bold")
	i_s := [1]dagda.Keystroke{{mods = {prim}, key = "i"}}
	testing.expect_value(t, dagda.keymap_lookup(&idx, comp_ctx[:], i_s[:], allow_all, nil).binding.action, "awen.fmt_italic")
	x_s := [1]dagda.Keystroke{{mods = {prim, .Shift}, key = "x"}}
	testing.expect_value(t, dagda.keymap_lookup(&idx, comp_ctx[:], x_s[:], allow_all, nil).binding.action, "awen.fmt_strike")
	c_s := [1]dagda.Keystroke{{mods = {prim, .Shift}, key = "c"}}
	testing.expect_value(t, dagda.keymap_lookup(&idx, comp_ctx[:], c_s[:], allow_all, nil).binding.action, "awen.fmt_code")

	// Global unread cycling & Mark All Read chords.
	au_s := [1]dagda.Keystroke{{mods = {.Alt, .Shift}, key = "up"}}
	testing.expect_value(t, dagda.keymap_lookup(&idx, nil, au_s[:], allow_all, nil).binding.action, "awen.prev_unread_channel")
	ad_s := [1]dagda.Keystroke{{mods = {.Alt, .Shift}, key = "down"}}
	testing.expect_value(t, dagda.keymap_lookup(&idx, nil, ad_s[:], allow_all, nil).binding.action, "awen.next_unread_channel")
	se_s := [1]dagda.Keystroke{{mods = {.Shift}, key = "escape"}}
	testing.expect_value(t, dagda.keymap_lookup(&idx, nil, se_s[:], allow_all, nil).binding.action, "awen.mark_all_read")
}
