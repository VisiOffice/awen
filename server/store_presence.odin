package server

import "core:strings"
import "core:sync"

import "awen:protocol"

MAX_STATUS_CHARS :: 80

Actor_Status_Payload :: struct {
	actor_id:     string `json:"actor_id"`,
	status_text:  string `json:"status_text"`,
	status_emoji: string `json:"status_emoji"`,
}

@(private)
clamp_status_chars :: proc(s: string, max_chars: int) -> string {
	trimmed := strings.trim_space(s)
	count := 0
	for _, byte_idx in trimmed {
		if count == max_chars {
			return trimmed[:byte_idx]
		}
		count += 1
	}
	return trimmed
}

store_update_actor_status :: proc(
	s: ^Store,
	actor: protocol.Actor,
	status_text: string,
	status_emoji: string,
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

	clean_text := clamp_status_chars(status_text, MAX_STATUS_CHARS)
	clean_emoji := clamp_status_chars(status_emoji, MAX_STATUS_CHARS)

	if s.pg != nil {
		if perr := pg_exec_checked(
			s.pg,
			"UPDATE actors SET status_text = $1, status_emoji = $2 WHERE id = $3",
			{clean_text, clean_emoji, existing.id},
		); perr != "" {
			return {}, {}, perr
		}
	}

	existing.status_text = strings.clone(clean_text)
	existing.status_emoji = strings.clone(clean_emoji)
	s.actors[actor.id] = existing

	evt = append_event_locked(
		s,
		existing.workspace_id,
		"",
		existing.id,
		"actor.status_updated",
		Actor_Status_Payload{
			actor_id     = existing.id,
			status_text  = existing.status_text,
			status_emoji = existing.status_emoji,
		},
	)

	return hydrate_actor_locked(s, existing), evt, ""
}
