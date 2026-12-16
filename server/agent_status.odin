package server

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:protocol"

// Ephemeral live status for AI agent actors (issue #55).
// Statuses are held strictly in memory (never persisted to Postgres) and expire automatically
// after DEFAULT_AGENT_STATUS_TTL_SECS unless refreshed or cleared via state="idle".
//
// Paused agents (profile.enabled == false) can't set a working status and are listed
// separately in workspace presence.

DEFAULT_AGENT_STATUS_TTL_SECS :: i64(60)
MAX_AGENT_STATUS_DETAIL_CHARS :: 200

Agent_Status_Entry :: struct {
	key:          string,
	workspace_id: string,
	status:       protocol.Agent_Status,
}

Agent_Status_Tracker :: struct {
	mu:        sync.Mutex,
	allocator: runtime.Allocator,
	ttl_secs:  i64,
	entries:   map[string]Agent_Status_Entry, // key: "<actor_id>:<channel_id>:<thread_root_id>"
}

agent_status_tracker_init :: proc(t: ^Agent_Status_Tracker, ttl_secs: i64 = DEFAULT_AGENT_STATUS_TTL_SECS) {
	t.allocator = context.allocator
	t.ttl_secs = ttl_secs if ttl_secs > 0 else DEFAULT_AGENT_STATUS_TTL_SECS
	t.entries = make(map[string]Agent_Status_Entry, 0, t.allocator)
}

@(private)
tracker_alloc :: proc(t: ^Agent_Status_Tracker) -> runtime.Allocator {
	return t.allocator if t.allocator.procedure != nil else context.allocator
}

@(private)
free_agent_status_fields :: proc(st: protocol.Agent_Status, alloc: runtime.Allocator) {
	delete(st.actor_id, alloc)
	delete(st.channel_id, alloc)
	delete(st.thread_root_id, alloc)
	delete(st.state, alloc)
	delete(st.detail, alloc)
}

@(private)
free_agent_status_entry :: proc(e: Agent_Status_Entry, alloc: runtime.Allocator) {
	delete(e.key, alloc)
	delete(e.workspace_id, alloc)
	free_agent_status_fields(e.status, alloc)
}

@(private)
clone_agent_status :: proc(st: protocol.Agent_Status, allocator := context.allocator) -> protocol.Agent_Status {
	return protocol.Agent_Status{
		actor_id       = strings.clone(st.actor_id, allocator),
		channel_id     = strings.clone(st.channel_id, allocator),
		thread_root_id = strings.clone(st.thread_root_id, allocator),
		state          = strings.clone(st.state, allocator),
		detail         = strings.clone(st.detail, allocator),
		updated_at     = st.updated_at,
		expires_at     = st.expires_at,
	}
}

agent_status_tracker_destroy :: proc(t: ^Agent_Status_Tracker) {
	sync.mutex_lock(&t.mu)
	defer sync.mutex_unlock(&t.mu)
	alloc := tracker_alloc(t)
	for _, entry in t.entries {
		free_agent_status_entry(entry, alloc)
	}
	delete(t.entries)
	t.entries = nil
}

is_valid_agent_status_state :: proc(state: string) -> bool {
	switch state {
	case "thinking", "searching", "replying", "working", "idle":
		return true
	}
	return false
}

@(private)
collect_channel_member_ids_locked :: proc(s: ^Store, channel_id: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 8, allocator)
	for _, m in s.members {
		if m.channel_id == channel_id {
			append(&out, strings.clone(m.actor_id, allocator))
		}
	}
	return out[:]
}

// Broadcasts an ephemeral `agent.status` frame over WebSocket.
// Mirrors `hub_broadcast_ephemeral` (typing indicators) and `hub_broadcast_presence`:
// sends top-level fields alongside a structured `payload` object.
// When `member_actor_ids` is non-empty (private/DM channels), delivery is additionally
// restricted to connected clients belonging to one of those channel members.
hub_broadcast_agent_status :: proc(
	h: ^Hub,
	workspace_id: string,
	status: protocol.Agent_Status,
	member_actor_ids: []string = nil,
	restrict_members := false,
) {
	Agent_Status_Ephemeral :: struct {
		op:             string                `json:"op"`,
		type:           string                `json:"type"`,
		channel_id:     string                `json:"channel_id"`,
		thread_root_id: string                `json:"thread_root_id,omitempty"`,
		actor_id:       string                `json:"actor_id"`,
		state:          string                `json:"state"`,
		detail:         string                `json:"detail,omitempty"`,
		payload:        protocol.Agent_Status `json:"payload"`,
		ts:             i64                   `json:"ts"`,
	}

	data, err := json.marshal(
		Agent_Status_Ephemeral{
			op             = "ephemeral",
			type           = "agent.status",
			channel_id     = status.channel_id,
			thread_root_id = status.thread_root_id,
			actor_id       = status.actor_id,
			state          = status.state,
			detail         = status.detail,
			payload        = status,
			ts             = status.updated_at,
		},
		allocator = context.temp_allocator,
	)
	if err != nil {
		return
	}
	frame := protocol.encode_ws_frame(.Text, data, nil, context.temp_allocator)

	sync.mutex_lock(&h.mu)
	targets := make([dynamic]^Ws_Client, context.temp_allocator)
	for _, c in h.clients {
		if c.closed || c.workspace_id != workspace_id {
			continue
		}
		if len(c.channels) > 0 && !(status.channel_id in c.channels) {
			continue
		}
		if restrict_members {
			allowed := false
			for mid in member_actor_ids {
				if c.actor_id == mid {
					allowed = true
					break
				}
			}
			if !allowed {
				continue
			}
		}
		sync.atomic_add(&c.refs, 1)
		append(&targets, c)
	}
	sync.mutex_unlock(&h.mu)

	for c in targets {
		sync.mutex_lock(&c.send_mu)
		if !c.closed {
			_ = protocol.send_all(c.sock, frame)
		}
		sync.mutex_unlock(&c.send_mu)
		ws_client_release(c)
	}
}

// Validates and updates an agent's ephemeral live status, then broadcasts an `agent.status`
// frame to channel subscribers/members. Callable from HTTP (`POST /v1/agents/me/status`),
// WebSocket (`op: "agent.status"`), and unit tests.
server_set_agent_status :: proc(
	srv: ^Server,
	actor: protocol.Actor,
	channel_id: string,
	thread_root_id: string,
	state: string,
	detail: string,
	now_override: i64 = 0,
) -> (
	status: protocol.Agent_Status,
	http_status: int,
	err_msg: string,
) {
	if actor.kind != "agent" {
		return {}, 403, "forbidden: only agent actors can set agent status"
	}

	clean_ch := strings.trim_space(channel_id)
	if clean_ch == "" {
		return {}, 400, "channel_id is required"
	}

	clean_state := strings.trim_space(state)
	if !is_valid_agent_status_state(clean_state) {
		return {}, 400, "invalid state: expected thinking, searching, replying, working, or idle"
	}

	clean_root := strings.trim_space(thread_root_id)
	clean_detail := "" if clean_state == "idle" else clamp_status_chars(detail, MAX_AGENT_STATUS_DETAIL_CHARS)

	// Validate actor status, channel existence, strict channel membership, and optional thread root.
	member_actor_ids: []string
	restrict_members := false
	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)

		existing, aok := srv.store.actors[actor.id]
		if !aok || existing.status != "active" || existing.kind != "agent" {
			return {}, 403, "forbidden: active agent actor required"
		}
		if clean_state != "idle" && !agent_is_enabled_locked(&srv.store, actor.id) {
			return {}, 409, "agent is paused"
		}

		ch, cok := srv.store.channels[clean_ch]
		if !cok || ch.workspace_id != actor.workspace_id {
			return {}, 404, "channel not found"
		}

		// Channel membership is the permission boundary for agents (#51).
		mk := member_key(ch.id, actor.id)
		if _, is_member := srv.store.members[mk]; !is_member {
			return {}, 403, "forbidden: agent is not a member of channel"
		}

		if clean_root != "" {
			root, rok := srv.store.messages[clean_root]
			if !rok || root.channel_id != ch.id || root.deleted_at != 0 {
				return {}, 400, "thread_root_id not found in channel"
			}
		}

		if ch.kind != "public" {
			restrict_members = true
			member_actor_ids = collect_channel_member_ids_locked(&srv.store, ch.id, context.temp_allocator)
		}
	}

	now := now_override if now_override > 0 else protocol.now_unix()
	ttl := srv.agent_statuses.ttl_secs if srv.agent_statuses.ttl_secs > 0 else DEFAULT_AGENT_STATUS_TTL_SECS

	status = protocol.Agent_Status{
		actor_id       = actor.id,
		channel_id     = clean_ch,
		thread_root_id = clean_root,
		state          = clean_state,
		detail         = clean_detail,
		updated_at     = now,
		expires_at     = 0 if clean_state == "idle" else now + ttl,
	}

	lookup_key := fmt.tprintf("%s:%s:%s", actor.id, clean_ch, clean_root)
	{
		sync.mutex_lock(&srv.agent_statuses.mu)
		defer sync.mutex_unlock(&srv.agent_statuses.mu)
		alloc := tracker_alloc(&srv.agent_statuses)

		if clean_state == "idle" {
			if prev, exists := srv.agent_statuses.entries[lookup_key]; exists {
				delete_key(&srv.agent_statuses.entries, lookup_key)
				free_agent_status_entry(prev, alloc)
			}
		} else {
			if prev, exists := srv.agent_statuses.entries[lookup_key]; exists {
				existing_key := prev.key
				delete(prev.workspace_id, alloc)
				free_agent_status_fields(prev.status, alloc)
				srv.agent_statuses.entries[existing_key] = Agent_Status_Entry{
					key          = existing_key,
					workspace_id = strings.clone(actor.workspace_id, alloc),
					status       = clone_agent_status(status, alloc),
				}
			} else {
				owned_key := strings.clone(lookup_key, alloc)
				srv.agent_statuses.entries[owned_key] = Agent_Status_Entry{
					key          = owned_key,
					workspace_id = strings.clone(actor.workspace_id, alloc),
					status       = clone_agent_status(status, alloc),
				}
			}
		}
	}

	hub_broadcast_agent_status(&srv.hub, actor.workspace_id, status, member_actor_ids, restrict_members)
	return status, 200, ""
}

// Removes all agent statuses whose TTL has elapsed and broadcasts an ephemeral `idle`
// `agent.status` frame for each expired entry. Callable from the background ticker loop
// and directly from unit tests.
server_expire_stale_agent_statuses :: proc(srv: ^Server, now_override: i64 = 0) -> int {
	now := now_override if now_override > 0 else protocol.now_unix()

	Expired_Item :: struct {
		workspace_id: string,
		status:       protocol.Agent_Status,
	}
	expired := make([dynamic]Expired_Item, context.temp_allocator)

	{
		sync.mutex_lock(&srv.agent_statuses.mu)
		defer sync.mutex_unlock(&srv.agent_statuses.mu)

		stale_keys := make([dynamic]string, context.temp_allocator)
		for k, entry in srv.agent_statuses.entries {
			if entry.status.expires_at > 0 && entry.status.expires_at <= now {
				append(&stale_keys, k)
			}
		}

		for k in stale_keys {
			if entry, ok := srv.agent_statuses.entries[k]; ok {
				idle_status := protocol.Agent_Status{
					actor_id       = strings.clone(entry.status.actor_id, context.temp_allocator),
					channel_id     = strings.clone(entry.status.channel_id, context.temp_allocator),
					thread_root_id = strings.clone(entry.status.thread_root_id, context.temp_allocator),
					state          = "idle",
					updated_at     = now,
					expires_at     = 0,
				}
				append(
					&expired,
					Expired_Item{
						workspace_id = strings.clone(entry.workspace_id, context.temp_allocator),
						status       = idle_status,
					},
				)
				delete_key(&srv.agent_statuses.entries, k)
				free_agent_status_entry(entry, tracker_alloc(&srv.agent_statuses))
			}
		}
	}

	for item in expired {
		member_actor_ids: []string
		restrict_members := false
		{
			sync.mutex_lock(&srv.store.mu)
			if ch, cok := srv.store.channels[item.status.channel_id]; cok && ch.kind != "public" {
				restrict_members = true
				member_actor_ids = collect_channel_member_ids_locked(&srv.store, ch.id, context.temp_allocator)
			}
			sync.mutex_unlock(&srv.store.mu)
		}
		hub_broadcast_agent_status(&srv.hub, item.workspace_id, item.status, member_actor_ids, restrict_members)
	}

	return len(expired)
}

// Lists active (non-expired) live agent statuses in a channel.
server_list_channel_agent_statuses :: proc(
	srv: ^Server,
	actor: protocol.Actor,
	channel_id: string,
	now_override: i64 = 0,
	allocator := context.temp_allocator,
) -> (
	statuses: []protocol.Agent_Status,
	http_status: int,
	err_msg: string,
) {
	now := now_override if now_override > 0 else protocol.now_unix()
	_ = server_expire_stale_agent_statuses(srv, now)

	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)

		ch, cok := srv.store.channels[channel_id]
		if !cok || ch.workspace_id != actor.workspace_id {
			return nil, 404, "channel not found"
		}
		if actor.kind == "agent" {
			if _, is_member := srv.store.members[member_key(ch.id, actor.id)]; !is_member {
				return nil, 403, "forbidden: agent is not a member of channel"
			}
		} else if !can_access_channel_locked(&srv.store, actor, ch) {
			return nil, 404, "channel not found"
		}
	}

	out := make([dynamic]protocol.Agent_Status, allocator)
	{
		sync.mutex_lock(&srv.agent_statuses.mu)
		defer sync.mutex_unlock(&srv.agent_statuses.mu)

		for _, entry in srv.agent_statuses.entries {
			if entry.workspace_id != actor.workspace_id || entry.status.channel_id != channel_id {
				continue
			}
			if entry.status.expires_at > 0 && entry.status.expires_at <= now {
				continue
			}
			append(&out, clone_agent_status(entry.status, allocator))
		}
	}

	slice.sort_by(out[:], proc(a, b: protocol.Agent_Status) -> bool {
		if a.updated_at != b.updated_at {
			return a.updated_at < b.updated_at
		}
		if a.actor_id != b.actor_id {
			return a.actor_id < b.actor_id
		}
		return a.thread_root_id < b.thread_root_id
	})
	return out[:], 200, ""
}

@(private)
handle_agents_me_status :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor) -> Http_Response {
	Body :: struct {
		channel_id:     string `json:"channel_id"`,
		thread_root_id: string `json:"thread_root_id"`,
		state:          string `json:"state"`,
		detail:         string `json:"detail"`,
	}
	b: Body
	if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
		return json_error(400, "invalid JSON body")
	}
	status, code, serr := server_set_agent_status(srv, actor, b.channel_id, b.thread_root_id, b.state, b.detail)
	if serr != "" {
		return json_error(code, serr)
	}
	return json_response(code, status)
}
