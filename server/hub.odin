package server

import "core:encoding/json"
import "core:net"
import "core:strings"
import "core:sync"

import "awen:protocol"

Ws_Client :: struct {
	id:           u64,
	sock:         net.TCP_Socket,
	send_mu:      sync.Mutex,
	workspace_id: string,
	actor_id:     string,
	session_id:   string,
	presence:     string,
	channels:     map[string]bool,
	closed:       bool,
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

hub_destroy :: proc(h: ^Hub) {
	sync.mutex_lock(&h.mu)
	for _, c in h.clients {
		_ = net.shutdown(c.sock, .Both)
		net.close(c.sock)
		delete(c.channels)
		free(c)
	}
	delete(h.clients)
	sync.mutex_unlock(&h.mu)
}

hub_register :: proc(h: ^Hub, sock: net.TCP_Socket, actor: protocol.Actor, session_id := "") -> ^Ws_Client {
	c := new(Ws_Client)
	c.sock = sock
	c.workspace_id = strings.clone(actor.workspace_id)
	c.actor_id = strings.clone(actor.id)
	c.session_id = strings.clone(session_id)
	c.presence = "online"
	c.channels = make(map[string]bool)

	sync.mutex_lock(&h.mu)
	c.id = h.next_id
	h.next_id += 1
	h.clients[c.id] = c
	sync.mutex_unlock(&h.mu)
	return c
}

hub_unregister :: proc(h: ^Hub, c: ^Ws_Client) {
	sync.mutex_lock(&h.mu)
	delete_key(&h.clients, c.id)
	sync.mutex_unlock(&h.mu)

	delete(c.channels)
	delete(c.workspace_id)
	delete(c.actor_id)
	delete(c.session_id)
	free(c)
}

hub_subscribe :: proc(h: ^Hub, c: ^Ws_Client, channel_ids: []string) {
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)
	for cid in channel_ids {
		if cid != "" && !(cid in c.channels) {
			c.channels[strings.clone(cid)] = true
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
	}
}

hub_disconnect_actors :: proc(h: ^Hub, actor_ids: []string) {
	sync.mutex_lock(&h.mu)
	targets := make([dynamic]^Ws_Client, context.temp_allocator)
	for _, c in h.clients {
		for aid in actor_ids {
			if c.actor_id == aid {
				append(&targets, c)
				break
			}
		}
	}
	sync.mutex_unlock(&h.mu)

	close_frame := protocol.encode_ws_frame(.Close, nil, nil, context.temp_allocator)
	for c in targets {
		sync.mutex_lock(&c.send_mu)
		c.closed = true
		_ = protocol.send_all(c.sock, close_frame)
		_ = net.shutdown(c.sock, .Both)
		net.close(c.sock)
		sync.mutex_unlock(&c.send_mu)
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
				append(&targets, c)
				break
			}
		}
	}
	sync.mutex_unlock(&h.mu)

	close_frame := protocol.encode_ws_frame(.Close, nil, nil, context.temp_allocator)
	for c in targets {
		sync.mutex_lock(&c.send_mu)
		c.closed = true
		_ = protocol.send_all(c.sock, close_frame)
		_ = net.shutdown(c.sock, .Both)
		net.close(c.sock)
		sync.mutex_unlock(&c.send_mu)
	}
}
