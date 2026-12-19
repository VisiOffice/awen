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

// Strips block & inline Markdown delimiters (fenced code blocks, blockquotes,
// bulleted/numbered lists, **bold**, ~~strike~~, _italic_, *italic*, `code`) into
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

	// #35 Formatting, Block Markdown & Hotkeys
	// Pass 1: parse block + inline Markdown into row_buf.body_buf and row_buf.spans.
	parsed := parse_block_markdown(raw, t, row_buf.body_buf[:], row_buf.spans[:], record_spans = true)
	row_buf.span_count = parsed.span_count
	text := parsed.text
	code_ranges := parsed.code_ranges[:parsed.code_range_count]

	// Preferences Modal: expand @handle mentions to @Display Name when Display_Name mode is active.
	Expanded_Mention :: struct {
		start:  int,
		end:    int,
		handle: string,
	}
	expanded_mentions: [16]Expanded_Mention
	expanded_mention_n := 0
	if prefs_name_display(app) == .Display_Name && strings.index_byte(text, '@') >= 0 {
		has_actors := false
		sync.mutex_lock(&app.client_state.mu)
		has_actors = len(app.client_state.actors) > 0
		sync.mutex_unlock(&app.client_state.mu)
		if has_actors {
			src := strings.clone(text, context.temp_allocator)
			out_n := 0
			p0 := 0
			sm := len(src)
			delta := 0
			sync.mutex_lock(&app.client_state.mu)
			for p0 < sm && out_n < len(row_buf.body_buf) {
				if in_c, skip_to := offset_in_code_ranges(p0 + delta, code_ranges); in_c {
					// Copy byte directly when inside a code range.
					_ = skip_to
					row_buf.body_buf[out_n] = src[p0]
					out_n += 1
					p0 += 1
					continue
				}
				if src[p0] == '@' && (p0 == 0 || src[p0 - 1] == ' ' || src[p0 - 1] == '\n' || src[p0 - 1] == '(') {
					j := p0 + 1
					for j < sm && is_ident_char(src[j]) {
						j += 1
					}
					for j > p0 + 1 && (src[j - 1] == '.' || src[j - 1] == '-') {
						j -= 1
					}
					if j > p0 + 1 {
						hdl := src[p0 + 1:j]
						disp := ""
						for a in app.client_state.actors {
							if strings.equal_fold(a.handle, hdl) && a.display_name != "" {
								disp = a.display_name
								break
							}
						}
						if disp != "" && disp != hdl && out_n + 1 + len(disp) <= len(row_buf.body_buf) {
							old_start := p0 + delta
							old_len := j - p0
							new_len := 1 + len(disp)
							diff := new_len - old_len
							m_start := out_n
							row_buf.body_buf[out_n] = '@'
							out_n += 1
							copy(row_buf.body_buf[out_n:out_n + len(disp)], disp)
							out_n += len(disp)
							m_end := out_n
							// Shift any spans & code ranges after this offset.
							if diff != 0 {
								for si in 0 ..< row_buf.span_count {
									if row_buf.spans[si].start >= old_start + old_len {
										row_buf.spans[si].start += diff
										row_buf.spans[si].end += diff
									} else if row_buf.spans[si].end > old_start {
										row_buf.spans[si].end += diff
									}
								}
								for ci in 0 ..< len(code_ranges) {
									if code_ranges[ci].start >= old_start + old_len {
										code_ranges[ci].start += diff
										code_ranges[ci].end += diff
									}
								}
								delta += diff
							}
							if expanded_mention_n < len(expanded_mentions) {
								stored_hdl := hdl
								if app.prefs.mention_handle_n < len(app.prefs.mention_handle_bufs) {
									hn := min(len(hdl), len(app.prefs.mention_handle_bufs[app.prefs.mention_handle_n]))
									copy(app.prefs.mention_handle_bufs[app.prefs.mention_handle_n][:hn], hdl[:hn])
									stored_hdl = string(app.prefs.mention_handle_bufs[app.prefs.mention_handle_n][:hn])
									app.prefs.mention_handle_n += 1
								}
								expanded_mentions[expanded_mention_n] = {start = m_start, end = m_end, handle = stored_hdl}
								expanded_mention_n += 1
							}
							p0 = j
							continue
						}
					}
				}
				row_buf.body_buf[out_n] = src[p0]
				out_n += 1
				p0 += 1
			}
			sync.mutex_unlock(&app.client_state.mu)
			text = string(row_buf.body_buf[:out_n])
		}
	}

	// Pass 2: detect clickable URLs, @mentions, and #channels on the clean display string
	// (skipping any byte ranges inside inline code or fenced code blocks).
	m := len(text)
	p := 0
	for p < m {
		if in_code, skip_to := offset_in_code_ranges(p, code_ranges); in_code {
			p = max(skip_to, p + 1)
			continue
		}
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
			// Preferences Modal: check if this @mention was expanded to @Display Name
			exp_end := -1
			exp_hdl := ""
			for ei in 0 ..< expanded_mention_n {
				if expanded_mentions[ei].start == p {
					exp_end = expanded_mentions[ei].end
					exp_hdl = expanded_mentions[ei].handle
					break
				}
			}
			if exp_end > p {
				if link_count^ < MAX_TEXT_LINKS && app.inline_target_n < MAX_TEXT_LINKS {
					aid := ID_INLINE_LINK_BASE + dagda.Object_Id(app.inline_target_n)
					app.inline_targets[app.inline_target_n] = {
						action_id = aid,
						kind      = .Mention,
						value     = exp_hdl,
					}
					app.inline_target_n += 1
					app.text_links[link_count^] = {
						id          = elem_id,
						start       = p,
						end         = exp_end,
						action_id   = aid,
						role        = "msg.mention",
						kind        = .Entity,
						style       = {color = t.mention_fg, bold = true, background = t.mention_bg},
						hover_style = {underline = true, background = t.mention_bg},
					}
					link_count^ += 1
				}
				p = exp_end
				continue
			}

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

// #35 Formatting, Block Markdown & Hotkeys
// Computes plain-text after stripping block & inline Markdown syntax identically
// to format_and_parse_message_body for accurate virtual-list height estimation.
strip_markdown_for_measure :: proc(raw: string, allocator := context.temp_allocator) -> string {
	return strip_block_markdown_for_measure(raw, allocator)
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
		// #36 Admin Tabs & Custom Emoji + #40 Unified Composer: :slug: autocomplete trigger
		case ':':
			if i == 0 || text[i - 1] == ' ' || text[i - 1] == '\n' {
				if strings.index_byte(text[i + 1:c], ':') < 0 {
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
	// #40 Unified Composer: clear previous frame's autocomplete label/insert buffers so shorter rows never show stale tail bytes.
	app.ac_labels = {}
	app.ac_inserts = {}
	if !app.signed_in || !app.composer_focused || app.composer_anchor != app.composer_caret {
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
			if a.status == "revoked" {
				continue
			}
			lh := strings.to_lower(a.handle, context.temp_allocator)
			ld := strings.to_lower(a.display_name, context.temp_allocator)
			if q == "" || strings.has_prefix(lh, q) || strings.contains(ld, q) {
				if a.kind == "agent" {
					paused_s := " [Paused]" if app.client_state.paused_agent_ids[a.id] else ""
					role_line := ""
					if prof, ok := app.client_state.agent_profiles_by_id[a.id]; ok {
						role_line = client.get_agent_role_summary(prof.instructions, 38, context.temp_allocator)
					}
					if role_line != "" {
						_ = fmt.bprintf(app.ac_labels[app.ac_count][:], "@%s  %s [AI]%s — %s", a.handle, a.display_name, paused_s, role_line)
					} else {
						_ = fmt.bprintf(app.ac_labels[app.ac_count][:], "@%s  %s [AI]%s", a.handle, a.display_name, paused_s)
					}
				} else {
					_ = fmt.bprintf(app.ac_labels[app.ac_count][:], "@%s  %s", a.handle, a.display_name)
				}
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
	// #36 Admin Tabs & Custom Emoji + #40 Unified Composer: :slug: autocomplete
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
		composer_append_standard_emoji_ac(app, q)
	}
}
