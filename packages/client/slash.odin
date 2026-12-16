package client

import "core:fmt"
import "core:strings"

import "awen:protocol"

Slash_Command_Def :: struct {
	name:          string,
	alias:         string,
	usage:         string,
	description:   string,
	requires_args: bool,
}

SLASH_COMMANDS := [?]Slash_Command_Def{
	{"dm", "msg", "/dm @handle [message]", "Open a direct message with a person or AI agent", true},
	{"sync", "jam", "/sync [title]", "Start or join a live audio/video Sync in this channel", false},
	{"leave", "", "/leave", "Leave your current Sync", false},
	{"open", "join", "/open #channel", "Jump to another channel", true},
	{"channel", "", "/channel <name> [private]", "Create a new public or private channel", true},
	{"topic", "", "/topic <text>", "Set or clear the current channel's topic", true},
	{"rename", "", "/rename <new-name>", "Rename the current channel", true},
	{"archive", "", "/archive", "Archive the current channel", false},
	{"mute", "", "/mute", "Mute notifications for the current channel", false},
	{"unmute", "", "/unmute", "Unmute notifications for the current channel", false},
	{"status", "", "/status [emoji] [text]", "Set your status (or /status clear)", false},
	{"dnd", "", "/dnd <minutes|off>", "Pause notifications (e.g. /dnd 30 or /dnd off)", true},
	{"remind", "reminder", "/remind <15m|2h|1d> <text>", "Set a reminder delivered into this channel", true},
	{"who", "", "/who", "List workspace people and AI agents", false},
	{"search", "", "/search <query>", "Search messages and Sync transcripts", true},
	{"agent", "", "/agent <handle> [display name]", "Spawn a new AI agent in this workspace", false},
	{"shrug", "", "/shrug [text]", "Append ¯\\_(ツ)_/¯ to your message", false},
	{"me", "", "/me <action>", "Send an italicized status action", true},
	{"help", "", "/help", "Show available slash commands", false},
}

Parsed_Slash :: struct {
	command: string,
	args:    string,
}

parse_slash_command :: proc(input: string, allocator := context.temp_allocator) -> (parsed: Parsed_Slash, ok: bool) {
	trimmed := strings.trim_space(input)
	if len(trimmed) < 2 || trimmed[0] != '/' {
		return {}, false
	}
	rest := trimmed[1:]
	sp := strings.index_any(rest, " \t\n\r")
	cmd_raw := rest if sp < 0 else rest[:sp]
	if cmd_raw == "" {
		return {}, false
	}
	args_raw := "" if sp < 0 else strings.trim_space(rest[sp + 1:])
	return Parsed_Slash{
		command = strings.to_lower(cmd_raw, allocator),
		args    = strings.clone(args_raw, allocator),
	}, true
}

match_slash_autocomplete :: proc(draft: string, allocator := context.temp_allocator) -> []Slash_Command_Def {
	if len(draft) == 0 || draft[0] != '/' {
		return nil
	}
	if strings.index_any(draft, " \t\n\r") >= 0 {
		return nil
	}
	q := strings.to_lower(draft[1:], context.temp_allocator)
	out := make([dynamic]Slash_Command_Def, 0, len(SLASH_COMMANDS), allocator)
	for cmd in SLASH_COMMANDS {
		if q == "" || strings.has_prefix(cmd.name, q) || (cmd.alias != "" && strings.has_prefix(cmd.alias, q)) {
			append(&out, cmd)
		}
	}
	return out[:]
}

// Parses compact durations like "30s", "15m", "2h", "1d" (or plain integer minutes) into seconds.
parse_duration_secs :: proc(token: string) -> (secs: i64, ok: bool) {
	t := strings.trim_space(token)
	if len(t) == 0 {
		return 0, false
	}
	unit := t[len(t) - 1]
	num_str := t
	mult: i64 = 60
	switch unit {
	case 's', 'S':
		mult = 1
		num_str = t[:len(t) - 1]
	case 'm', 'M':
		mult = 60
		num_str = t[:len(t) - 1]
	case 'h', 'H':
		mult = 3600
		num_str = t[:len(t) - 1]
	case 'd', 'D':
		mult = 86400
		num_str = t[:len(t) - 1]
	case '0' ..= '9':
		mult = 60
	case:
		return 0, false
	}
	if len(num_str) == 0 {
		return 0, false
	}
	val: i64 = 0
	for i := 0; i < len(num_str); i += 1 {
		c := num_str[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		val = val * 10 + i64(c - '0')
		if val > 365 * 24 * 3600 {
			return 0, false
		}
	}
	if val <= 0 {
		return 0, false
	}
	return val * mult, true
}

// Sanitizes a channel name: strips leading '#', lowercases ASCII, and replaces
// non-[a-z0-9-_] bytes with '-'.
sanitize_channel_name :: proc(raw: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(raw)
	trimmed = strings.trim_left(trimmed, "#")
	trimmed = strings.trim_space(trimmed)
	if len(trimmed) == 0 {
		return ""
	}
	b := strings.builder_make(0, len(trimmed), allocator)
	for i := 0; i < len(trimmed); i += 1 {
		c := trimmed[i]
		if c >= 'A' && c <= 'Z' {
			c = c + ('a' - 'A')
		}
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_' {
			strings.write_byte(&b, c)
		} else {
			strings.write_byte(&b, '-')
		}
	}
	return strings.to_string(b)
}

// Parses `/channel <name> [private]` arguments into a sanitized name and channel kind.
parse_channel_args :: proc(args: string, allocator := context.temp_allocator) -> (name: string, kind: string, ok: bool) {
	tokens := strings.fields(args, context.temp_allocator)
	if len(tokens) == 0 {
		return "", "", false
	}
	kind = "public"
	end := len(tokens)
	if end > 1 {
		last := strings.to_lower(tokens[end - 1], context.temp_allocator)
		if last == "private" || last == "--private" {
			kind = "private"
			end -= 1
		}
	}
	joined := strings.join(tokens[:end], "-", context.temp_allocator)
	clean := sanitize_channel_name(joined, allocator)
	if clean == "" {
		return "", "", false
	}
	return clean, kind, true
}

// Parses `/topic <text>` or `/topic clear`. Returns empty topic with ok=true for `clear`.
parse_topic_args :: proc(args: string, allocator := context.temp_allocator) -> (topic: string, ok: bool) {
	trimmed := strings.trim_space(args)
	if len(trimmed) == 0 {
		return "", false
	}
	if strings.to_lower(trimmed, context.temp_allocator) == "clear" {
		return "", true
	}
	return strings.clone(trimmed, allocator), true
}

// Parses `/rename <new-name>` into a sanitized channel name.
parse_rename_args :: proc(args: string, allocator := context.temp_allocator) -> (name: string, ok: bool) {
	clean := sanitize_channel_name(args, allocator)
	if clean == "" {
		return "", false
	}
	return clean, true
}

// Parses `/open #channel` (or `/join channel`) into a lowercased channel name without leading '#'.
parse_open_channel_args :: proc(args: string, allocator := context.temp_allocator) -> (name: string, ok: bool) {
	trimmed := strings.trim_space(args)
	trimmed = strings.trim_left(trimmed, "#")
	trimmed = strings.trim_space(trimmed)
	if len(trimmed) == 0 {
		return "", false
	}
	return strings.to_lower(trimmed, allocator), true
}

// Parses `/remind <15m|2h|1d> <text>` (also accepting optional leading "me" / "in").
parse_remind_args :: proc(args: string, allocator := context.temp_allocator) -> (secs: i64, text: string, ok: bool) {
	rest := strings.trim_space(args)
	if len(rest) == 0 {
		return 0, "", false
	}
	strip_word_prefix :: proc(s, word: string) -> string {
		if len(s) <= len(word) {
			return s
		}
		if strings.to_lower(s[:len(word)], context.temp_allocator) == word {
			next := s[len(word)]
			if next == ' ' || next == '\t' || next == '\n' || next == '\r' {
				return strings.trim_space(s[len(word) + 1:])
			}
		}
		return s
	}
	rest = strip_word_prefix(rest, "me")
	rest = strip_word_prefix(rest, "in")

	sp := strings.index_any(rest, " \t\n\r")
	if sp < 0 {
		return 0, "", false
	}
	dur_tok := rest[:sp]
	rem_text := strings.trim_space(rest[sp + 1:])
	if len(rem_text) == 0 {
		return 0, "", false
	}
	s, dok := parse_duration_secs(dur_tok)
	if !dok {
		return 0, "", false
	}
	return s, strings.clone(rem_text, allocator), true
}

// Parses `/agent <handle> [display name]`. Defaults display_name to handle when omitted.
parse_agent_args :: proc(args: string, allocator := context.temp_allocator) -> (handle: string, display_name: string, ok: bool) {
	rest := strings.trim_space(args)
	if len(rest) == 0 {
		return "", "", false
	}
	sp := strings.index_any(rest, " \t\n\r")
	raw_handle := rest if sp < 0 else rest[:sp]
	disp_raw := "" if sp < 0 else strings.trim_space(rest[sp + 1:])

	trimmed_h := strings.trim_left(raw_handle, "@")
	if len(trimmed_h) == 0 {
		return "", "", false
	}
	hb := strings.builder_make(0, len(trimmed_h), allocator)
	for i := 0; i < len(trimmed_h); i += 1 {
		c := trimmed_h[i]
		if c >= 'A' && c <= 'Z' {
			c = c + ('a' - 'A')
		}
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' {
			strings.write_byte(&hb, c)
		} else {
			strings.write_byte(&hb, '-')
		}
	}
	clean_h := strings.to_string(hb)
	if clean_h == "" {
		return "", "", false
	}
	disp := strings.clone(disp_raw if disp_raw != "" else clean_h, allocator)
	return clean_h, disp, true
}

// Formats a duration in seconds as a compact label (e.g. "15m", "2h", "1d", "45s").
format_duration_short :: proc(secs: i64, allocator := context.temp_allocator) -> string {
	if secs > 0 && secs % 86400 == 0 {
		return fmt.aprintf("%dd", secs / 86400, allocator = allocator)
	}
	if secs > 0 && secs % 3600 == 0 {
		return fmt.aprintf("%dh", secs / 3600, allocator = allocator)
	}
	if secs > 0 && secs % 60 == 0 {
		return fmt.aprintf("%dm", secs / 60, allocator = allocator)
	}
	return fmt.aprintf("%ds", secs, allocator = allocator)
}

// Formats a concise workspace roster summary for `/who`.
format_who_summary :: proc(
	actors: []protocol.Actor,
	online_ids: map[string]bool,
	max_handles := 8,
	allocator := context.temp_allocator,
) -> string {
	humans := 0
	agents := 0
	online_count := 0
	online_handles := make([dynamic]string, 0, len(actors), context.temp_allocator)
	offline_handles := make([dynamic]string, 0, len(actors), context.temp_allocator)

	for a in actors {
		if a.status == "revoked" {
			continue
		}
		is_agent := a.kind == "agent"
		if is_agent {
			agents += 1
		} else {
			humans += 1
		}
		suffix := "[AI]" if is_agent else ""
		if online_ids[a.id] {
			online_count += 1
			append(&online_handles, fmt.tprintf("●@%s%s", a.handle, suffix))
		} else {
			append(&offline_handles, fmt.tprintf("@%s%s", a.handle, suffix))
		}
	}

	total := humans + agents
	if total == 0 {
		return strings.clone("No workspace members loaded", allocator)
	}

	b := strings.builder_make(0, 192, allocator)
	people_lbl := "person" if humans == 1 else "people"
	agent_lbl := "agent" if agents == 1 else "agents"
	fmt.sbprintf(&b, "Online %d/%d (%d %s, %d %s): ", online_count, total, humans, people_lbl, agents, agent_lbl)

	shown := 0
	for h in online_handles {
		if shown >= max_handles {
			break
		}
		if shown > 0 {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, h)
		shown += 1
	}
	for h in offline_handles {
		if shown >= max_handles {
			break
		}
		if shown > 0 {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, h)
		shown += 1
	}
	if remaining := total - shown; remaining > 0 {
		fmt.sbprintf(&b, " +%d more", remaining)
	}
	return strings.to_string(b)
}
