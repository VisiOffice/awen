package main

import "core:fmt"
import "core:strings"
import "core:sync"

import "awen:client"

@(private = "file")
slash_copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	copy(dst[:n], src[:n])
	return string(dst[:n])
}

// Dispatches all 19 slash commands locally or over REST via worker jobs.
// Returns true if the input was handled as a slash command; returns false
// for plain messages or unrecognized `/...` prefixes so the caller can send
// the text as a regular channel message.
dispatch_slash_command :: proc(app: ^Desktop_App, cid: string, text: string) -> bool {
	parsed, is_slash := client.parse_slash_command(text, context.temp_allocator)
	if !is_slash {
		return false
	}

	switch parsed.command {
	case "channel":
		name, kind, ok := client.parse_channel_args(parsed.args, context.temp_allocator)
		if !ok {
			set_status_banner(app, "Usage: /channel <name> [private]")
			return true
		}
		existing_id := ""
		existing_name := ""
		sync.mutex_lock(&app.client_state.mu)
		for ch in app.client_state.channels {
			if (ch.kind == "public" || ch.kind == "private") &&
			   strings.to_lower(ch.name, context.temp_allocator) == name {
				existing_id = strings.clone(ch.id, context.temp_allocator)
				existing_name = strings.clone(ch.name, context.temp_allocator)
				break
			}
		}
		sync.mutex_unlock(&app.client_state.mu)
		if existing_id != "" {
			enqueue_job(app, {kind = .Select_Channel, str1 = existing_id})
			set_status_banner(app, "Switched to existing channel #%s", existing_name)
		} else {
			enqueue_job(app, {kind = .Create_Channel, str1 = name, str2 = kind})
		}
		return true

	case "topic":
		if cid == "" {
			set_status_banner(app, "Select a channel before updating its topic")
			return true
		}
		topic, ok := client.parse_topic_args(parsed.args, context.temp_allocator)
		if !ok {
			set_status_banner(app, "Usage: /topic <text> (or /topic clear)")
			return true
		}
		enqueue_job(app, {kind = .Update_Channel_Topic, str1 = cid, str2 = topic})
		return true

	case "rename":
		if cid == "" {
			set_status_banner(app, "Select a channel before renaming it")
			return true
		}
		new_name, ok := client.parse_rename_args(parsed.args, context.temp_allocator)
		if !ok {
			set_status_banner(app, "Usage: /rename <new-name>")
			return true
		}
		enqueue_job(app, {kind = .Rename_Channel, str1 = cid, str2 = new_name})
		return true

	case "archive":
		if cid == "" {
			set_status_banner(app, "Select a channel before archiving it")
			return true
		}
		enqueue_job(app, {kind = .Archive_Channel, str1 = cid})
		return true

	case "open", "join":
		target, ok := client.parse_open_channel_args(parsed.args, context.temp_allocator)
		if !ok {
			set_status_banner(app, "Usage: /open #channel")
			return true
		}
		exact_id := ""
		prefix_id := ""
		sync.mutex_lock(&app.client_state.mu)
		for ch in app.client_state.channels {
			lower_name := strings.to_lower(ch.name, context.temp_allocator)
			if lower_name == target {
				exact_id = strings.clone(ch.id, context.temp_allocator)
				break
			}
			if prefix_id == "" && strings.has_prefix(lower_name, target) {
				prefix_id = strings.clone(ch.id, context.temp_allocator)
			}
		}
		sync.mutex_unlock(&app.client_state.mu)
		match_id := exact_id if exact_id != "" else prefix_id
		if match_id == "" {
			set_status_banner(app, "No channel matching #%s (use /channel %s to create it)", target, target)
		} else {
			enqueue_job(app, {kind = .Select_Channel, str1 = match_id})
		}
		return true

	case "remind", "reminder":
		if cid == "" {
			set_status_banner(app, "Select a channel to deliver the reminder into")
			return true
		}
		secs, rem_text, ok := client.parse_remind_args(parsed.args, context.temp_allocator)
		if !ok {
			set_status_banner(app, "Usage: /remind <15m|2h|1d> <text>")
			return true
		}
		enqueue_job(app, {kind = .Create_Reminder, str1 = cid, str2 = rem_text, num = secs})
		return true

	case "who":
		sync.mutex_lock(&app.client_state.mu)
		summary := client.format_who_summary(
			app.client_state.actors[:],
			app.client_state.online_actor_ids,
			max_handles = 8,
			allocator = context.temp_allocator,
		)
		sync.mutex_unlock(&app.client_state.mu)
		set_status_banner(app, "%s", summary)
		return true

	case "leave":
		enqueue_job(app, {kind = .Leave_Jam, str1 = cid})
		return true

	case "agent":
		sync.mutex_lock(&app.client_state.mu)
		is_non_human := app.client_state.has_me && app.client_state.me.kind != "human"
		sync.mutex_unlock(&app.client_state.mu)
		if is_non_human {
			set_status_banner(app, "Only human workspace members can spawn AI agents")
			return true
		}
		handle, display_name, ok := client.parse_agent_args(parsed.args, context.temp_allocator)
		if !ok {
			set_status_banner(app, "Usage: /agent <handle> [display name]")
			return true
		}
		open_admin_panel(app, .Agents)
		enqueue_job(app, {kind = .Create_Agent, str1 = handle, str2 = display_name})
		return true

	case "status":
		if strings.to_lower(parsed.args, context.temp_allocator) == "clear" || parsed.args == "" {
			enqueue_job(app, {kind = .Update_Status, str1 = "", str2 = ""})
		} else {
			enqueue_job(app, {kind = .Update_Status, str1 = parsed.args, str2 = ""})
		}
		return true

	case "dnd":
		if strings.to_lower(parsed.args, context.temp_allocator) == "off" || parsed.args == "0" {
			enqueue_job(app, {kind = .Set_DND, num = 0})
		} else if secs, ok := client.parse_duration_secs(parsed.args); ok {
			mins := max(secs / 60, 1)
			enqueue_job(app, {kind = .Set_DND, num = mins})
		} else {
			set_status_banner(app, "Usage: /dnd <minutes|30m|2h|off>")
		}
		return true

	case "mute":
		if cid != "" {
			enqueue_job(app, {kind = .Set_Notif_Level, str1 = cid, str2 = "muted"})
		}
		return true

	case "unmute":
		if cid != "" {
			enqueue_job(app, {kind = .Set_Notif_Level, str1 = cid, str2 = "all"})
		}
		return true

	case "search":
		app.right_panel = .Search
		app.search_text = slash_copy_into(app.search_buf[:], parsed.args)
		if parsed.args != "" {
			enqueue_job(app, {kind = .Run_Search, str1 = parsed.args})
		}
		return true

	case "dm", "msg":
		sp := strings.index_any(parsed.args, " \t")
		handle := parsed.args if sp < 0 else parsed.args[:sp]
		msg_body := "" if sp < 0 else strings.trim_space(parsed.args[sp + 1:])
		if handle != "" {
			enqueue_job(app, {kind = .Open_DM_By_Handle, str1 = handle, str2 = msg_body})
		} else {
			set_status_banner(app, "Usage: /dm @handle [message]")
		}
		return true

	case "sync", "jam":
		if cid != "" {
			enqueue_job(app, {kind = .Start_Jam, str1 = cid, str2 = parsed.args})
		}
		return true

	case "shrug":
		if cid != "" {
			out := parsed.args != "" ? fmt.tprintf("%s ¯\\_(ツ)_/¯", parsed.args) : "¯\\_(ツ)_/¯"
			enqueue_job(app, {kind = .Send_Message, str1 = cid, str2 = out})
		}
		return true

	case "me":
		if cid != "" && parsed.args != "" {
			enqueue_job(app, {kind = .Send_Message, str1 = cid, str2 = fmt.tprintf("_%s_", parsed.args)})
		} else if parsed.args == "" {
			set_status_banner(app, "Usage: /me <action>")
		}
		return true

	case "help":
		set_status_banner(
			app,
			"Commands: /channel /open /topic /rename /archive /dm /sync /leave /remind /who /agent /status /dnd /mute /unmute /search /shrug /me /help",
		)
		return true

	case:
		return false
	}
}
