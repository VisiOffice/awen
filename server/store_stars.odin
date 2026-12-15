package server

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:protocol"

@(private)
channel_star_key :: proc(actor_id, channel_id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s:%s", actor_id, channel_id, allocator = allocator)
}

@(private)
Starred_Entry :: struct {
	channel_id: string,
	created_at: i64,
}

// Lists all accessible starred channel IDs for the actor in their active workspace,
// ordered most recently starred first (tie-broken by channel_id ascending).
store_list_starred_channels :: proc(
	s: ^Store,
	actor: protocol.Actor,
	allocator := context.temp_allocator,
) -> []string {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	prefix := fmt.tprintf("%s:", actor.id)
	entries := make([dynamic]Starred_Entry, 0, 8, context.temp_allocator)
	for key, created_at in s.channel_stars {
		if !strings.has_prefix(key, prefix) {
			continue
		}
		channel_id := key[len(prefix):]
		ch, cok := s.channels[channel_id]
		if !cok || ch.workspace_id != actor.workspace_id || !can_access_channel_locked(s, actor, ch) {
			continue
		}
		append(&entries, Starred_Entry{channel_id = ch.id, created_at = created_at})
	}

	slice.sort_by(entries[:], proc(a, b: Starred_Entry) -> bool {
		if a.created_at != b.created_at {
			return a.created_at > b.created_at
		}
		return a.channel_id < b.channel_id
	})

	out := make([dynamic]string, 0, len(entries), allocator)
	for e in entries {
		append(&out, e.channel_id)
	}
	return out[:]
}

// Stars an accessible channel or DM for the actor.
store_star_channel :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
) -> (
	canonical_channel_id: string,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, cok := s.channels[channel_id]
	if !cok || ch.workspace_id != actor.workspace_id || !can_access_channel_locked(s, actor, ch) {
		return "", "channel not found"
	}

	now := protocol.now_unix()
	if s.pg != nil {
		if perr := pg_exec_checked(
			s.pg,
			"INSERT INTO channel_stars (actor_id, channel_id, created_at) VALUES ($1, $2, $3) ON CONFLICT (actor_id, channel_id) DO UPDATE SET created_at = EXCLUDED.created_at",
			{actor.id, ch.id, fmt.tprintf("%d", now)},
		); perr != "" {
			return "", perr
		}
	}

	sk_tmp := channel_star_key(actor.id, ch.id)
	if _, exists := s.channel_stars[sk_tmp]; exists {
		s.channel_stars[sk_tmp] = now
	} else {
		sk := channel_star_key(actor.id, ch.id, context.allocator)
		s.channel_stars[sk] = now
	}

	return ch.id, ""
}

// Removes a channel star for the actor (idempotent).
store_unstar_channel :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
) -> (
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if s.pg != nil {
		if perr := pg_exec_checked(
			s.pg,
			"DELETE FROM channel_stars WHERE actor_id = $1 AND channel_id = $2",
			{actor.id, channel_id},
		); perr != "" {
			return perr
		}
	}

	sk_tmp := channel_star_key(actor.id, channel_id)
	if _, exists := s.channel_stars[sk_tmp]; exists {
		delete_key(&s.channel_stars, sk_tmp)
	}
	return ""
}
