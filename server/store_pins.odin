package server

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:pq"
import "awen:protocol"

@(private)
pin_key :: proc(channel_id, message_id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s:%s", channel_id, message_id, allocator = allocator)
}

@(private)
hydrate_pinned_item_locked :: proc(
	s: ^Store,
	pin: protocol.Channel_Pin,
	msg: protocol.Message,
	s3_cfg: protocol.S3_Config,
	allocator := context.temp_allocator,
) -> protocol.Pinned_Item {
	hydrated := msg
	hydrated.attachments = resolve_message_attachments_locked(s, msg.id, s3_cfg, allocator)
	hydrated.reactions = resolve_message_reactions_locked(s, msg.id, allocator)
	hydrated.unfurls = resolve_message_unfurls_locked(s, msg.id, allocator)
	if hydrated.reply_count > 0 {
		hydrated.thread_participant_ids = resolve_thread_participants_locked(s, msg.id, 4, allocator)
	}
	return protocol.Pinned_Item{
		workspace_id = pin.workspace_id,
		channel_id   = pin.channel_id,
		message_id   = pin.message_id,
		pinned_by    = pin.pinned_by,
		pinned_at    = pin.pinned_at,
		message      = hydrated,
	}
}

store_list_pins :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	s3_cfg := protocol.S3_Config{},
	allocator := context.temp_allocator,
) -> (
	pins: []protocol.Pinned_Item,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, actor, ch) {
		return nil, "channel not found"
	}

	out := make([dynamic]protocol.Pinned_Item, allocator)
	for _, pin in s.pins {
		if pin.channel_id != channel_id || pin.workspace_id != ch.workspace_id {
			continue
		}
		msg, mok := s.messages[pin.message_id]
		if !mok || msg.channel_id != channel_id || msg.deleted_at != 0 {
			continue
		}
		append(&out, hydrate_pinned_item_locked(s, pin, msg, s3_cfg, allocator))
	}

	slice.sort_by(out[:], proc(a, b: protocol.Pinned_Item) -> bool {
		if a.pinned_at != b.pinned_at {
			return a.pinned_at > b.pinned_at
		}
		return a.message.seq > b.message.seq
	})
	return out[:], ""
}

store_pin_message :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	message_id: string,
	s3_cfg := protocol.S3_Config{},
	allocator := context.temp_allocator,
) -> (
	item: protocol.Pinned_Item,
	evt: protocol.Event,
	already_pinned: bool,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, actor, ch) {
		return {}, {}, false, "channel not found"
	}
	msg, mok := s.messages[message_id]
	if !mok || msg.channel_id != channel_id || msg.workspace_id != ch.workspace_id || msg.deleted_at != 0 {
		return {}, {}, false, "message not found"
	}

	lookup_key := pin_key(channel_id, message_id)
	if existing, exists := s.pins[lookup_key]; exists {
		return hydrate_pinned_item_locked(s, existing, msg, s3_cfg, allocator), {}, true, ""
	}

	now := protocol.now_unix()
	pin := protocol.Channel_Pin{
		workspace_id = strings.clone(ch.workspace_id),
		channel_id   = strings.clone(ch.id),
		message_id   = strings.clone(msg.id),
		pinned_by    = strings.clone(actor.id),
		pinned_at    = now,
	}
	owned_key := pin_key(ch.id, msg.id, context.allocator)
	s.pins[owned_key] = pin

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO channel_pins (workspace_id, channel_id, message_id, pinned_by, pinned_at) VALUES ($1, $2, $3, $4, $5) ON CONFLICT (channel_id, message_id) DO NOTHING",
			{pin.workspace_id, pin.channel_id, pin.message_id, pin.pinned_by, fmt.tprintf("%d", pin.pinned_at)},
		)
	}

	item = hydrate_pinned_item_locked(s, pin, msg, s3_cfg, allocator)
	evt = append_event_locked(s, ch.workspace_id, ch.id, actor.id, "channel.pin_added", item)
	return item, evt, false, ""
}

store_unpin_message :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	message_id: string,
) -> (
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, actor, ch) {
		return {}, "channel not found"
	}

	lookup_key := pin_key(channel_id, message_id)
	pin, exists := s.pins[lookup_key]
	if !exists {
		return {}, "pin not found"
	}
	delete_key(&s.pins, lookup_key)

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"DELETE FROM channel_pins WHERE channel_id = $1 AND message_id = $2",
			{channel_id, message_id},
		)
	}

	evt = append_event_locked(s, ch.workspace_id, ch.id, actor.id, "channel.pin_removed", pin)
	return evt, ""
}

@(private)
member_role_rank :: proc(role: string) -> int {
	switch role {
	case "owner":
		return 0
	case "admin":
		return 1
	case "member":
		return 2
	case "guest":
		return 3
	}
	return 4
}

store_list_channel_members :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	allocator := context.temp_allocator,
) -> (
	members: []protocol.Channel_Member_Info,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, actor, ch) {
		return nil, "channel not found"
	}

	out := make([dynamic]protocol.Channel_Member_Info, allocator)
	if ch.kind == "public" {
		for _, a in s.actors {
			if a.workspace_id != ch.workspace_id || a.status != "active" {
				continue
			}
			role := "member"
			joined_at := a.created_at
			mk := member_key(ch.id, a.id)
			if cm, has_cm := s.members[mk]; has_cm {
				role = cm.role
				joined_at = cm.joined_at
			}
			append(
				&out,
				protocol.Channel_Member_Info{
					actor     = hydrate_actor_locked(s, a, allocator),
					role      = role,
					joined_at = joined_at,
				},
			)
		}
	} else {
		for _, cm in s.members {
			if cm.channel_id != ch.id {
				continue
			}
			a, aok := s.actors[cm.actor_id]
			if !aok || a.status != "active" {
				continue
			}
			append(
				&out,
				protocol.Channel_Member_Info{
					actor     = hydrate_actor_locked(s, a, allocator),
					role      = cm.role,
					joined_at = cm.joined_at,
				},
			)
		}
	}

	slice.sort_by(out[:], proc(a, b: protocol.Channel_Member_Info) -> bool {
		ra := member_role_rank(a.role)
		rb := member_role_rank(b.role)
		if ra != rb {
			return ra < rb
		}
		if a.actor.kind != b.actor.kind {
			return a.actor.kind == "human"
		}
		return strings.to_lower(a.actor.display_name, context.temp_allocator) < strings.to_lower(b.actor.display_name, context.temp_allocator)
	})

	return out[:], ""
}

store_remove_member :: proc(
	s: ^Store,
	requester: protocol.Actor,
	channel_id: string,
	target_actor_id: string,
) -> (
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, requester, ch) {
		return {}, "channel not found"
	}
	if ch.kind == "dm" || ch.kind == "group_dm" {
		return {}, "cannot remove members from a direct message"
	}
	if ch.kind == "public" {
		return {}, "cannot remove members from a public channel"
	}

	mk := member_key(ch.id, target_actor_id)
	_, exists := s.members[mk]
	if !exists {
		return {}, "member not found"
	}

	if requester.id != target_actor_id && requester.kind != "human" {
		req_cm, req_ok := s.members[member_key(ch.id, requester.id)]
		if !req_ok || (req_cm.role != "owner" && req_cm.role != "admin") {
			return {}, "forbidden: cannot remove another member"
		}
	}

	delete_key(&s.members, mk)

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"DELETE FROM channel_members WHERE channel_id = $1 AND actor_id = $2",
			{ch.id, target_actor_id},
		)
	}

	Payload :: struct {
		channel_id: string `json:"channel_id"`,
		actor_id:   string `json:"actor_id"`,
	}
	evt = append_event_locked(
		s,
		ch.workspace_id,
		ch.id,
		requester.id,
		"channel.member_removed",
		Payload{channel_id = ch.id, actor_id = target_actor_id},
	)
	return evt, ""
}

store_list_channel_files :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	s3_cfg := protocol.S3_Config{},
	allocator := context.temp_allocator,
) -> (
	files: []protocol.Attachment,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, actor, ch) {
		return nil, "channel not found"
	}

	out := make([dynamic]protocol.Attachment, allocator)
	for _, att in s.attachments {
		if att.channel_id != channel_id || att.workspace_id != ch.workspace_id {
			continue
		}
		if att.message_id != "" {
			if m, mok := s.messages[att.message_id]; mok && m.deleted_at != 0 {
				continue
			}
		}
		copy_att := att
		copy_att.download_url = protocol.presign_s3_url(s3_cfg, "GET", att.object_key, 3600, allocator = allocator)
		append(&out, copy_att)
	}

	slice.sort_by(out[:], proc(a, b: protocol.Attachment) -> bool {
		if a.created_at != b.created_at {
			return a.created_at > b.created_at
		}
		return a.id > b.id
	})
	return out[:], ""
}
