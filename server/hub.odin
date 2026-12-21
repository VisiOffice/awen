package server

import "base:runtime"
import "core:encoding/json"
import "core:net"
import "core:strings"
import "core:sync"

import "awen:protocol"

Ws_Client :: struct {
	id:           u64,
	sock:         net.TCP_Socket,
	send_mu:      sync.Mutex,
	allocator:    runtime.Allocator,
	refs:         int,
	workspace_id: string,
	actor_id:     string,
	session_id:   string,
	presence:     string,
	channels:     map[string]bool,
	closed:       bool,
}

@(private)
ws_client_release :: proc(c: ^Ws_Client) {
	if c == nil {
		return
	}
	if sync.atomic_sub(&c.refs, 1) == 1 {
		alloc := c.allocator if c.allocator.procedure != nil else context.allocator
		for cid in c.channels {
			delete(cid, alloc)
		}
		delete(c.channels)
		delete(c.workspace_id, alloc)
		delete(c.actor_id, alloc)
		delete(c.session_id, alloc)
		free(c, alloc)
	}
}

Hub :: struct {
	mu:      sync.Mutex,
	next_id: u64,
	clients: map[u64]^Ws_Client,
}

hub_init :: proc(h: ^Hub) {
	h.next_id = 1
	h.clients = make(map[u64]^Ws_Client)
}

hub_is_actor_online :: proc(h: ^Hub, workspace_id, actor_id: string) -> bool {
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)
	for _, c in h.clients {
		if !c.closed && c.workspace_id == workspace_id && c.actor_id == actor_id {
			return true
		}
	}
	return false
}

// An actor is away when every connection it has open reports "away" (no input for a
// while). A new connection starts active. Callers hold h.mu.
@(private)
hub_actor_presence_locked :: proc(h: ^Hub, workspace_id, actor_id: string, skip_id: u64 = 0) -> (online, away: bool) {
	away = true
	for _, c in h.clients {
		if c.closed || c.id == skip_id || c.workspace_id != workspace_id || c.actor_id != actor_id {
			continue
		}
		online = true
		if c.presence != "away" {
			away = false
		}
	}
	if !online {
		away = false
	}
	return
}

// Records a connection's reported presence ("active" or "away") and tells the workspace
// when that changes the actor's overall state.
hub_set_client_presence :: proc(h: ^Hub, c: ^Ws_Client, state: string) {
	if state != "active" && state != "away" {
		return
	}
	stored := "away" if state == "away" else "online"
	sync.mutex_lock(&h.mu)
	if c.closed || c.presence == stored {
		sync.mutex_unlock(&h.mu)
		return
	}
	_, was_away := hub_actor_presence_locked(h, c.workspace_id, c.actor_id)
	c.presence = stored
	online, now_away := hub_actor_presence_locked(h, c.workspace_id, c.actor_id)
	ws_id := strings.clone(c.workspace_id, context.temp_allocator)
	aid := strings.clone(c.actor_id, context.temp_allocator)
	sync.mutex_unlock(&h.mu)
	if online && was_away != now_away {
		hub_broadcast_presence(h, ws_id, aid, true, away = now_away)
	}
}

// Actors whose every open connection reports "away".
hub_away_actor_ids :: proc(h: ^Hub, workspace_id: string, allocator := context.temp_allocator) -> []string {
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)
	seen := make(map[string]bool, 16, context.temp_allocator)
	out := make([dynamic]string, 0, 4, allocator)
	for _, c in h.clients {
		if c.closed || c.workspace_id != workspace_id || c.actor_id == "" || c.actor_id in seen {
			continue
		}
		seen[c.actor_id] = true
		if _, away := hub_actor_presence_locked(h, workspace_id, c.actor_id); away {
			append(&out, strings.clone(c.actor_id, allocator))
		}
	}
	return out[:]
}

hub_online_actor_ids :: proc(h: ^Hub, workspace_id: string, allocator := context.temp_allocator) -> []string {
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)

	seen := make(map[string]bool, 16, context.temp_allocator)
	out := make([dynamic]string, 0, 16, allocator)
	for _, c in h.clients {
		if !c.closed && c.workspace_id == workspace_id && c.actor_id != "" {
			if !(c.actor_id in seen) {
				seen[c.actor_id] = true
				append(&out, strings.clone(c.actor_id, allocator))
			}
		}
	}
	return out[:]
}

hub_broadcast_presence :: proc(h: ^Hub, workspace_id, actor_id: string, online: bool, exclude_client_id: u64 = 0, away := false) {
	Presence_Payload :: struct {
		actor_id: string `json:"actor_id"`,
		online:   bool   `json:"online"`,
		away:     bool   `json:"away"`,
	}
	Presence_Ephemeral :: struct {
		op:       string           `json:"op"`,
		type:     string           `json:"type"`,
		actor_id: string           `json:"actor_id"`,
		online:   bool             `json:"online"`,
		away:     bool             `json:"away"`,
		payload:  Presence_Payload `json:"payload"`,
		ts:       i64              `json:"ts"`,
	}
	data, err := json.marshal(
		Presence_Ephemeral{
			op       = "ephemeral",
			type     = "presence.updated",
			actor_id = actor_id,
			online   = online,
			away     = away,
			payload  = Presence_Payload{actor_id = actor_id, online = online, away = away},
			ts       = protocol.now_unix(),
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
		if c.closed || c.workspace_id != workspace_id || c.id == exclude_client_id {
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

hub_shutdown_all :: proc(h: ^Hub) {
	sync.mutex_lock(&h.mu)
	targets := make([dynamic]^Ws_Client, context.temp_allocator)
	for _, c in h.clients {
		sync.atomic_add(&c.refs, 1)
		append(&targets, c)
	}
	sync.mutex_unlock(&h.mu)

	for c in targets {
		sync.mutex_lock(&c.send_mu)
		c.closed = true
		_ = net.shutdown(c.sock, .Both)
		sync.mutex_unlock(&c.send_mu)
		ws_client_release(c)
	}
}

hub_destroy :: proc(h: ^Hub) {
	sync.mutex_lock(&h.mu)
	leftovers := make([dynamic]^Ws_Client, context.temp_allocator)
	for _, c in h.clients {
		append(&leftovers, c)
	}
	delete(h.clients)
	h.clients = nil
	sync.mutex_unlock(&h.mu)

	for c in leftovers {
		sync.mutex_lock(&c.send_mu)
		c.closed = true
		_ = net.shutdown(c.sock, .Both)
		sync.mutex_unlock(&c.send_mu)
		ws_client_release(c)
	}
}

hub_register :: proc(h: ^Hub, sock: net.TCP_Socket, actor: protocol.Actor, session_id := "") -> ^Ws_Client {
	alloc := context.allocator
	c := new(Ws_Client, alloc)
	c.allocator = alloc
	c.refs = 1
	c.sock = sock
	c.workspace_id = strings.clone(actor.workspace_id, alloc)
	c.actor_id = strings.clone(actor.id, alloc)
	c.session_id = strings.clone(session_id, alloc)
	c.presence = "online"
	c.channels = make(map[string]bool, 0, alloc)

	sync.mutex_lock(&h.mu)
	was_online, was_away := hub_actor_presence_locked(h, actor.workspace_id, actor.id)
	c.id = h.next_id
	h.next_id += 1
	h.clients[c.id] = c
	client_id := c.id
	sync.mutex_unlock(&h.mu)

	if !was_online {
		hub_broadcast_presence(h, actor.workspace_id, actor.id, true, exclude_client_id = client_id)
	} else if was_away {
		// A new connection starts active, so the actor is back. The new connection
		// reads presence itself after its hello.
		hub_broadcast_presence(h, actor.workspace_id, actor.id, true, exclude_client_id = client_id)
	}
	return c
}

hub_unregister :: proc(h: ^Hub, c: ^Ws_Client) {
	if c == nil {
		return
	}
	sync.mutex_lock(&c.send_mu)
	c.closed = true
	sync.mutex_unlock(&c.send_mu)

	sync.mutex_lock(&h.mu)
	ws_id := strings.clone(c.workspace_id, context.temp_allocator)
	aid := strings.clone(c.actor_id, context.temp_allocator)
	if h.clients != nil {
		delete_key(&h.clients, c.id)
	}
	still_online, now_away := hub_actor_presence_locked(h, ws_id, aid)
	// c is already marked closed, so work out the state it leaves behind: the actor
	// was away before only if this connection was away too.
	was_away := now_away && c.presence == "away"
	sync.mutex_unlock(&h.mu)

	ws_client_release(c)

	if ws_id != "" && aid != "" {
		if !still_online {
			hub_broadcast_presence(h, ws_id, aid, false)
		} else if now_away != was_away {
			// The connection that closed was the last active one.
			hub_broadcast_presence(h, ws_id, aid, true, away = now_away)
		}
	}
}

hub_subscribe :: proc(h: ^Hub, c: ^Ws_Client, channel_ids: []string) {
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)
	alloc := c.allocator if c.allocator.procedure != nil else context.allocator
	for cid in channel_ids {
		if cid != "" && !(cid in c.channels) {
			c.channels[strings.clone(cid, alloc)] = true
		}
	}
}

hub_unsubscribe :: proc(h: ^Hub, c: ^Ws_Client, channel_ids: []string) {
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)
	for cid in channel_ids {
		if cid in c.channels {
			delete_key(&c.channels, cid)
		}
	}
}

ws_send_text :: proc(c: ^Ws_Client, text: string) -> bool {
	frame := protocol.encode_ws_frame(.Text, transmute([]byte)text, nil, context.temp_allocator)
	sync.mutex_lock(&c.send_mu)
	defer sync.mutex_unlock(&c.send_mu)
	if c.closed {
		return false
	}
	return protocol.send_all(c.sock, frame)
}

ws_send_pong :: proc(c: ^Ws_Client, payload: []byte) -> bool {
	frame := protocol.encode_ws_frame(.Pong, payload, nil, context.temp_allocator)
	sync.mutex_lock(&c.send_mu)
	defer sync.mutex_unlock(&c.send_mu)
	if c.closed {
		return false
	}
	return protocol.send_all(c.sock, frame)
}

hub_broadcast_event :: proc(h: ^Hub, evt: protocol.Event) {
	Envelope :: struct {
		op:    string         `json:"op"`,
		event: protocol.Event `json:"event"`,
	}
	data, err := json.marshal(Envelope{op = "event", event = evt}, allocator = context.temp_allocator)
	if err != nil {
		return
	}
	frame := protocol.encode_ws_frame(.Text, data, nil, context.temp_allocator)

	sync.mutex_lock(&h.mu)
	targets := make([dynamic]^Ws_Client, context.temp_allocator)
	for _, c in h.clients {
		if c.workspace_id != evt.workspace_id {
			continue
		}
		if evt.channel_id == "" || len(c.channels) == 0 || (evt.channel_id in c.channels) {
			sync.atomic_add(&c.refs, 1)
			append(&targets, c)
		}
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

hub_broadcast_ephemeral :: proc(h: ^Hub, workspace_id, channel_id, kind, actor_id: string) {
	Ephemeral :: struct {
		op:         string `json:"op"`,
		type:       string `json:"type"`,
		channel_id: string `json:"channel_id,omitempty"`,
		actor_id:   string `json:"actor_id"`,
		ts:         i64    `json:"ts"`,
	}
	data, err := json.marshal(
		Ephemeral{
			op         = "ephemeral",
			type       = kind,
			channel_id = channel_id,
			actor_id   = actor_id,
			ts         = protocol.now_unix(),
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
		if c.workspace_id != workspace_id {
			continue
		}
		if channel_id == "" || len(c.channels) == 0 || (channel_id in c.channels) {
			sync.atomic_add(&c.refs, 1)
			append(&targets, c)
		}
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

hub_disconnect_actors :: proc(h: ^Hub, actor_ids: []string) {
	sync.mutex_lock(&h.mu)
	targets := make([dynamic]^Ws_Client, context.temp_allocator)
	for _, c in h.clients {
		for aid in actor_ids {
			if c.actor_id == aid {
				sync.atomic_add(&c.refs, 1)
				append(&targets, c)
				break
			}
		}
	}
	sync.mutex_unlock(&h.mu)

	close_frame := protocol.encode_ws_frame(.Close, nil, nil, context.temp_allocator)
	for c in targets {
		sync.mutex_lock(&c.send_mu)
		if !c.closed {
			c.closed = true
			_ = protocol.send_all(c.sock, close_frame)
			_ = net.shutdown(c.sock, .Both)
		}
		sync.mutex_unlock(&c.send_mu)
		ws_client_release(c)
	}
}

hub_disconnect_sessions :: proc(h: ^Hub, session_ids: []string) {
	if len(session_ids) == 0 {
		return
	}
	sync.mutex_lock(&h.mu)
	targets := make([dynamic]^Ws_Client, context.temp_allocator)
	for _, c in h.clients {
		if c.session_id == "" {
			continue
		}
		for sid in session_ids {
			if c.session_id == sid {
				sync.atomic_add(&c.refs, 1)
				append(&targets, c)
				break
			}
		}
	}
	sync.mutex_unlock(&h.mu)

	close_frame := protocol.encode_ws_frame(.Close, nil, nil, context.temp_allocator)
	for c in targets {
		sync.mutex_lock(&c.send_mu)
		if !c.closed {
			c.closed = true
			_ = protocol.send_all(c.sock, close_frame)
			_ = net.shutdown(c.sock, .Both)
		}
		sync.mutex_unlock(&c.send_mu)
		ws_client_release(c)
	}
}
