package client

import "core:strings"

Slash_Command_Def :: struct {
	name:          string,
	alias:         string,
	usage:         string,
	description:   string,
	requires_args: bool,
}

SLASH_COMMANDS := [?]Slash_Command_Def{
	{"dm", "msg", "/dm @handle [message]", "Open a direct message with a person or AI agent", true},
	{"jam", "", "/jam [title]", "Start or join a live audio/video Jam in this channel", false},
	{"leave", "", "/leave", "Leave your current Jam", false},
	{"open", "join", "/open #channel", "Jump to another channel", true},
	{"channel", "", "/channel <name> [private]", "Create a new public or private channel", true},
	{"topic", "", "/topic <text>", "Set or clear the current channel's topic", true},
	{"rename", "", "/rename <new-name>", "Rename the current channel", true},
	{"archive", "", "/archive", "Archive the current channel", false},
	{"mute", "", "/mute", "Mute notifications for the current channel", false},
	{"unmute", "", "/unmute", "Unmute notifications for the current channel", false},
	{"status", "", "/status [emoji] [text]", "Set your status (or /status clear)", false},
	{"dnd", "", "/dnd <minutes|off>", "Pause notifications (e.g. /dnd 30 or /dnd off)", true},
	{"remind", "", "/remind <15m|2h|1d> <text>", "Set a reminder delivered into this channel", true},
	{"who", "", "/who", "List workspace people and AI agents", false},
	{"search", "", "/search <query>", "Search messages and Jam transcripts", true},
	{"agent", "", "/agent", "Spawn a new AI agent in this workspace", false},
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
