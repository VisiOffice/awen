package server

import "core:encoding/json"
import "core:strings"
import "core:sync"

import "awen:protocol"

// Thread-scoped and channel-scoped typing indicators (issue #113).
// Enforces channel access on send AND channel membership on private/DM broadcasts.

@(private)
sanitize_typing_label :: proc(raw: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(raw)
	if trimmed == "" {
		return ""
	}
	b := strings.builder_make(0, len(trimmed), allocator)
	last_was_space := false
	for r in trimmed {
		if r < 0x20 || r == 0x7f {
			if !last_was_space {
				strings.write_byte(&b, ' ')
				last_was_space = true
			}
			continue
		}
		last_was_space = r == ' '
		strings.write_rune(&b, r)
	}
	return clamp_status_chars(strings.to_string(b), protocol.MAX_TYPING_LABEL_CHARS)
}

// Broadcasts an ephemeral `typing` frame over WebSocket.
// When `restrict_members` is true (private/DM channels), delivery is restricted to
// connected WebSocket sessions belonging to `member_actor_ids`.
hub_broadcast_typing :: proc(
	h: ^Hub,
	workspace_id: string,
	channel_id: string,
	actor_id: string,
	thread_root_id := "",
	label := "",
	member_actor_ids: []string = nil,
	restrict_members := false,
) {
	data, err := json.marshal(
		protocol.Typing_Ephemeral{
			op             = "ephemeral",
			type           = "typing",
			channel_id     = channel_id,
			thread_root_id = thread_root_id,
			actor_id       = actor_id,
			label          = label,
			ts             = protocol.now_unix(),
		},
		allocator = context.temp_allocator,
	)
	if err != nil {
		return
	}
	hub_send_channel_frame(h, workspace_id, channel_id, data, member_actor_ids, restrict_members)
}

// Validates channel access, optional thread_root_id, and agent-only label, then
// broadcasts the ephemeral typing frame respecting private/DM channel membership.
// Callable from both HTTP (`POST /v1/channels/:id/typing`) and WebSocket (`op: "typing"`).
server_send_typing :: proc(
	srv: ^Server,
	actor: protocol.Actor,
	channel_id: string,
	thread_root_id := "",
	label := "",
) -> (
	http_status: int,
	err_msg: string,
) {
	clean_ch := strings.trim_space(channel_id)
	if clean_ch == "" {
		return 400, "channel_id is required"
	}

	clean_root := strings.trim_space(thread_root_id)
	clean_label := ""
	if actor.kind == "agent" {
		clean_label = sanitize_typing_label(label, context.temp_allocator)
	}

	member_actor_ids: []string
	restrict_members := false
	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)

		ch, cok := srv.store.channels[clean_ch]
		if !cok || !can_access_channel_locked(&srv.store, actor, ch) {
			return 404, "channel not found"
		}

		if clean_root != "" {
			root, rok := srv.store.messages[clean_root]
			if !rok || root.channel_id != ch.id || root.deleted_at != 0 {
				return 400, "thread_root_id not found in channel"
			}
		}

		if ch.kind != "public" {
			restrict_members = true
			member_actor_ids = collect_channel_member_ids_locked(&srv.store, ch.id, context.temp_allocator)
		}
	}

	hub_broadcast_typing(
		&srv.hub,
		actor.workspace_id,
		clean_ch,
		actor.id,
		clean_root,
		clean_label,
		member_actor_ids,
		restrict_members,
	)
	return 200, ""
}
