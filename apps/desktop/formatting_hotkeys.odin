package main

// #35 Formatting, Block Markdown & Hotkeys
//
// Dedicated module for:
//   1. Rich composer formatting shortcuts (Ctrl/Cmd+B/I/Shift+X/Shift+C) and
//      subtle mini formatting toolbar strip (Object_Ids 3_700..3_799).
//   2. Block + inline Markdown parser (fenced code blocks, blockquotes, bulleted
//      & numbered lists, plus inline bold/italic/strikethrough/code) and exact
//      multiline height measurement for Dagda virtual lists.
//   3. Slack-parity unread channel cycling (Alt+Shift+Up/Down) and Mark All
//      Channels Read (Shift+Esc).

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

import "awen:client"
import "awen:protocol"

// Reserved Object_Id range 3_700 .. 3_799 for Issue #35.
ID_FMT_BOLD   :: dagda.Object_Id(3_700)
ID_FMT_ITALIC :: dagda.Object_Id(3_701)
ID_FMT_STRIKE :: dagda.Object_Id(3_702)
ID_FMT_CODE   :: dagda.Object_Id(3_703)
ID_FMT_QUOTE  :: dagda.Object_Id(3_704)
ID_FMT_BULLET :: dagda.Object_Id(3_705)
ID_FMT_SEP    :: dagda.Object_Id(3_706)

Composer_Format_Kind :: enum {
	Bold,
	Italic,
	Strike,
	Code,
	Quote,
	Bullet,
}

Code_Byte_Range :: struct {
	start: int,
	end:   int,
}

MAX_CODE_RANGES_PER_MSG :: 32

Markdown_Parse_Result :: struct {
	text:             string,
	span_count:       int,
	code_ranges:      [MAX_CODE_RANGES_PER_MSG]Code_Byte_Range,
	code_range_count: int,
	has_code_block:   bool,
}

is_fmt_toolbar_id :: proc(id: dagda.Object_Id) -> bool {
	return id >= ID_FMT_BOLD && id <= ID_FMT_BULLET
}

// Pure composer formatting transform: wraps/unwraps inline delimiters or
// prefixes lines with "> " / "- " while computing the exact new selection range.
format_composer_text :: proc(
	text: string,
	anchor, caret: int,
	kind: Composer_Format_Kind,
	allocator := context.temp_allocator,
) -> (
	result: string,
	new_anchor: int,
	new_caret: int,
) {
	n := len(text)
	a := clamp(anchor, 0, n)
	c := clamp(caret, 0, n)
	lo := min(a, c)
	hi := max(a, c)

	switch kind {
	case .Bold, .Italic, .Strike, .Code:
		delim := "**"
		switch kind {
		case .Bold:   delim = "**"
		case .Italic: delim = "_"
		case .Strike: delim = "~~"
		case .Code:   delim = "`"
		case .Quote, .Bullet:
		}
		dlen := len(delim)

		// Collapsed caret: insert paired delimiters with caret inside (e.g. **|**).
		if lo == hi {
			result = strings.concatenate({text[:lo], delim, delim, text[lo:]}, allocator)
			pos := lo + dlen
			return result, pos, pos
		}

		sel := text[lo:hi]
		// Smart toggle: if selection itself starts and ends with delim, unwrap it.
		if len(sel) >= 2 * dlen && strings.has_prefix(sel, delim) && strings.has_suffix(sel, delim) {
			inner := sel[dlen:len(sel) - dlen]
			result = strings.concatenate({text[:lo], inner, text[hi:]}, allocator)
			return result, lo, lo + len(inner)
		}
		// Smart toggle: if delimiters sit immediately around selection, unwrap them.
		if lo >= dlen && hi + dlen <= n && text[lo - dlen:lo] == delim && text[hi:hi + dlen] == delim {
			result = strings.concatenate({text[:lo - dlen], sel, text[hi + dlen:]}, allocator)
			return result, lo - dlen, hi - dlen
		}

		// Wrap selection and keep inner text selected.
		result = strings.concatenate({text[:lo], delim, sel, delim, text[hi:]}, allocator)
		return result, lo + dlen, hi + dlen

	case .Quote, .Bullet:
		prefix := "> " if kind == .Quote else "- "
		plen := len(prefix)

		if n == 0 {
			result = strings.clone(prefix, allocator)
			return result, plen, plen
		}

		// Expand to full line boundaries covering [lo, hi].
		line_start := lo
		for line_start > 0 && text[line_start - 1] != '\n' {
			line_start -= 1
		}
		line_end := hi
		if hi > lo && hi <= n && text[hi - 1] == '\n' {
			line_end = hi - 1
		} else {
			for line_end < n && text[line_end] != '\n' {
				line_end += 1
			}
		}

		block := text[line_start:line_end]
		b := strings.builder_make(0, n + plen * 4, allocator)
		strings.write_string(&b, text[:line_start])

		// Check if every affected line already has the prefix; if so, toggle it off.
		all_prefixed := true
		{
			p := 0
			for p <= len(block) {
				nl := strings.index_byte(block[p:], '\n')
				seg := block[p:] if nl < 0 else block[p:p + nl]
				if !strings.has_prefix(seg, prefix) {
					all_prefixed = false
					break
				}
				if nl < 0 {
					break
				}
				p += nl + 1
			}
		}

		first_delta := 0
		total_delta := 0
		{
			p := 0
			line_idx := 0
			for p <= len(block) {
				nl := strings.index_byte(block[p:], '\n')
				seg := block[p:] if nl < 0 else block[p:p + nl]
				if all_prefixed {
					strings.write_string(&b, seg[plen:])
					if line_idx == 0 {
						first_delta = -plen
					}
					total_delta -= plen
				} else {
					strings.write_string(&b, prefix)
					strings.write_string(&b, seg)
					if line_idx == 0 {
						first_delta = plen
					}
					total_delta += plen
				}
				if nl < 0 {
					break
				}
				strings.write_byte(&b, '\n')
				p += nl + 1
				line_idx += 1
			}
		}

		strings.write_string(&b, text[line_end:])
		result = strings.to_string(b)
		if lo == hi {
			pos := clamp(lo + first_delta, line_start, len(result))
			return result, pos, pos
		}
		na := clamp(lo + first_delta, line_start, len(result))
		nc := clamp(hi + total_delta, na, len(result))
		return result, na, nc
	}

	return strings.clone(text, allocator), a, c
}

// Applies a formatting shortcut or toolbar click to the active composer buffer.
apply_composer_format :: proc(app: ^Desktop_App, kind: Composer_Format_Kind) -> bool {
	if !app.signed_in {
		return false
	}
	next, na, nc := format_composer_text(app.composer_text, app.composer_anchor, app.composer_caret, kind, context.temp_allocator)
	n := min(len(next), len(app.composer_buf))
	copy(app.composer_buf[:n], next[:n])
	app.composer_text = string(app.composer_buf[:n])
	app.composer_anchor = clamp(na, 0, n)
	app.composer_caret = clamp(nc, 0, n)
	app.composer_dismiss = -1
	_ = sdlhost.request_text_selection(ID_COMPOSER_FIELD, app.composer_anchor, app.composer_caret)
	return true
}

handle_fmt_button_click :: proc(app: ^Desktop_App, id: dagda.Object_Id) -> bool {
	switch id {
	case ID_FMT_BOLD:   return apply_composer_format(app, .Bold)
	case ID_FMT_ITALIC: return apply_composer_format(app, .Italic)
	case ID_FMT_STRIKE: return apply_composer_format(app, .Strike)
	case ID_FMT_CODE:   return apply_composer_format(app, .Code)
	case ID_FMT_QUOTE:  return apply_composer_format(app, .Quote)
	case ID_FMT_BULLET: return apply_composer_format(app, .Bullet)
	}
	return false
}

// Renders the compact borderless mini formatting toolbar right beside the
// composer hint line without increasing COMPOSER_H.
build_composer_formatting_strip :: proc(
	app: ^Desktop_App,
	c: ^Builder_Cursor,
	tip_n: ^int,
	main_x, comp_y, main_w: f32,
	is_editing: bool,
) {
	t := app.theme
	mod_s := "⌘" when ODIN_OS == .Darwin else "Ctrl+"

	Fmt_Btn_Spec :: struct {
		id:    dagda.Object_Id,
		role:  string,
		label: string,
		w:     f32,
		tip:   string,
	}
	specs := [6]Fmt_Btn_Spec{
		{ID_FMT_BOLD,   "composer.fmt_bold",   "B",   25, fmt.tprintf("Bold (%sB)", mod_s)},
		{ID_FMT_ITALIC, "composer.fmt_italic", "I",   23, fmt.tprintf("Italic (%sI)", mod_s)},
		{ID_FMT_STRIKE, "composer.fmt_strike", "S",   25, fmt.tprintf("Strikethrough (%sShift+X)", mod_s)},
		{ID_FMT_CODE,   "composer.fmt_code",   "</>", 33, fmt.tprintf("Inline code (%sShift+C)", mod_s)},
		{ID_FMT_QUOTE,  "composer.fmt_quote",  "“”",  26, "Blockquote (> )"},
		{ID_FMT_BULLET, "composer.fmt_bullet", "•",   24, "Bulleted list (- )"},
	}

	bx := main_x + 16
	by := comp_y + 64
	bh: f32 = 22
	hint_x := main_x + 16
	// Preferences Modal: honor "Show composer formatting toolbar"
	if prefs_show_fmt_toolbar(app) {
		btn_style := dagda.Button_Style{
			fill          = t.bg_header,
			hover         = t.bg_hover,
			border        = t.bg_header,
			text          = t.text_secondary,
			corner_radius = 5,
			font_size     = 12,
			align         = .Center,
		}

		for sp in specs {
			add_button(app, c, sp.id, sp.role, sp.label, {bx, by, sp.w, bh}, btn_style)
			if tip_n^ < MAX_TOOLTIPS {
				tip_s := fmt.bprintf(app.tooltip_bufs[tip_n^][:], "%s", sp.tip)
				app.tooltips[tip_n^] = {id = sp.id, text = tip_s}
				tip_n^ += 1
			}
			bx += sp.w + 3
		}

		// Subtle 1px divider between formatting strip and hint text.
		sep_x := bx + 4
		add_rect(app, c, ID_FMT_SEP, "composer.fmt_sep", {sep_x, by + 4, 1, 14}, t.border)
		hint_x = sep_x + 10
	}

	hint_w := max(main_x + main_w - 16 - hint_x, 80)
	hint_txt: string
	enter_sends := prefs_enter_sends(app)
	if is_editing {
		hint_txt = "Enter save · Shift+Enter newline · Esc cancel" if enter_sends else ("⌘Enter save · Enter newline · Esc cancel" when ODIN_OS == .Darwin else "Ctrl+Enter save · Enter newline · Esc cancel")
	} else if !enter_sends {
		if hint_w >= 390 {
			hint_txt = "⌘Enter send · Enter newline · ⌘U attach · ⌘/ shortcuts" when ODIN_OS == .Darwin else "Ctrl+Enter send · Enter newline · Ctrl+U attach · Ctrl+/ shortcuts"
		} else {
			hint_txt = "⌘Enter send · Enter newline" when ODIN_OS == .Darwin else "Ctrl+Enter send · Enter newline"
		}
	} else if hint_w >= 390 {
		hint_txt = "Enter send · Shift+Enter newline · ⌘U attach · ⌘/ shortcuts" when ODIN_OS == .Darwin else "Enter send · Shift+Enter newline · Ctrl+U attach · Ctrl+/ shortcuts"
	} else {
		hint_txt = "Enter send · Shift+Enter newline"
	}
	add_label(app, c, ID_COMPOSER_HINT, "composer.hint", hint_txt, {hint_x, by + 2, hint_w, 18}, {
		box = .None, color = t.text_muted, font_size = 11, align = .Left, valign = .Middle, inset = 0,
	})
}

// ============================================================================
// Block + Inline Markdown Parser & Multiline Measurement
// ============================================================================

@(private = "file")
md_write_slice :: proc(dst: []u8, out_len: ^int, src: string) -> (start, end: int) {
	start = out_len^
	avail := len(dst) - out_len^
	n := min(len(src), avail)
	if n > 0 {
		copy(dst[out_len^:out_len^ + n], src[:n])
		out_len^ += n
	}
	return start, out_len^
}

@(private = "file")
md_write_byte :: proc(dst: []u8, out_len: ^int, b: u8) {
	if out_len^ < len(dst) {
		dst[out_len^] = b
		out_len^ += 1
	}
}

@(private = "file")
md_push_span :: proc(spans: []dagda.Text_Style_Span, span_count: ^int, start, end: int, style: dagda.Text_Style) {
	if end > start && span_count^ < len(spans) {
		spans[span_count^] = {start = start, end = end, style = style}
		span_count^ += 1
	}
}

@(private = "file")
md_push_code_range :: proc(res: ^Markdown_Parse_Result, start, end: int) {
	if end > start && res.code_range_count < MAX_CODE_RANGES_PER_MSG {
		res.code_ranges[res.code_range_count] = {start = start, end = end}
		res.code_range_count += 1
	}
}

// Checks whether a line starts with an opening ``` code fence (up to 3 leading spaces).
@(private = "file")
md_is_fence_open :: proc(line: string) -> (is_open: bool, rest: string) {
	p := 0
	for p < len(line) && p < 3 && line[p] == ' ' {
		p += 1
	}
	if p + 3 <= len(line) && line[p] == '`' && line[p + 1] == '`' && line[p + 2] == '`' {
		return true, line[p + 3:]
	}
	return false, ""
}

// Checks whether a line is a closing ``` fence (up to 3 leading spaces, ``` and optional whitespace).
@(private = "file")
md_is_fence_close :: proc(line: string) -> bool {
	p := 0
	for p < len(line) && p < 3 && line[p] == ' ' {
		p += 1
	}
	if p + 3 > len(line) || line[p] != '`' || line[p + 1] != '`' || line[p + 2] != '`' {
		return false
	}
	for q := p + 3; q < len(line); q += 1 {
		if line[q] != ' ' && line[q] != '\t' && line[q] != '\r' {
			return false
		}
	}
	return true
}

// Parses inline Markdown (**bold**, ~~strike~~, `code`, _italic_, *italic*) within a single line.
@(private = "file")
md_parse_inline_line :: proc(
	line: string,
	t: Awen_Theme,
	dst: []u8,
	out_len: ^int,
	spans: []dagda.Text_Style_Span,
	res: ^Markdown_Parse_Result,
	record_spans: bool,
) {
	n := len(line)
	i := 0
	for i < n && out_len^ < len(dst) {
		// **bold**
		if i + 4 < n && line[i] == '*' && line[i + 1] == '*' {
			if end_rel := strings.index(line[i + 2:], "**"); end_rel > 0 {
				inner := line[i + 2:i + 2 + end_rel]
				s, e := md_write_slice(dst, out_len, inner)
				if record_spans {
					md_push_span(spans, &res.span_count, s, e, {bold = true, color = t.text_primary})
				}
				i += 2 + end_rel + 2
				continue
			}
		}

		// ~~strikethrough~~
		if i + 4 < n && line[i] == '~' && line[i + 1] == '~' {
			if end_rel := strings.index(line[i + 2:], "~~"); end_rel > 0 {
				inner := line[i + 2:i + 2 + end_rel]
				s, e := md_write_slice(dst, out_len, inner)
				if record_spans {
					md_push_span(spans, &res.span_count, s, e, {strikethrough = true, color = t.text_muted})
				}
				i += 2 + end_rel + 2
				continue
			}
		}

		// `inline code`
		if line[i] == '`' && i + 2 < n {
			if end_rel := strings.index_byte(line[i + 1:], '`'); end_rel > 0 {
				inner := line[i + 1:i + 1 + end_rel]
				s, e := md_write_slice(dst, out_len, inner)
				md_push_code_range(res, s, e)
				if record_spans {
					md_push_span(spans, &res.span_count, s, e, {
						color       = t.code_fg,
						background  = t.code_bg,
						font_family = "monospace",
					})
				}
				i += 1 + end_rel + 1
				continue
			}
		}

		// _italic_ (bounded by whitespace or start/end so snake_case isn't touched)
		if line[i] == '_' && i + 2 < n && (i == 0 || line[i - 1] == ' ' || line[i - 1] == '(' || line[i - 1] == '[') {
			if end_rel := strings.index_byte(line[i + 1:], '_'); end_rel > 0 {
				after := i + 1 + end_rel + 1
				if after == n || line[after] == ' ' || line[after] == '.' || line[after] == ',' || line[after] == '!' || line[after] == '?' || line[after] == ')' || line[after] == ']' {
					inner := line[i + 1:i + 1 + end_rel]
					s, e := md_write_slice(dst, out_len, inner)
					if record_spans {
						md_push_span(spans, &res.span_count, s, e, {italic = true, color = t.text_secondary})
					}
					i = after
					continue
				}
			}
		}

		// *italic* (single asterisk not followed by space or *, matching MarkdownBody.tsx)
		if line[i] == '*' && i + 2 < n && line[i + 1] != '*' && line[i + 1] != ' ' {
			if end_rel := strings.index_byte(line[i + 1:], '*'); end_rel > 0 && line[i + end_rel] != ' ' {
				inner := line[i + 1:i + 1 + end_rel]
				s, e := md_write_slice(dst, out_len, inner)
				if record_spans {
					md_push_span(spans, &res.span_count, s, e, {italic = true, color = t.text_secondary})
				}
				i += 1 + end_rel + 1
				continue
			}
		}

		md_write_byte(dst, out_len, line[i])
		i += 1
	}
}

// Unified block + inline Markdown parser used by both rendering and virtual-list
// measurement so display text and line counts are always 100% synchronized.
parse_block_markdown :: proc(
	raw: string,
	t: Awen_Theme,
	dst_buf: []u8,
	spans: []dagda.Text_Style_Span,
	record_spans: bool,
) -> (res: Markdown_Parse_Result) {
	out_len := 0
	lines := strings.split(raw, "\n", context.temp_allocator)
	num_lines := len(lines)
	emitted_lines := 0

	emit_newline_if_needed :: proc(dst: []u8, out_len: ^int, emitted_lines: ^int) {
		if emitted_lines^ > 0 {
			md_write_byte(dst, out_len, '\n')
		}
		emitted_lines^ += 1
	}

	li := 0
	for li < num_lines && out_len < len(dst_buf) {
		line := strings.trim_right(lines[li], "\r")

		// 1. Fenced code block: ```lang\n...\n``` (or single-line ```code```)
		if is_open, fence_rest := md_is_fence_open(line); is_open {
			// Single-line fenced block: ```code```
			if close_idx := strings.index(fence_rest, "```"); close_idx > 0 {
				emit_newline_if_needed(dst_buf, &out_len, &emitted_lines)
				code := fence_rest[:close_idx]
				s, e := md_write_slice(dst_buf, &out_len, code)
				res.has_code_block = true
				md_push_code_range(&res, s, e)
				if record_spans {
					md_push_span(spans, &res.span_count, s, e, {
						color       = t.code_fg,
						background  = t.code_bg,
						font_family = "monospace",
						font_size   = 14,
					})
				}
				li += 1
				continue
			}

			// Multi-line fenced block: look ahead for a matching closing ``` line.
			close_li := -1
			for k := li + 1; k < num_lines; k += 1 {
				if md_is_fence_close(strings.trim_right(lines[k], "\r")) {
					close_li = k
					break
				}
			}
			if close_li > li {
				res.has_code_block = true
				code_start := -1
				code_end := -1
				for k := li + 1; k < close_li && out_len < len(dst_buf); k += 1 {
					code_line := strings.trim_right(lines[k], "\r")
					emit_newline_if_needed(dst_buf, &out_len, &emitted_lines)
					if code_start < 0 {
						code_start = out_len
					}
					_, line_end := md_write_slice(dst_buf, &out_len, code_line)
					code_end = line_end
				}
				if code_start >= 0 && code_end > code_start {
					md_push_code_range(&res, code_start, code_end)
					if record_spans {
						md_push_span(spans, &res.span_count, code_start, code_end, {
							color       = t.code_fg,
							background  = t.code_bg,
							font_family = "monospace",
							font_size   = 14,
						})
					}
				}
				li = close_li + 1
				continue
			}
		}

		// 2. Blockquote: > quote line (up to 3 leading spaces)
		{
			p := 0
			for p < len(line) && p < 3 && line[p] == ' ' {
				p += 1
			}
			if p < len(line) && line[p] == '>' {
				content := line[p + 1:]
				if len(content) > 0 && content[0] == ' ' {
					content = content[1:]
				}
				emit_newline_if_needed(dst_buf, &out_len, &emitted_lines)
				bar_s, bar_e := md_write_slice(dst_buf, &out_len, "│ ")
				if record_spans {
					md_push_span(spans, &res.span_count, bar_s, bar_e, {bold = true, color = t.accent})
				}
				// Reserve a slot for the base muted/italic quote span BEFORE inline spans
				// so later inline spans (**bold**, `code`) override it cleanly field-by-field.
				base_span_idx := -1
				if record_spans && res.span_count < len(spans) {
					base_span_idx = res.span_count
					res.span_count += 1
				}
				q_start := out_len
				md_parse_inline_line(content, t, dst_buf, &out_len, spans, &res, record_spans)
				q_end := out_len
				if base_span_idx >= 0 {
					if q_end > q_start {
						spans[base_span_idx] = {
							start = q_start,
							end   = q_end,
							style = {italic = true, color = t.text_muted},
						}
					} else {
						// Empty quote line: reclaim the unused span slot.
						if base_span_idx == res.span_count - 1 {
							res.span_count -= 1
						} else {
							spans[base_span_idx] = {}
						}
					}
				}
				li += 1
				continue
			}
		}

		// 3. Bulleted list: "- item" or "* item" (with optional indentation)
		{
			indent := 0
			for indent < len(line) && (line[indent] == ' ' || line[indent] == '\t') {
				indent += 1
			}
			if indent + 2 <= len(line) && (line[indent] == '-' || line[indent] == '*') && line[indent + 1] == ' ' {
				emit_newline_if_needed(dst_buf, &out_len, &emitted_lines)
				// Clean 2-space base indent + extra nesting indent for sub-bullets.
				nest_spaces := min((indent / 2) * 2, 6)
				for _ in 0 ..< 2 + nest_spaces {
					md_write_byte(dst_buf, &out_len, ' ')
				}
				bul_s, bul_e := md_write_slice(dst_buf, &out_len, "•")
				if record_spans {
					md_push_span(spans, &res.span_count, bul_s, bul_e, {bold = true, color = t.accent})
				}
				_, _ = md_write_slice(dst_buf, &out_len, "  ")
				md_parse_inline_line(line[indent + 2:], t, dst_buf, &out_len, spans, &res, record_spans)
				li += 1
				continue
			}
		}

		// 4. Numbered list: "1. item", "12. item" (with optional indentation)
		{
			indent := 0
			for indent < len(line) && (line[indent] == ' ' || line[indent] == '\t') {
				indent += 1
			}
			d := indent
			for d < len(line) && line[d] >= '0' && line[d] <= '9' {
				d += 1
			}
			if d > indent && d + 2 <= len(line) && line[d] == '.' && line[d + 1] == ' ' {
				emit_newline_if_needed(dst_buf, &out_len, &emitted_lines)
				nest_spaces := min((indent / 2) * 2, 6)
				for _ in 0 ..< 2 + nest_spaces {
					md_write_byte(dst_buf, &out_len, ' ')
				}
				num_s, num_e := md_write_slice(dst_buf, &out_len, line[indent:d + 1])
				if record_spans {
					md_push_span(spans, &res.span_count, num_s, num_e, {bold = true, color = t.text_secondary})
				}
				md_write_byte(dst_buf, &out_len, ' ')
				md_parse_inline_line(line[d + 2:], t, dst_buf, &out_len, spans, &res, record_spans)
				li += 1
				continue
			}
		}

		// 5. Normal prose line with inline Markdown
		emit_newline_if_needed(dst_buf, &out_len, &emitted_lines)
		md_parse_inline_line(line, t, dst_buf, &out_len, spans, &res, record_spans)
		li += 1
	}

	res.text = string(dst_buf[:out_len])
	return res
}

// Helper for Pass 2 link detection: returns true if byte offset pos is inside a code span.
offset_in_code_ranges :: proc(pos: int, ranges: []Code_Byte_Range) -> (in_code: bool, skip_to: int) {
	for r in ranges {
		if pos >= r.start && pos < r.end {
			return true, r.end
		}
	}
	return false, pos
}

// Strips block & inline Markdown identically to format_and_parse_message_body for
// accurate height estimation and previews.
strip_block_markdown_for_measure :: proc(raw: string, allocator := context.temp_allocator) -> string {
	if len(raw) == 0 {
		return ""
	}
	// Allocate scratch headroom in temp_allocator for UTF-8 bullet/quote expansions,
	// then return an exact-sized string in allocator.
	cap_len := max(len(raw) * 2 + 64, 128)
	buf := make([]u8, cap_len, context.temp_allocator)
	res := parse_block_markdown(raw, {}, buf, nil, record_spans = false)
	if allocator == context.temp_allocator {
		return res.text
	}
	return strings.clone(res.text, allocator)
}

// Counts explicit hard lines (splitting on '\n', minimum 1).
count_display_lines :: proc(text: string) -> int {
	if len(text) == 0 {
		return 1
	}
	count := 1
	for i in 0 ..< len(text) {
		if text[i] == '\n' {
			count += 1
		}
	}
	return count
}

// Pure deterministic multiline height fallback (used when no Dagda font is active,
// e.g. in unit tests, and as a lower bound alongside sdlhost.measure_text_metrics).
estimate_multiline_body_height :: proc(plain: string, measure_w: f32, has_code_block := false) -> f32 {
	w := max(measure_w, 120)
	// Conservative character width (~8.2pt proportional, ~8.8pt monospace).
	char_w: f32 = has_code_block ? 8.8 : 8.2
	chars_per_line := max(int(math.floor(w / char_w)), 12)

	total_lines := 0
	p := 0
	for p <= len(plain) {
		nl := strings.index_byte(plain[p:], '\n')
		seg := plain[p:] if nl < 0 else plain[p:p + nl]
		// Count runes (approximated safely via byte length / UTF-8 leading bytes).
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
	total_lines = max(total_lines, 1)
	return f32(total_lines) * 23 + 6
}

// Measures multiline block Markdown body height accurately using Dagda's
// measure_text_metrics (explicit '\n' lines + soft wrapping + monospace width check).
measure_message_body_height :: proc(raw: string, measure_w: f32) -> f32 {
	cap_len := max(len(raw) * 2 + 64, 128)
	buf := make([]u8, cap_len, context.temp_allocator)
	parsed := parse_block_markdown(raw, {}, buf, nil, record_spans = false)
	plain := parsed.text
	hard_lines := count_display_lines(plain)

	m, ok := sdlhost.measure_text_metrics(plain, 15, max_width = measure_w)
	if !ok {
		return estimate_multiline_body_height(plain, measure_w, parsed.has_code_block)
	}

	vis_lines := max(m.line_count, hard_lines)
	vis_h := max(math.ceil(m.size.height) + 8, f32(vis_lines) * 22.5 + 6)

	// Monospace code lines can wrap slightly earlier than proportional 15pt sans;
	// take the larger height when code blocks are present so lines never clip or overlap.
	if parsed.has_code_block {
		if mc, ok_c := sdlhost.measure_text_metrics(plain, 14, max_width = measure_w, font_family = "monospace"); ok_c {
			c_lines := max(mc.line_count, hard_lines)
			c_h := max(math.ceil(mc.size.height) + 10, f32(c_lines) * 22.5 + 8)
			vis_h = max(vis_h, c_h)
		}
	}
	return vis_h
}

// ============================================================================
// Remaining Slack-Parity Shortcuts: Unread Cycling & Mark All Read
// ============================================================================

// Finds the previous (delta < 0) or next (delta > 0) unread, non-muted channel
// in the active workspace, wrapping around cleanly.
find_next_unread_channel :: proc(
	channels: []protocol.Channel,
	unread_by_channel: map[string]int,
	notif_level_by_channel: map[string]string,
	active_id: string,
	delta: int,
) -> (
	target_id: string,
	ok: bool,
) {
	n := len(channels)
	if n == 0 {
		return "", false
	}
	step_dir := -1 if delta < 0 else 1
	cur := -1
	for ch, i in channels {
		if ch.id == active_id {
			cur = i
			break
		}
	}
	start := cur
	if start < 0 {
		start = 0 if step_dir < 0 else (n - 1)
	}

	for offset in 1 ..= n {
		idx := (start + step_dir * offset + n * 2) % n
		ch := channels[idx]
		if ch.id == active_id {
			continue
		}
		if notif_level_by_channel[ch.id] == "muted" {
			continue
		}
		if unread_by_channel[ch.id] > 0 {
			return ch.id, true
		}
	}
	return "", false
}

// Jumps to the previous (delta < 0) or next (delta > 0) unread channel (Alt+Shift+Up/Down).
step_unread_channel :: proc(app: ^Desktop_App, delta: int) -> bool {
	if !app.signed_in {
		return false
	}
	next_id := ""
	found := false
	sync.mutex_lock(&app.client_state.mu)
	if id, ok := find_next_unread_channel(
		app.client_state.channels[:],
		app.client_state.unread_by_channel,
		app.client_state.notif_level_by_channel,
		app.client_state.active_channel_id,
		delta,
	); ok {
		next_id = strings.clone(id, context.temp_allocator)
		found = true
	}
	sync.mutex_unlock(&app.client_state.mu)

	if found && next_id != "" {
		app.editing_msg_id = ""
		app.editing_channel_id = ""
		enqueue_job(app, {kind = .Select_Channel, str1 = next_id})
		return true
	}
	set_status_banner(app, "All caught up — no unread channels")
	return true
}

// Computes the highest known message seq for a channel across channel metadata
// and cached messages.
latest_seq_for_channel_locked :: proc(st: ^client.Client_State, ch: protocol.Channel) -> i64 {
	seq := ch.last_message_seq
	if msgs, has := st.messages_by_channel[ch.id]; has {
		for m in msgs {
			if m.seq > seq {
				seq = m.seq
			}
		}
	}
	return seq
}

// Marks all unread channels in the active workspace read (Shift+Esc):
// optimistically clears local unread counts, dividers, and tray badge immediately,
// then dispatches server mark-read calls on the worker thread.
trigger_mark_all_read :: proc(app: ^Desktop_App) -> bool {
	if !app.signed_in {
		return false
	}
	b := strings.builder_make(0, 256, context.temp_allocator)
	marked_count := 0

	sync.mutex_lock(&app.client_state.mu)
	for &ch in app.client_state.channels {
		cnt := app.client_state.unread_by_channel[ch.id]
		has_div := ch.id in app.client_state.channel_unread_divider_seq
		if cnt > 0 || ch.unread_count > 0 || has_div {
			seq := latest_seq_for_channel_locked(&app.client_state, ch)
			if marked_count > 0 {
				strings.write_byte(&b, ',')
			}
			fmt.sbprintf(&b, "%s=%d", ch.id, seq)
			marked_count += 1
		}
		ch.unread_count = 0
	}
	clear(&app.client_state.unread_by_channel)
	clear(&app.client_state.channel_unread_divider_seq)
	sync.atomic_add(&app.client_state.version, 1)
	sync.mutex_unlock(&app.client_state.mu)

	app.unread_below = 0

	if marked_count == 0 {
		set_status_banner(app, "All channels already read")
		return true
	}

	payload := strings.to_string(b)
	set_status_banner(app, "Marked %d %s read", marked_count, marked_count == 1 ? "channel" : "channels")
	enqueue_job(app, {kind = .Mark_All_Read, str1 = payload})
	return true
}

// Worker-thread handler for .Mark_All_Read: calls POST /v1/channels/{id}/read
// for every encoded "channel_id=seq" pair.
worker_mark_all_read :: proc(app: ^Desktop_App, encoded_pairs: string) {
	if encoded_pairs == "" {
		return
	}
	pairs := strings.split(encoded_pairs, ",", context.temp_allocator)
	failed := 0
	for pair in pairs {
		eq := strings.index_byte(pair, '=')
		if eq <= 0 {
			continue
		}
		cid := pair[:eq]
		seq, ok := strconv.parse_i64(pair[eq + 1:])
		if !ok {
			seq = 0
		}
		// If we didn't have a cached seq yet, fetch the latest message to get its seq.
		if seq <= 0 {
			if msgs, merr := client.api_list_messages(&app.api, cid, limit = 1, allocator = context.temp_allocator); merr == "" && len(msgs) > 0 {
				seq = msgs[len(msgs) - 1].seq
			}
		}
		if err := client.api_mark_read(&app.api, cid, seq); err != "" {
			failed += 1
		}
	}
	if failed > 0 {
		set_status_banner(app, "Marked read (%d channel(s) failed to sync)", failed)
	}
	_ = sdlhost.request_rebuild(app.rebuild_handle)
}
