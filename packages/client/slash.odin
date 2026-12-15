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
