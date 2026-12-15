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

// Parses inline https:// links, @mentions, #channels (into Dagda Text_Link runs)
// and ~~strikethrough~~ / *bold* / `code` (into Dagda Text_Style_Span runs).
parse_message_inline_runs :: proc(
	app: ^Desktop_App,
	elem_id: dagda.Object_Id,
	text: string,
	row_buf: ^Msg_Row_Buf,
	link_count: ^int,
) {
	row_buf.span_count = 0
	n := len(text)
	i := 0
	for i < n {
		// 1. https:// or http:// URLs
		if (strings.has_prefix(text[i:], "https://") || strings.has_prefix(text[i:], "http://")) &&
		   (i == 0 || text[i - 1] == ' ' || text[i - 1] == '\n' || text[i - 1] == '(') {
			j := i
			for j < n && is_url_char(text[j]) {
				j += 1
			}
			for j > i && (text[j - 1] == '.' || text[j - 1] == ',' || text[j - 1] == ';' || text[j - 1] == '!') {
				j -= 1
			}
			if j > i + 8 && link_count^ < MAX_TEXT_LINKS && app.inline_target_n < MAX_TEXT_LINKS {
				aid := ID_INLINE_LINK_BASE + dagda.Object_Id(app.inline_target_n)
				app.inline_targets[app.inline_target_n] = {
					action_id = aid,
					kind      = .Url,
					value     = text[i:j],
				}
				app.inline_target_n += 1
				app.text_links[link_count^] = {
					id          = elem_id,
					start       = i,
					end         = j,
					action_id   = aid,
					role        = "msg.link",
					kind        = .Link,
					style       = {color = dagda.Color{104, 184, 255, 255}, underline = true},
					hover_style = {color = dagda.Color{165, 214, 255, 255}, underline = true},
				}
				link_count^ += 1
			}
			i = j
			continue
		}

		// 2. @mentions
		if text[i] == '@' && (i == 0 || text[i - 1] == ' ' || text[i - 1] == '\n' || text[i - 1] == '(') {
			j := i + 1
			for j < n && is_ident_char(text[j]) {
				j += 1
			}
			for j > i + 1 && (text[j - 1] == '.' || text[j - 1] == '-') {
				j -= 1
			}
			if j > i + 1 && link_count^ < MAX_TEXT_LINKS && app.inline_target_n < MAX_TEXT_LINKS {
				aid := ID_INLINE_LINK_BASE + dagda.Object_Id(app.inline_target_n)
				app.inline_targets[app.inline_target_n] = {
					action_id = aid,
					kind      = .Mention,
					value     = text[i + 1:j],
				}
				app.inline_target_n += 1
				app.text_links[link_count^] = {
					id          = elem_id,
					start       = i,
					end         = j,
					action_id   = aid,
					role        = "msg.mention",
					kind        = .Entity,
					style       = {color = dagda.Color{130, 232, 168, 255}, bold = true, background = dagda.Color{28, 62, 48, 255}},
					hover_style = {underline = true, background = dagda.Color{38, 84, 65, 255}},
				}
				link_count^ += 1
			}
			i = j
			continue
		}

		// 3. #channels
		if text[i] == '#' && (i == 0 || text[i - 1] == ' ' || text[i - 1] == '\n' || text[i - 1] == '(') {
			j := i + 1
			for j < n && is_ident_char(text[j]) {
				j += 1
			}
			for j > i + 1 && (text[j - 1] == '.' || text[j - 1] == '-') {
				j -= 1
			}
			if j > i + 1 && link_count^ < MAX_TEXT_LINKS && app.inline_target_n < MAX_TEXT_LINKS {
				aid := ID_INLINE_LINK_BASE + dagda.Object_Id(app.inline_target_n)
				app.inline_targets[app.inline_target_n] = {
					action_id = aid,
					kind      = .Channel,
					value     = text[i + 1:j],
				}
				app.inline_target_n += 1
				app.text_links[link_count^] = {
					id          = elem_id,
					start       = i,
					end         = j,
					action_id   = aid,
					role        = "msg.channel",
					kind        = .Entity,
					style       = {color = dagda.Color{186, 174, 255, 255}, bold = true, background = dagda.Color{46, 42, 84, 255}},
					hover_style = {underline = true, background = dagda.Color{64, 58, 112, 255}},
				}
				link_count^ += 1
			}
			i = j
			continue
		}

		// 4. ~~strikethrough~~
		if i + 4 < n && text[i] == '~' && text[i + 1] == '~' {
			if end_rel := strings.index(text[i + 2:], "~~"); end_rel > 0 && row_buf.span_count < MAX_SPANS_PER_MSG {
				end_idx := i + 2 + end_rel + 2
				row_buf.spans[row_buf.span_count] = {
					start = i,
					end   = end_idx,
					style = {strikethrough = true, color = app.theme.text_muted},
				}
				row_buf.span_count += 1
				i = end_idx
				continue
			}
		}

		// 5. **bold**
		if i + 4 < n && text[i] == '*' && text[i + 1] == '*' {
			if end_rel := strings.index(text[i + 2:], "**"); end_rel > 0 && row_buf.span_count < MAX_SPANS_PER_MSG {
				end_idx := i + 2 + end_rel + 2
				row_buf.spans[row_buf.span_count] = {
					start = i,
					end   = end_idx,
					style = {bold = true, color = app.theme.text_primary},
				}
				row_buf.span_count += 1
				i = end_idx
				continue
			}
		}

		// 6. `inline code`
		if text[i] == '`' && i + 2 < n {
			if end_rel := strings.index_byte(text[i + 1:], '`'); end_rel > 0 && row_buf.span_count < MAX_SPANS_PER_MSG {
				end_idx := i + 1 + end_rel + 1
				row_buf.spans[row_buf.span_count] = {
					start = i,
					end   = end_idx,
					style = {color = dagda.Color{244, 180, 124, 255}},
				}
				row_buf.span_count += 1
				i = end_idx
				continue
			}
		}

		i += 1
	}
}

// Detects active /, @, or # autocomplete token right before the composer caret.
detect_composer_token :: proc(text: string, caret: int) -> (kind: Autocomplete_Kind, at: int, query: string) {
	c := clamp(caret, 0, len(text))
	if c == 0 {
		return .None, -1, ""
	}
	// Leading /slash command (only at start of message with no whitespace yet).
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
	}
}
