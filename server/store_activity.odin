package server

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:protocol"

Bookmark_Record :: struct {
	workspace_id: string,
	actor_id:     string,
	message_id:   string,
	channel_id:   string,
	created_at:   i64,
}

@(private)
bookmark_key :: proc(actor_id, message_id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s:%s", actor_id, message_id, allocator = allocator)
}

@(private)
is_mention_char_before :: proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '.'
}

@(private)
is_mention_char_after :: proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
}

@(private)
body_mentions_token :: proc(lower_body: string, lower_token: string) -> bool {
	if lower_token == "" || len(lower_body) < len(lower_token) + 1 {
		return false
	}
	needle := fmt.tprintf("@%s", lower_token)
	offset := 0
	for offset < len(lower_body) {
		idx := strings.index(lower_body[offset:], needle)
		if idx < 0 {
			return false
		}
		abs_pos := offset + idx
		end_pos := abs_pos + len(needle)
		before_ok := abs_pos == 0 || !is_mention_char_before(lower_body[abs_pos - 1])
		after_ok := end_pos == len(lower_body) || !is_mention_char_after(lower_body[end_pos])
		if before_ok && after_ok {
			return true
		}
		offset = abs_pos + 1
	}
	return false
}

// Lists activity items (mentions & reactions by others) in a workspace for the actor, sorted newest first.
store_list_activity :: proc(
	s: ^Store,
	actor: protocol.Actor,
	workspace_id: string,
	limit := 50,
	s3_cfg := protocol.S3_Config{},
	allocator := context.temp_allocator,
) -> []protocol.Activity_Item {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	out := make([dynamic]protocol.Activity_Item, allocator)
	if actor.workspace_id != workspace_id {
		return out[:]
	}

	lower_handle := strings.to_lower(strings.trim_space(actor.handle), context.temp_allocator)

	// 1. Mentions (@<actor.handle>, @channel, @here) authored by someone else in accessible channels.
	for mid in s.message_order {
		m := s.messages[mid]
		if m.workspace_id != workspace_id || m.deleted_at != 0 || m.author_id == actor.id {
			continue
		}
		ch, cok := s.channels[m.channel_id]
		if !cok || !can_access_channel_locked(s, actor, ch) {
			continue
		}
		lower_body := strings.to_lower(m.body, context.temp_allocator)
		mentioned :=
			body_mentions_token(lower_body, lower_handle) ||
			body_mentions_token(lower_body, "channel") ||
			body_mentions_token(lower_body, "here")
		if !mentioned {
			continue
		}
		hydrated := hydrate_message_locked(s, m, s3_cfg, allocator)
		append(
			&out,
			protocol.Activity_Item{
				id           = fmt.aprintf("mention:%s", m.id, allocator = allocator),
				kind         = "mention",
				channel_id   = ch.id,
				channel_name = ch.name,
				channel_kind = ch.kind,
				actor_id     = m.author_id,
				message      = hydrated,
				created_at   = m.created_at,
			},
		)
	}

	// 2. Reactions added by someone else on messages authored by actor.
	for _, rx in s.reactions {
		if rx.actor_id == actor.id {
			continue
		}
		m, mok := s.messages[rx.message_id]
		if !mok || m.workspace_id != workspace_id || m.deleted_at != 0 || m.author_id != actor.id {
			continue
		}
		ch, cok := s.channels[m.channel_id]
		if !cok || !can_access_channel_locked(s, actor, ch) {
			continue
		}
		hydrated := hydrate_message_locked(s, m, s3_cfg, allocator)
		append(
			&out,
			protocol.Activity_Item{
				id           = fmt.aprintf("reaction:%s:%s:%s", rx.message_id, rx.actor_id, rx.emoji, allocator = allocator),
				kind         = "reaction",
				channel_id   = ch.id,
				channel_name = ch.name,
				channel_kind = ch.kind,
				actor_id     = rx.actor_id,
				emoji        = rx.emoji,
				message      = hydrated,
				created_at   = rx.created_at,
			},
		)
	}

	slice.sort_by(out[:], proc(a, b: protocol.Activity_Item) -> bool {
		if a.created_at != b.created_at {
			return a.created_at > b.created_at
		}
		if a.message.seq != b.message.seq {
			return a.message.seq > b.message.seq
		}
		return a.id > b.id
	})

	max_items := limit if (limit > 0 && limit <= 200) else 50
	if len(out) > max_items {
		return out[:max_items]
	}
	return out[:]
}

// Lists saved "Later" bookmarks for the actor, sorted newest saved first.
store_list_bookmarks :: proc(
	s: ^Store,
	actor: protocol.Actor,
	s3_cfg := protocol.S3_Config{},
	allocator := context.temp_allocator,
) -> []protocol.Bookmark_Item {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	out := make([dynamic]protocol.Bookmark_Item, allocator)
	for _, bm in s.bookmarks {
		if bm.actor_id != actor.id || bm.workspace_id != actor.workspace_id {
			continue
		}
		m, mok := s.messages[bm.message_id]
		if !mok || m.deleted_at != 0 {
			continue
		}
		ch, cok := s.channels[m.channel_id]
		if !cok || !can_access_channel_locked(s, actor, ch) {
			continue
		}
		hydrated := hydrate_message_locked(s, m, s3_cfg, allocator)
		append(
			&out,
			protocol.Bookmark_Item{
				message_id   = bm.message_id,
				channel_id   = ch.id,
				channel_name = ch.name,
				channel_kind = ch.kind,
				created_at   = bm.created_at,
				message      = hydrated,
			},
		)
	}

	slice.sort_by(out[:], proc(a, b: protocol.Bookmark_Item) -> bool {
		if a.created_at != b.created_at {
			return a.created_at > b.created_at
		}
		return a.message.seq > b.message.seq
	})

	return out[:]
}

// Saves a message in an accessible channel as a bookmark for the actor.
store_add_bookmark :: proc(
	s: ^Store,
	actor: protocol.Actor,
	message_id: string,
	s3_cfg := protocol.S3_Config{},
	allocator := context.temp_allocator,
) -> (
	item: protocol.Bookmark_Item,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	m, mok := s.messages[message_id]
	if !mok || m.deleted_at != 0 {
		return {}, "message not found"
	}
	ch, cok := s.channels[m.channel_id]
	if !cok || !can_access_channel_locked(s, actor, ch) {
		return {}, "message not found"
	}

	now := protocol.now_unix()
	bk := bookmark_key(actor.id, m.id, context.allocator)
	rec := Bookmark_Record{
		workspace_id = strings.clone(m.workspace_id),
		actor_id     = strings.clone(actor.id),
		message_id   = strings.clone(m.id),
		channel_id   = strings.clone(m.channel_id),
		created_at   = now,
	}
	s.bookmarks[bk] = rec

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO bookmarks (workspace_id, actor_id, message_id, channel_id, created_at) VALUES ($1, $2, $3, $4, $5) ON CONFLICT (actor_id, message_id) DO UPDATE SET created_at = EXCLUDED.created_at",
			{rec.workspace_id, rec.actor_id, rec.message_id, rec.channel_id, fmt.tprintf("%d", rec.created_at)},
		)
	}

	hydrated := hydrate_message_locked(s, m, s3_cfg, allocator)
	item = protocol.Bookmark_Item{
		message_id   = m.id,
		channel_id   = ch.id,
		channel_name = ch.name,
		channel_kind = ch.kind,
		created_at   = now,
		message      = hydrated,
	}
	return item, ""
}

// Removes a saved bookmark for the actor.
store_remove_bookmark :: proc(
	s: ^Store,
	actor: protocol.Actor,
	message_id: string,
) -> bool {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	bk := bookmark_key(actor.id, message_id)
	if _, exists := s.bookmarks[bk]; !exists {
		return false
	}
	delete_key(&s.bookmarks, bk)

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"DELETE FROM bookmarks WHERE actor_id = $1 AND message_id = $2",
			{actor.id, message_id},
		)
	}
	return true
}
