package server

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:sync"

import "awen:protocol"

// Runtime identity for external agents (issue #58).
// Records which MCP/CLI host client an external agent is running on (e.g. "Claude Code", "Codex")
// via the `X-Awen-Client` request header or `POST /v1/agents/me/client`.
// Held in memory (like WebSocket presence and `agent.status`), surfaced on
// `GET /v1/agents/:actor_id/profile` (`client_name`) and `GET /v1/workspaces/:ws/presence` (`agent_clients`).

MAX_AGENT_CLIENT_NAME_CHARS  :: 64
DEFAULT_AGENT_CLIENT_TTL_SECS :: i64(15 * 60) // 15 minutes

Agent_Client_Info :: struct {
	actor_id:     string `json:"actor_id"`,
	workspace_id: string `json:"workspace_id"`,
	client_name:  string `json:"client_name"`,
	connected_at: i64    `json:"connected_at"`,
	last_seen_at: i64    `json:"last_seen_at"`,
}

Agent_Client_Tracker :: struct {
	mu:        sync.Mutex,
	allocator: runtime.Allocator,
	ttl_secs:  i64,
	entries:   map[string]Agent_Client_Info, // key: agent actor_id
}

agent_client_tracker_init :: proc(t: ^Agent_Client_Tracker, ttl_secs: i64 = DEFAULT_AGENT_CLIENT_TTL_SECS) {
	t.allocator = context.allocator
	t.ttl_secs = ttl_secs if ttl_secs > 0 else DEFAULT_AGENT_CLIENT_TTL_SECS
	t.entries = make(map[string]Agent_Client_Info, 0, t.allocator)
}

@(private)
agent_client_ttl :: proc(t: ^Agent_Client_Tracker) -> i64 {
	return t.ttl_secs if t.ttl_secs > 0 else DEFAULT_AGENT_CLIENT_TTL_SECS
}

@(private)
agent_client_is_expired :: proc(info: Agent_Client_Info, now: i64, ttl_secs: i64) -> bool {
	return info.last_seen_at > 0 && (now - info.last_seen_at) >= ttl_secs
}

@(private)
client_tracker_alloc :: proc(t: ^Agent_Client_Tracker) -> runtime.Allocator {
	return t.allocator if t.allocator.procedure != nil else context.allocator
}

@(private)
free_agent_client_info :: proc(info: Agent_Client_Info, alloc: runtime.Allocator) {
	delete(info.actor_id, alloc)
	delete(info.workspace_id, alloc)
	delete(info.client_name, alloc)
}

agent_client_tracker_destroy :: proc(t: ^Agent_Client_Tracker) {
	sync.mutex_lock(&t.mu)
	defer sync.mutex_unlock(&t.mu)
	alloc := client_tracker_alloc(t)
	for _, info in t.entries {
		free_agent_client_info(info, alloc)
	}
	delete(t.entries)
	t.entries = nil
}

// Sanitizes a reported client name: trims whitespace, strips C0/C1 control characters (including CR/LF),
// and clamps to MAX_AGENT_CLIENT_NAME_CHARS runes.
sanitize_agent_client_name :: proc(raw: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(raw)
	if trimmed == "" {
		return ""
	}
	b := strings.builder_make(0, min(len(trimmed), MAX_AGENT_CLIENT_NAME_CHARS * 4), allocator)
	count := 0
	for r in trimmed {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {
			continue
		}
		if count >= MAX_AGENT_CLIENT_NAME_CHARS {
			break
		}
		strings.write_rune(&b, r)
		count += 1
	}
	return strings.trim_space(strings.to_string(b))
}

// Records or refreshes an agent's connected client name. Returns the recorded info and whether
// the client name changed (so callers can broadcast `agent.client_updated` only on change).
agent_client_record :: proc(
	t: ^Agent_Client_Tracker,
	actor_id: string,
	workspace_id: string,
	raw_client_name: string,
	now_override: i64 = 0,
	allocator := context.temp_allocator,
) -> (
	info: Agent_Client_Info,
	changed: bool,
	ok: bool,
) {
	clean := sanitize_agent_client_name(raw_client_name, context.temp_allocator)
	if clean == "" || actor_id == "" || workspace_id == "" {
		return {}, false, false
	}

	now := now_override if now_override > 0 else protocol.now_unix()
	ttl := agent_client_ttl(t)
	alloc := client_tracker_alloc(t)

	sync.mutex_lock(&t.mu)
	defer sync.mutex_unlock(&t.mu)

	if prev, exists := t.entries[actor_id]; exists {
		expired := agent_client_is_expired(prev, now, ttl)
		changed = expired || prev.client_name != clean
		connected_at := prev.connected_at
		if changed {
			delete(prev.client_name, alloc)
			prev.client_name = strings.clone(clean, alloc)
			connected_at = now
		}
		prev.connected_at = connected_at
		prev.last_seen_at = now
		t.entries[prev.actor_id] = prev
		return Agent_Client_Info{
			actor_id     = strings.clone(prev.actor_id, allocator),
			workspace_id = strings.clone(prev.workspace_id, allocator),
			client_name  = strings.clone(prev.client_name, allocator),
			connected_at = prev.connected_at,
			last_seen_at = prev.last_seen_at,
		}, changed, true
	}

	owned_actor := strings.clone(actor_id, alloc)
	entry := Agent_Client_Info{
		actor_id     = owned_actor,
		workspace_id = strings.clone(workspace_id, alloc),
		client_name  = strings.clone(clean, alloc),
		connected_at = now,
		last_seen_at = now,
	}
	t.entries[owned_actor] = entry
	return Agent_Client_Info{
		actor_id     = strings.clone(entry.actor_id, allocator),
		workspace_id = strings.clone(entry.workspace_id, allocator),
		client_name  = strings.clone(entry.client_name, allocator),
		connected_at = entry.connected_at,
		last_seen_at = entry.last_seen_at,
	}, true, true
}

agent_client_get :: proc(
	t: ^Agent_Client_Tracker,
	actor_id: string,
	allocator := context.temp_allocator,
	now_override: i64 = 0,
) -> string {
	now := now_override if now_override > 0 else protocol.now_unix()
	ttl := agent_client_ttl(t)
	alloc := client_tracker_alloc(t)
	sync.mutex_lock(&t.mu)
	defer sync.mutex_unlock(&t.mu)
	if info, ok := t.entries[actor_id]; ok {
		if agent_client_is_expired(info, now, ttl) {
			delete_key(&t.entries, info.actor_id)
			free_agent_client_info(info, alloc)
			return ""
		}
		return strings.clone(info.client_name, allocator)
	}
	return ""
}

agent_client_clear :: proc(t: ^Agent_Client_Tracker, actor_id: string) -> (workspace_id: string, cleared: bool) {
	alloc := client_tracker_alloc(t)
	sync.mutex_lock(&t.mu)
	defer sync.mutex_unlock(&t.mu)
	if info, ok := t.entries[actor_id]; ok {
		ws := strings.clone(info.workspace_id, context.temp_allocator)
		delete_key(&t.entries, info.actor_id)
		free_agent_client_info(info, alloc)
		return ws, true
	}
	return "", false
}

agent_client_clear_actors :: proc(t: ^Agent_Client_Tracker, actor_ids: []string) {
	for id in actor_ids {
		_, _ = agent_client_clear(t, id)
	}
}

agent_client_map_for_workspace :: proc(
	t: ^Agent_Client_Tracker,
	workspace_id: string,
	allocator := context.temp_allocator,
	now_override: i64 = 0,
) -> map[string]string {
	now := now_override if now_override > 0 else protocol.now_unix()
	ttl := agent_client_ttl(t)
	alloc := client_tracker_alloc(t)
	sync.mutex_lock(&t.mu)
	defer sync.mutex_unlock(&t.mu)
	stale_keys := make([dynamic]string, context.temp_allocator)
	out: map[string]string
	for k, info in t.entries {
		if agent_client_is_expired(info, now, ttl) {
			append(&stale_keys, k)
			continue
		}
		if info.workspace_id == workspace_id && info.client_name != "" {
			if out == nil {
				out = make(map[string]string, 4, allocator)
			}
			out[strings.clone(info.actor_id, allocator)] = strings.clone(info.client_name, allocator)
		}
	}
	for k in stale_keys {
		if info, ok := t.entries[k]; ok {
			delete_key(&t.entries, k)
			free_agent_client_info(info, alloc)
		}
	}
	return out
}

// Evicts expired agent client entries and broadcasts empty `agent.client_updated` frames
// so connected clients clear stale "runs on <client>" indicators.
server_expire_stale_agent_clients :: proc(srv: ^Server, now_override: i64 = 0) -> int {
	now := now_override if now_override > 0 else protocol.now_unix()
	ttl := agent_client_ttl(&srv.agent_clients)
	alloc := client_tracker_alloc(&srv.agent_clients)

	Expired_Client :: struct {
		workspace_id: string,
		actor_id:     string,
	}
	expired := make([dynamic]Expired_Client, context.temp_allocator)

	{
		sync.mutex_lock(&srv.agent_clients.mu)
		defer sync.mutex_unlock(&srv.agent_clients.mu)

		stale_keys := make([dynamic]string, context.temp_allocator)
		for k, info in srv.agent_clients.entries {
			if agent_client_is_expired(info, now, ttl) {
				append(&stale_keys, k)
			}
		}
		for k in stale_keys {
			if info, ok := srv.agent_clients.entries[k]; ok {
				append(
					&expired,
					Expired_Client{
						workspace_id = strings.clone(info.workspace_id, context.temp_allocator),
						actor_id     = strings.clone(info.actor_id, context.temp_allocator),
					},
				)
				delete_key(&srv.agent_clients.entries, k)
				free_agent_client_info(info, alloc)
			}
		}
	}

	for item in expired {
		hub_broadcast_agent_client(&srv.hub, item.workspace_id, item.actor_id, "")
	}
	return len(expired)
}

// Broadcasts an ephemeral `agent.client_updated` frame to workspace WebSocket sessions
// so profile cards can show "runs on <client_name>" live.
hub_broadcast_agent_client :: proc(h: ^Hub, workspace_id, actor_id, client_name: string) {
	Payload :: struct {
		actor_id:    string `json:"actor_id"`,
		client_name: string `json:"client_name"`,
	}
	Frame :: struct {
		op:          string  `json:"op"`,
		type:        string  `json:"type"`,
		actor_id:    string  `json:"actor_id"`,
		client_name: string  `json:"client_name"`,
		payload:     Payload `json:"payload"`,
		ts:          i64     `json:"ts"`,
	}
	data, err := json.marshal(
		Frame{
			op          = "ephemeral",
			type        = "agent.client_updated",
			actor_id    = actor_id,
			client_name = client_name,
			payload     = Payload{actor_id = actor_id, client_name = client_name},
			ts          = protocol.now_unix(),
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

// Additive hook called on authenticated requests: if an active agent actor sends `X-Awen-Client`,
// record its runtime client identity.
record_agent_client_from_request :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor) {
	if actor.kind != "agent" || actor.status != "active" {
		return
	}
	raw, ok := req.headers["x-awen-client"]
	if !ok || raw == "" {
		return
	}
	info, changed, recorded := agent_client_record(&srv.agent_clients, actor.id, actor.workspace_id, raw)
	if recorded && changed {
		hub_broadcast_agent_client(&srv.hub, info.workspace_id, info.actor_id, info.client_name)
	}
}

// Handles:
//   POST   /v1/agents/me/client  {"client_name": "Claude Code"} (or X-Awen-Client header)
//   DELETE /v1/agents/me/client  (clears reported client identity)
handle_agent_client_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	if len(segs) != 4 || (segs[2] != "me" && segs[2] != actor.id) {
		if len(segs) == 4 && segs[2] != "me" && segs[2] != actor.id {
			return json_error(403, "forbidden: cannot update client identity for another agent")
		}
		return json_error(404, "not found")
	}
	if actor.kind != "agent" || actor.status != "active" {
		return json_error(403, "forbidden: only active agent actors can report client identity")
	}

	if req.method == "POST" {
		raw_name := ""
		if len(strings.trim_space(req.body)) > 0 {
			Body :: struct {
				client_name: string `json:"client_name"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			raw_name = b.client_name
		}
		if raw_name == "" {
			if h, ok := req.headers["x-awen-client"]; ok {
				raw_name = h
			}
		}
		info, changed, recorded := agent_client_record(&srv.agent_clients, actor.id, actor.workspace_id, raw_name)
		if !recorded {
			return json_error(400, "client_name is required")
		}
		if changed {
			hub_broadcast_agent_client(&srv.hub, info.workspace_id, info.actor_id, info.client_name)
		}
		return json_response(200, info)
	}

	if req.method == "DELETE" {
		if ws_id, cleared := agent_client_clear(&srv.agent_clients, actor.id); cleared {
			hub_broadcast_agent_client(&srv.hub, ws_id, actor.id, "")
		}
		Ok :: struct {
			ok: bool `json:"ok"`,
		}
		return json_response(200, Ok{ok = true})
	}

	return json_error(404, "not found")
}
