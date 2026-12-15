package client

import "core:encoding/json"
import "core:strings"
import "core:sync"

import "awen:protocol"

// Thread-safe desktop client state store designed for 60fps UI loops (Dagda).
// Mutated by REST loaders and the background WebSocket thread; `version` increments
// on every mutation so the UI only re-lays out when data actually changes.
Client_State :: struct {
	mu:                    sync.Mutex,
	version:               u64,
	me:                    protocol.Actor,
	has_me:                bool,
	workspaces:            [dynamic]protocol.Workspace,
	active_workspace_id:   string,
	actors:                [dynamic]protocol.Actor,
	channels:              [dynamic]protocol.Channel,
	active_channel_id:     string,
	messages_by_channel:   map[string][dynamic]protocol.Message,
	reactions_by_msg:      map[string][dynamic]protocol.Reaction,
	unread_by_channel:     map[string]int,
	active_jam_by_channel: map[string]protocol.Jam,
	ws_status:             WS_Status,
	last_error:            string,
}

state_init :: proc(st: ^Client_State) {
	st^ = {}
	st.workspaces = make([dynamic]protocol.Workspace)
	st.actors = make([dynamic]protocol.Actor)
	st.channels = make([dynamic]protocol.Channel)
	st.messages_by_channel = make(map[string][dynamic]protocol.Message)
	st.reactions_by_msg = make(map[string][dynamic]protocol.Reaction)
	st.unread_by_channel = make(map[string]int)
	st.active_jam_by_channel = make(map[string]protocol.Jam)
}

state_destroy :: proc(st: ^Client_State) {
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	delete(st.workspaces)
	delete(st.actors)
	delete(st.channels)
	for _, list in st.messages_by_channel {
		delete(list)
	}
	delete(st.messages_by_channel)
	for _, list in st.reactions_by_msg {
		delete(list)
	}
	delete(st.reactions_by_msg)
	delete(st.unread_by_channel)
	delete(st.active_jam_by_channel)
}

state_version :: proc(st: ^Client_State) -> u64 {
	return sync.atomic_load(&st.version)
}

@(private)
bump_version_locked :: proc(st: ^Client_State) {
	sync.atomic_add(&st.version, 1)
}

state_set_ws_status :: proc(st: ^Client_State, status: WS_Status) {
	sync.mutex_lock(&st.mu)
	st.ws_status = status
	bump_version_locked(st)
	sync.mutex_unlock(&st.mu)
}

// Loads workspace metadata, actors, channels, and unread counts into Client_State.
state_load_workspace :: proc(st: ^Client_State, api: ^API_Client, workspace_id := "") -> string {
	me_res, err := api_get_me(api, workspace_override = workspace_id)
	if err != "" {
		return err
	}
	ws_id := me_res.workspace.id
	api_client_set_workspace(api, ws_id)

	actors, aerr := api_list_actors(api, ws_id)
	if aerr != "" {
		return aerr
	}
	channels, cerr := api_list_channels(api, ws_id)
	if cerr != "" {
		return cerr
	}

	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)

	st.me = me_res.actor
	st.has_me = true
	st.active_workspace_id = ws_id

	clear(&st.workspaces)
	if len(me_res.workspaces) > 0 {
		for w in me_res.workspaces {
			append(&st.workspaces, w)
		}
	} else {
		append(&st.workspaces, me_res.workspace)
	}

	clear(&st.actors)
	for a in actors {
		append(&st.actors, a)
	}

	clear(&st.channels)
	clear(&st.unread_by_channel)
	for ch in channels {
		append(&st.channels, ch)
		if ch.unread_count > 0 {
			st.unread_by_channel[ch.id] = int(ch.unread_count)
		}
	}
	bump_version_locked(st)
	return ""
}

// Selects a channel, fetches recent messages + hydrated reactions, and marks it read.
state_select_channel :: proc(st: ^Client_State, api: ^API_Client, channel_id: string) -> string {
	msgs, err := api_list_messages(api, channel_id, limit = 100)
	if err != "" {
		return err
	}

	last_seq: i64 = 0
	sync.mutex_lock(&st.mu)
	st.active_channel_id = strings.clone(channel_id)
	delete_key(&st.unread_by_channel, channel_id)

	if existing, has := st.messages_by_channel[channel_id]; has {
		clear(&existing)
		for m in msgs {
			append(&existing, m)
			if m.seq > last_seq {
				last_seq = m.seq
			}
		}
		st.messages_by_channel[channel_id] = existing
	} else {
		list := make([dynamic]protocol.Message, 0, len(msgs))
		for m in msgs {
			append(&list, m)
			if m.seq > last_seq {
				last_seq = m.seq
			}
		}
		st.messages_by_channel[strings.clone(channel_id)] = list
	}

	for m in msgs {
		if len(m.reactions) > 0 {
			rlist := make([dynamic]protocol.Reaction, 0, len(m.reactions))
			for rx in m.reactions {
				append(&rlist, rx)
			}
			if old, had := st.reactions_by_msg[m.id]; had {
				delete(old)
			}
			st.reactions_by_msg[strings.clone(m.id)] = rlist
		}
	}
	bump_version_locked(st)
	sync.mutex_unlock(&st.mu)

	if last_seq > 0 {
		_ = api_mark_read(api, channel_id, last_seq)
	}
	return ""
}

// Applies a raw JSON WebSocket server frame (`{"op":"event","event":{...}}`) to Client_State.
state_apply_ws_frame :: proc(st: ^Client_State, raw_json: string) {
	Frame :: struct {
		op:    string         `json:"op"`,
		event: protocol.Event `json:"event"`,
	}
	f: Frame
	if json.unmarshal(transmute([]byte)raw_json, &f, allocator = context.temp_allocator) != nil {
		return
	}
	if f.op != "event" {
		return
	}
	evt := f.event

	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)

	switch evt.type {
	case "channel.created":
		ch: protocol.Channel
		if json.unmarshal(transmute([]byte)evt.payload_json, &ch) == nil {
			exists := false
			for existing in st.channels {
				if existing.id == ch.id {
					exists = true
					break
				}
			}
			if !exists {
				append(&st.channels, ch)
				bump_version_locked(st)
			}
		}

	case "channel.updated":
		ch: protocol.Channel
		if json.unmarshal(transmute([]byte)evt.payload_json, &ch) == nil {
			if ch.archived_at > 0 {
				for existing, idx in st.channels {
					if existing.id == ch.id {
						ordered_remove(&st.channels, idx)
						if st.active_channel_id == ch.id {
							st.active_channel_id = st.channels[0].id if len(st.channels) > 0 else ""
						}
						bump_version_locked(st)
						break
					}
				}
			} else {
				for &existing in st.channels {
					if existing.id == ch.id {
						existing.name = ch.name
						existing.topic = ch.topic
						bump_version_locked(st)
						break
					}
				}
			}
		}

	case "message.created":
		msg: protocol.Message
		if json.unmarshal(transmute([]byte)evt.payload_json, &msg) == nil && msg.thread_root_id == "" {
			list, has := st.messages_by_channel[msg.channel_id]
			if !has {
				list = make([dynamic]protocol.Message)
			}
			dup := false
			for m in list {
				if m.id == msg.id {
					dup = true
					break
				}
			}
			if !dup {
				append(&list, msg)
				if !has {
					st.messages_by_channel[strings.clone(msg.channel_id)] = list
				} else {
					st.messages_by_channel[msg.channel_id] = list
				}
				if msg.channel_id != st.active_channel_id && (!st.has_me || msg.author_id != st.me.id) {
					st.unread_by_channel[strings.clone(msg.channel_id)] = st.unread_by_channel[msg.channel_id] + 1
				}
				bump_version_locked(st)
			}
		}

	case "message.updated":
		msg: protocol.Message
		if json.unmarshal(transmute([]byte)evt.payload_json, &msg) == nil {
			if list, has := st.messages_by_channel[msg.channel_id]; has {
				for &m in list {
					if m.id == msg.id {
						m = msg
						bump_version_locked(st)
						break
					}
				}
			}
		}

	case "message.deleted":
		Del :: struct {
			message_id: string `json:"message_id"`,
			channel_id: string `json:"channel_id"`,
		}
		d: Del
		if json.unmarshal(transmute([]byte)evt.payload_json, &d, allocator = context.temp_allocator) == nil {
			if list, has := st.messages_by_channel[d.channel_id]; has {
				for m, idx in list {
					if m.id == d.message_id {
						ordered_remove(&list, idx)
						st.messages_by_channel[d.channel_id] = list
						bump_version_locked(st)
						break
					}
				}
			}
		}

	case "reaction.added":
		rx: protocol.Reaction
		if json.unmarshal(transmute([]byte)evt.payload_json, &rx) == nil {
			list, has := st.reactions_by_msg[rx.message_id]
			if !has {
				list = make([dynamic]protocol.Reaction)
			}
			dup := false
			for r in list {
				if r.actor_id == rx.actor_id && r.emoji == rx.emoji {
					dup = true
					break
				}
			}
			if !dup {
				append(&list, rx)
				if !has {
					st.reactions_by_msg[strings.clone(rx.message_id)] = list
				} else {
					st.reactions_by_msg[rx.message_id] = list
				}
				bump_version_locked(st)
			}
		}

	case "reaction.removed":
		rx: protocol.Reaction
		if json.unmarshal(transmute([]byte)evt.payload_json, &rx, allocator = context.temp_allocator) == nil {
			if list, has := st.reactions_by_msg[rx.message_id]; has {
				for r, idx in list {
					if r.actor_id == rx.actor_id && r.emoji == rx.emoji {
						ordered_remove(&list, idx)
						st.reactions_by_msg[rx.message_id] = list
						bump_version_locked(st)
						break
					}
				}
			}
		}

	case "jam.started":
		jam: protocol.Jam
		if json.unmarshal(transmute([]byte)evt.payload_json, &jam) == nil {
			st.active_jam_by_channel[strings.clone(jam.channel_id)] = jam
			bump_version_locked(st)
		}

	case "jam.ended":
		jam: protocol.Jam
		if json.unmarshal(transmute([]byte)evt.payload_json, &jam, allocator = context.temp_allocator) == nil {
			delete_key(&st.active_jam_by_channel, jam.channel_id)
			bump_version_locked(st)
		}
	}
}
