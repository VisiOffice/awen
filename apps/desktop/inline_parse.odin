package main

import "core:fmt"
import "core:strings"
import "core:sync"
import "dagda:dagda"

import "awen:client"

is_ident_char :: proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.'
}

is_url_char :: proc(c: byte) -> bool {
	return c > ' ' && c != '<' && c != '>' && c != '"' && c != '\'' && c != ')' && c != ']'
}

// Strips inline Markdown delimiters (**bold**, ~~strike~~, _italic_, `code`) into
// clean display text stored in dst_buf, records rich Text_Style_Span ranges, and
// emits theme-aware clickable Text_Link runs for URLs, @mentions, and #channels.
format_and_parse_message_body :: proc(
	app: ^Desktop_App,
	elem_id: dagda.Object_Id,
	raw: string,
	row_buf: ^Msg_Row_Buf,
	link_count: ^int,
) -> string {
	t := app.theme
	row_buf.span_count = 0

	// Pass 1: strip Markdown syntax into row_buf.body_buf while recording style spans.
	out_len := 0
	write_slice :: proc(dst: []u8, out_len: ^int, src: string) -> (start, end: int) {
		start = out_len^
		avail := len(dst) - out_len^
		n := min(len(src), avail)
		if n > 0 {
			copy(dst[out_len^:out_len^ + n], src[:n])
			out_len^ += n
		}
		return start, out_len^
	}

	n := len(raw)
	i := 0
	for i < n && out_len < len(row_buf.body_buf) {
		// **bold**
		if i + 4 < n && raw[i] == '*' && raw[i + 1] == '*' {
			if end_rel := strings.index(raw[i + 2:], "**"); end_rel > 0 {
				inner := raw[i + 2:i + 2 + end_rel]
				s, e := write_slice(row_buf.body_buf[:], &out_len, inner)
				if e > s && row_buf.span_count < MAX_SPANS_PER_MSG {
					row_buf.spans[row_buf.span_count] = {
						start = s,
						end   = e,
						style = {bold = true, color = t.text_primary},
					}
					row_buf.span_count += 1
				}
				i += 2 + end_rel + 2
				continue
			}
		}

		// ~~strikethrough~~
		if i + 4 < n && raw[i] == '~' && raw[i + 1] == '~' {
			if end_rel := strings.index(raw[i + 2:], "~~"); end_rel > 0 {
				inner := raw[i + 2:i + 2 + end_rel]
				s, e := write_slice(row_buf.body_buf[:], &out_len, inner)
				if e > s && row_buf.span_count < MAX_SPANS_PER_MSG {
					row_buf.spans[row_buf.span_count] = {
						start = s,
						end   = e,
						style = {strikethrough = true, color = t.text_muted},
					}
					row_buf.span_count += 1
				}
				i += 2 + end_rel + 2
				continue
			}
		}

		// `inline code`
		if raw[i] == '`' && i + 2 < n {
			if end_rel := strings.index_byte(raw[i + 1:], '`'); end_rel > 0 {
				inner := raw[i + 1:i + 1 + end_rel]
				s, e := write_slice(row_buf.body_buf[:], &out_len, inner)
				if e > s && row_buf.span_count < MAX_SPANS_PER_MSG {
					row_buf.spans[row_buf.span_count] = {
						start = s,
						end   = e,
						style = {
							color       = t.code_fg,
							background  = t.code_bg,
							font_family = "monospace",
						},
					}
					row_buf.span_count += 1
				}
				i += 1 + end_rel + 1
				continue
			}
		}

		// _italic_ (bounded by whitespace or start/end so snake_case isn't touched)
		if raw[i] == '_' && i + 2 < n && (i == 0 || raw[i - 1] == ' ' || raw[i - 1] == '\n') {
			if end_rel := strings.index_byte(raw[i + 1:], '_'); end_rel > 0 {
				after := i + 1 + end_rel + 1
				if after == n || raw[after] == ' ' || raw[after] == '\n' || raw[after] == '.' || raw[after] == ',' || raw[after] == '!' {
					inner := raw[i + 1:i + 1 + end_rel]
					s, e := write_slice(row_buf.body_buf[:], &out_len, inner)
					if e > s && row_buf.span_count < MAX_SPANS_PER_MSG {
						row_buf.spans[row_buf.span_count] = {
							start = s,
							end   = e,
							style = {italic = true, color = t.text_secondary},
						}
						row_buf.span_count += 1
					}
					i = after
					continue
				}
			}
		}

		row_buf.body_buf[out_len] = raw[i]
		out_len += 1
		i += 1
	}

	text := string(row_buf.body_buf[:out_len])

	// Pass 2: detect clickable URLs, @mentions, and #channels on the clean display string.
	m := len(text)
	p := 0
	for p < m {
		if (strings.has_prefix(text[p:], "https://") || strings.has_prefix(text[p:], "http://")) &&
		   (p == 0 || text[p - 1] == ' ' || text[p - 1] == '\n' || text[p - 1] == '(') {
			j := p
			for j < m && is_url_char(text[j]) {
				j += 1
			}
			for j > p && (text[j - 1] == '.' || text[j - 1] == ',' || text[j - 1] == ';' || text[j - 1] == '!') {
				j -= 1
			}
			if j > p + 8 && link_count^ < MAX_TEXT_LINKS && app.inline_target_n < MAX_TEXT_LINKS {
				aid := ID_INLINE_LINK_BASE + dagda.Object_Id(app.inline_target_n)
				app.inline_targets[app.inline_target_n] = {
					action_id = aid,
					kind      = .Url,
					value     = text[p:j],
				}
				app.inline_target_n += 1
				app.text_links[link_count^] = {
					id          = elem_id,
					start       = p,
					end         = j,
					action_id   = aid,
					role        = "msg.link",
					kind        = .Link,
					style       = {color = t.link_fg, underline = true},
					hover_style = {color = t.link_hover, underline = true},
				}
				link_count^ += 1
			}
			p = j
			continue
		}

		if text[p] == '@' && (p == 0 || text[p - 1] == ' ' || text[p - 1] == '\n' || text[p - 1] == '(') {
			j := p + 1
			for j < m && is_ident_char(text[j]) {
				j += 1
			}
			for j > p + 1 && (text[j - 1] == '.' || text[j - 1] == '-') {
				j -= 1
			}
			if j > p + 1 && link_count^ < MAX_TEXT_LINKS && app.inline_target_n < MAX_TEXT_LINKS {
				aid := ID_INLINE_LINK_BASE + dagda.Object_Id(app.inline_target_n)
				app.inline_targets[app.inline_target_n] = {
					action_id = aid,
					kind      = .Mention,
					value     = text[p + 1:j],
				}
				app.inline_target_n += 1
				app.text_links[link_count^] = {
					id          = elem_id,
					start       = p,
					end         = j,
					action_id   = aid,
					role        = "msg.mention",
					kind        = .Entity,
					style       = {color = t.mention_fg, bold = true, background = t.mention_bg},
					hover_style = {underline = true, background = t.mention_bg},
				}
				link_count^ += 1
			}
			p = j
			continue
		}

		if text[p] == '#' && (p == 0 || text[p - 1] == ' ' || text[p - 1] == '\n' || text[p - 1] == '(') {
			j := p + 1
			for j < m && is_ident_char(text[j]) {
				j += 1
			}
			for j > p + 1 && (text[j - 1] == '.' || text[j - 1] == '-') {
				j -= 1
			}
			if j > p + 1 && link_count^ < MAX_TEXT_LINKS && app.inline_target_n < MAX_TEXT_LINKS {
				aid := ID_INLINE_LINK_BASE + dagda.Object_Id(app.inline_target_n)
				app.inline_targets[app.inline_target_n] = {
					action_id = aid,
					kind      = .Channel,
					value     = text[p + 1:j],
				}
				app.inline_target_n += 1
				app.text_links[link_count^] = {
					id          = elem_id,
					start       = p,
					end         = j,
					action_id   = aid,
					role        = "msg.channel",
					kind        = .Entity,
					style       = {color = t.channel_fg, bold = true, background = t.channel_bg},
					hover_style = {underline = true, background = t.channel_bg},
				}
				link_count^ += 1
			}
			p = j
			continue
		}

		// #36 Admin Tabs & Custom Emoji: highlight registered :slug: custom emoji tokens
		if text[p] == ':' && (p == 0 || text[p - 1] == ' ' || text[p - 1] == '\n' || text[p - 1] == '(') {
			j := p + 1
			for j < m && j - (p + 1) < 32 {
				ch := text[j]
				if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-' {
					j += 1
				} else {
					break
				}
			}
			if j < m && text[j] == ':' && j - (p + 1) >= 2 {
				after := j + 1
				if after == m || text[after] == ' ' || text[after] == '\n' || text[after] == '.' || text[after] == ',' || text[after] == '!' || text[after] == '?' || text[after] == ')' || text[after] == ']' {
					slug := text[p + 1:j]
					if cemoji_exists(app, slug) && row_buf.span_count < MAX_SPANS_PER_MSG {
						overlaps := false
						for si in 0 ..< row_buf.span_count {
							sp := row_buf.spans[si]
							if p < sp.end && after > sp.start {
								overlaps = true
								break
							}
						}
						if !overlaps {
							row_buf.spans[row_buf.span_count] = {
								start = p,
								end   = after,
								style = {color = t.accent_hover, bold = true, background = t.accent_soft},
							}
							row_buf.span_count += 1
						}
					}
					p = after
					continue
				}
			}
		}

		p += 1
	}

	// Keep style spans sorted by start byte offset for Dagda rich text rendering.
	for si := 1; si < row_buf.span_count; si += 1 {
		key := row_buf.spans[si]
		sj := si - 1
		for sj >= 0 && row_buf.spans[sj].start > key.start {
			row_buf.spans[sj + 1] = row_buf.spans[sj]
			sj -= 1
		}
		row_buf.spans[sj + 1] = key
	}

	return text
}

// Computes plain-text length after stripping Markdown syntax for accurate virtual-list height estimation.
strip_markdown_for_measure :: proc(raw: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, len(raw), allocator)
	n := len(raw)
	i := 0
	for i < n {
		if i + 4 < n && raw[i] == '*' && raw[i + 1] == '*' {
			if rel := strings.index(raw[i + 2:], "**"); rel > 0 {
				strings.write_string(&b, raw[i + 2:i + 2 + rel])
				i += 2 + rel + 2
				continue
			}
		}
		if i + 4 < n && raw[i] == '~' && raw[i + 1] == '~' {
			if rel := strings.index(raw[i + 2:], "~~"); rel > 0 {
				strings.write_string(&b, raw[i + 2:i + 2 + rel])
				i += 2 + rel + 2
				continue
			}
		}
		if raw[i] == '`' && i + 2 < n {
			if rel := strings.index_byte(raw[i + 1:], '`'); rel > 0 {
				strings.write_string(&b, raw[i + 1:i + 1 + rel])
				i += 1 + rel + 1
				continue
			}
		}
		strings.write_byte(&b, raw[i])
		i += 1
	}
	return strings.to_string(b)
}

// Detects active /, @, or # autocomplete token right before the composer caret.
detect_composer_token :: proc(text: string, caret: int) -> (kind: Autocomplete_Kind, at: int, query: string) {
	c := clamp(caret, 0, len(text))
	if c == 0 {
		return .None, -1, ""
	}
	if text[0] == '/' && strings.index_any(text[:c], " \t\n\r") < 0 {
		return .Slash, 0, text[1:c]
	}
	for i := c - 1; i >= 0; i -= 1 {
		switch text[i] {
		case ' ', '\n', '\t', '\r':
			return .None, -1, ""
		case '@':
			if i == 0 || text[i - 1] == ' ' || text[i - 1] == '\n' {
				return .Mention, i, text[i + 1:c]
			}
			return .None, -1, ""
		case '#':
			if i == 0 || text[i - 1] == ' ' || text[i - 1] == '\n' {
				return .Channel, i, text[i + 1:c]
			}
			return .None, -1, ""
		// #36 Admin Tabs & Custom Emoji: :slug: autocomplete trigger
		case ':':
			if i == 0 || text[i - 1] == ' ' || text[i - 1] == '\n' {
				if c - (i + 1) >= 1 && strings.index_byte(text[i + 1:c], ':') < 0 {
					return .Emoji, i, text[i + 1:c]
				}
			}
			return .None, -1, ""
		}
	}
	return .None, -1, ""
}

// Populates app.ac_* matches from client_state for the caret-anchored popover (#346).
refresh_composer_autocomplete :: proc(app: ^Desktop_App) {
	app.ac_kind = .None
	app.ac_count = 0
	app.ac_token_at = -1
	if !app.signed_in || !app.composer_focused {
		return
	}
	kind, at, query := detect_composer_token(app.composer_text, app.composer_caret)
	if kind == .None || at == app.composer_dismiss {
		return
	}
	app.ac_kind = kind
	app.ac_token_at = at
	q := strings.to_lower(query, context.temp_allocator)

	switch kind {
	case .None:
		return
	case .Slash:
		for cmd in client.SLASH_COMMANDS {
			if app.ac_count >= MAX_POPOVER_ITEMS {
				break
			}
			if q == "" || strings.has_prefix(cmd.name, q) || (cmd.alias != "" && strings.has_prefix(cmd.alias, q)) {
				_ = fmt.bprintf(app.ac_labels[app.ac_count][:], "/%s — %s", cmd.name, cmd.description)
				_ = fmt.bprintf(app.ac_inserts[app.ac_count][:], "/%s ", cmd.name)
				app.ac_count += 1
			}
		}
	case .Mention:
		sync.mutex_lock(&app.client_state.mu)
		for a in app.client_state.actors {
			if app.ac_count >= MAX_POPOVER_ITEMS {
				break
			}
			lh := strings.to_lower(a.handle, context.temp_allocator)
			ld := strings.to_lower(a.display_name, context.temp_allocator)
			if q == "" || strings.has_prefix(lh, q) || strings.contains(ld, q) {
				tag := " [agent]" if a.kind == "agent" else ""
				_ = fmt.bprintf(app.ac_labels[app.ac_count][:], "@%s  %s%s", a.handle, a.display_name, tag)
				_ = fmt.bprintf(app.ac_inserts[app.ac_count][:], "@%s ", a.handle)
				app.ac_count += 1
			}
		}
		sync.mutex_unlock(&app.client_state.mu)
	case .Channel:
		sync.mutex_lock(&app.client_state.mu)
		for ch in app.client_state.channels {
			if app.ac_count >= MAX_POPOVER_ITEMS {
				break
			}
			if ch.kind == "dm" || ch.kind == "group_dm" {
				continue
			}
			ln := strings.to_lower(ch.name, context.temp_allocator)
			if q == "" || strings.contains(ln, q) {
				_ = fmt.bprintf(app.ac_labels[app.ac_count][:], "#%s", ch.name)
				_ = fmt.bprintf(app.ac_inserts[app.ac_count][:], "#%s ", ch.name)
				app.ac_count += 1
			}
		}
		sync.mutex_unlock(&app.client_state.mu)
	// #36 Admin Tabs & Custom Emoji: :slug: autocomplete
	case .Emoji:
		items := cemoji_collect_sorted(app, context.temp_allocator)
		for ce in items {
			if app.ac_count >= MAX_POPOVER_ITEMS {
				break
			}
			ls := strings.to_lower(ce.shortcode, context.temp_allocator)
			if q == "" || strings.contains(ls, q) {
				_ = fmt.bprintf(app.ac_labels[app.ac_count][:], ":%s:  [custom]", ce.shortcode)
				_ = fmt.bprintf(app.ac_inserts[app.ac_count][:], ":%s: ", ce.shortcode)
				app.ac_count += 1
			}
		}
	}
}
