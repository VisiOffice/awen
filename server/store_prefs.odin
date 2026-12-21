package server

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:protocol"

Notif_Pref_Record :: struct {
	actor_id:   string,
	channel_id: string,
	level:      string, // "all" | "mentions" | "muted"
	updated_at: i64,
}

Actor_Dnd_Payload :: struct {
	actor_id:  string `json:"actor_id"`,
	dnd_until: i64    `json:"dnd_until"`,
}

@(private)
notif_pref_key :: proc(actor_id, channel_id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s:%s", actor_id, channel_id, allocator = allocator)
}

@(private)
is_valid_notif_level :: proc(level: string) -> bool {
	return level == "all" || level == "mentions" || level == "muted"
}

@(private)
channel_notif_level_locked :: proc(s: ^Store, actor_id, channel_id: string) -> string {
	pk := notif_pref_key(actor_id, channel_id)
	if pref, ok := s.notif_prefs[pk]; ok && is_valid_notif_level(pref.level) {
		return pref.level
	}
	return "all"
}

@(private)
message_mentions_actor_or_broadcast :: proc(body: string, handle: string) -> bool {
	if body == "" {
		return false
	}
	lower_body := strings.to_lower(body, context.temp_allocator)
	lower_handle := strings.to_lower(strings.trim_space(handle), context.temp_allocator)
	return(
		body_mentions_token(lower_body, lower_handle) ||
		body_mentions_token(lower_body, "here") ||
		body_mentions_token(lower_body, "channel")
	)
}

// Returns the actor's current DND timestamp and per-channel notification preferences.
store_get_notification_prefs :: proc(
	s: ^Store,
	actor: protocol.Actor,
	allocator := context.temp_allocator,
) -> (
	dnd_until: i64,
	channels: []protocol.Channel_Notif_Pref,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if existing, ok := s.actors[actor.id]; ok {
		dnd_until = existing.dnd_until
	}

	out := make([dynamic]protocol.Channel_Notif_Pref, 0, 8, allocator)
	for _, rec in s.notif_prefs {
		if rec.actor_id != actor.id {
			continue
		}
		ch, cok := s.channels[rec.channel_id]
		if !cok || ch.workspace_id != actor.workspace_id || !can_access_channel_locked(s, actor, ch) {
			continue
		}
		append(
			&out,
			protocol.Channel_Notif_Pref{
				channel_id = rec.channel_id,
				level      = rec.level,
				updated_at = rec.updated_at,
			},
		)
	}

	slice.sort_by(out[:], proc(a, b: protocol.Channel_Notif_Pref) -> bool {
		return a.channel_id < b.channel_id
	})
	return dnd_until, out[:]
}

// Updates an actor's Do Not Disturb expiry timestamp (0 clears DND) and appends actor.dnd_updated.
store_set_actor_dnd :: proc(
	s: ^Store,
	actor: protocol.Actor,
	dnd_until: i64,
) -> (
	updated: protocol.Actor,
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	existing, ok := s.actors[actor.id]
	if !ok || existing.status != "active" {
		return {}, {}, "actor not found"
	}

	val := dnd_until if dnd_until > 0 else 0

	if s.pg != nil {
		if perr := pg_exec_checked(
			s.pg,
			"UPDATE actors SET dnd_until = $1 WHERE id = $2",
			{fmt.tprintf("%d", val), existing.id},
		); perr != "" {
			return {}, {}, perr
		}
	}

	existing.dnd_until = val
	s.actors[actor.id] = existing

	evt = append_event_locked(
		s,
		existing.workspace_id,
		"",
		existing.id,
		"actor.dnd_updated",
		Actor_Dnd_Payload{
			actor_id  = existing.id,
			dnd_until = existing.dnd_until,
		},
	)
	return hydrate_actor_locked(s, existing), evt, ""
}

// Persists an actor's notification level ("all" | "mentions" | "muted") for a channel.
store_set_channel_notification_pref :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	level: string,
) -> (
	pref: protocol.Channel_Notif_Pref,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	clean_level := strings.to_lower(strings.trim_space(level), context.temp_allocator)
	if !is_valid_notif_level(clean_level) {
		return {}, "level must be 'all', 'mentions', or 'muted'"
	}

	ch, cok := s.channels[channel_id]
	if !cok || !can_access_channel_locked(s, actor, ch) {
		return {}, "channel not found"
	}

	now := protocol.now_unix()
	if s.pg != nil {
		if perr := pg_exec_checked(
			s.pg,
			"INSERT INTO channel_notification_prefs (actor_id, channel_id, level, updated_at) VALUES ($1, $2, $3, $4) ON CONFLICT (actor_id, channel_id) DO UPDATE SET level = EXCLUDED.level, updated_at = EXCLUDED.updated_at",
			{actor.id, ch.id, clean_level, fmt.tprintf("%d", now)},
		); perr != "" {
			return {}, perr
		}
	}

	pk_tmp := notif_pref_key(actor.id, ch.id)
	if existing, exists := s.notif_prefs[pk_tmp]; exists {
		existing.level = strings.clone(clean_level)
		existing.updated_at = now
		s.notif_prefs[pk_tmp] = existing
		pref = protocol.Channel_Notif_Pref{
			channel_id = existing.channel_id,
			level      = existing.level,
			updated_at = existing.updated_at,
		}
	} else {
		pk := notif_pref_key(actor.id, ch.id, context.allocator)
		rec := Notif_Pref_Record{
			actor_id   = strings.clone(actor.id),
			channel_id = strings.clone(ch.id),
			level      = strings.clone(clean_level),
			updated_at = now,
		}
		s.notif_prefs[pk] = rec
		pref = protocol.Channel_Notif_Pref{
			channel_id = rec.channel_id,
			level      = rec.level,
			updated_at = rec.updated_at,
		}
	}

	return pref, ""
}
