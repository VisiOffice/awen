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
	messages_by_channel:     map[string][dynamic]protocol.Message,
	has_more_by_channel:     map[string]bool,
	thread_messages_by_root: map[string][dynamic]protocol.Message,
	active_thread_root_id:   string,
	reactions_by_msg:        map[string][dynamic]protocol.Reaction,
	unread_by_channel:       map[string]int,
	active_jam_by_channel:   map[string]protocol.Jam,
	online_actor_ids:        map[string]bool,
	starred_channel_ids:     map[string]bool,
	notif_level_by_channel:  map[string]string,
	bookmarked_message_ids:  map[string]bool,
	pins_by_channel:         map[string][dynamic]protocol.Pinned_Item,
	threads:                 [dynamic]protocol.Thread_Summary,
	activity:                [dynamic]protocol.Activity_Item,
	bookmarks:               [dynamic]protocol.Bookmark_Item,
	dnd_until:               i64,
	ws_status:               WS_Status,
	last_error:              string,
	// Latest incoming notification event for desktop OS toast delivery.
	notification_seq:        u64,
	notification_title:      string,
	notification_body:       string,
	notification_channel_id: string,
}

state_init :: proc(st: ^Client_State) {
	st^ = {}
	st.workspaces = make([dynamic]protocol.Workspace)
	st.actors = make([dynamic]protocol.Actor)
	st.channels = make([dynamic]protocol.Channel)
	st.messages_by_channel = make(map[string][dynamic]protocol.Message)
	st.has_more_by_channel = make(map[string]bool)
	st.thread_messages_by_root = make(map[string][dynamic]protocol.Message)
	st.reactions_by_msg = make(map[string][dynamic]protocol.Reaction)
	st.unread_by_channel = make(map[string]int)
	st.active_jam_by_channel = make(map[string]protocol.Jam)
	st.online_actor_ids = make(map[string]bool)
	st.starred_channel_ids = make(map[string]bool)
	st.notif_level_by_channel = make(map[string]string)
	st.bookmarked_message_ids = make(map[string]bool)
	st.pins_by_channel = make(map[string][dynamic]protocol.Pinned_Item)
	st.threads = make([dynamic]protocol.Thread_Summary)
	st.activity = make([dynamic]protocol.Activity_Item)
	st.bookmarks = make([dynamic]protocol.Bookmark_Item)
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
	delete(st.has_more_by_channel)
	for _, list in st.thread_messages_by_root {
		delete(list)
	}
	delete(st.thread_messages_by_root)
	for _, list in st.reactions_by_msg {
		delete(list)
	}
	delete(st.reactions_by_msg)
	delete(st.unread_by_channel)
	delete(st.active_jam_by_channel)
	delete(st.online_actor_ids)
	delete(st.starred_channel_ids)
	delete(st.notif_level_by_channel)
	delete(st.bookmarked_message_ids)
	for _, list in st.pins_by_channel {
		delete(list)
	}
	delete(st.pins_by_channel)
	delete(st.threads)
	delete(st.activity)
	delete(st.bookmarks)
}

state_total_unread :: proc(st: ^Client_State) -> int {
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	total := 0
	for cid, cnt in st.unread_by_channel {
		if st.notif_level_by_channel[cid] == "muted" {
			continue
		}
		if cnt > 0 {
			total += cnt
		}
	}
	return total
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
	online_ids, _ := api_get_presence(api, ws_id)
	starred_ids, _ := api_list_stars(api)
	notif_prefs, _ := api_get_notification_prefs(api)
	bookmarks, _ := api_list_bookmarks(api)

	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)

	st.me = me_res.actor
	st.has_me = true
	st.active_workspace_id = ws_id
	st.dnd_until = notif_prefs.dnd_until if notif_prefs.dnd_until > 0 else me_res.actor.dnd_until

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

	clear(&st.online_actor_ids)
	for oid in online_ids {
		st.online_actor_ids[oid] = true
	}
	if st.has_me {
		st.online_actor_ids[st.me.id] = true
	}

	clear(&st.starred_channel_ids)
	for sid in starred_ids {
		st.starred_channel_ids[sid] = true
	}

	clear(&st.notif_level_by_channel)
	for pref in notif_prefs.channels {
		st.notif_level_by_channel[pref.channel_id] = pref.level
	}

	clear(&st.bookmarks)
	clear(&st.bookmarked_message_ids)
	for bm in bookmarks {
		append(&st.bookmarks, bm)
		st.bookmarked_message_ids[bm.message_id] = true
	}

	bump_version_locked(st)
	return ""
}

// Selects a channel, fetches recent messages + hydrated reactions, and marks it read.
state_select_channel :: proc(st: ^Client_State, api: ^API_Client, channel_id: string) -> string {
	page, err := api_list_messages_page(api, channel_id, limit = 60)
	if err != "" {
		return err
	}
	msgs := page.messages
	pins, _ := api_list_channel_pins(api, channel_id)

	last_seq: i64 = 0
	sync.mutex_lock(&st.mu)
	st.active_channel_id = strings.clone(channel_id)
	st.has_more_by_channel[strings.clone(channel_id)] = page.has_more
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

	plist := make([dynamic]protocol.Pinned_Item, 0, len(pins))
	for p in pins {
		append(&plist, p)
	}
	if old_p, had_p := st.pins_by_channel[channel_id]; had_p {
		delete(old_p)
		st.pins_by_channel[channel_id] = plist
	} else {
		st.pins_by_channel[strings.clone(channel_id)] = plist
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

// Prepends older messages before the oldest currently loaded message sequence.
state_prepend_older_messages :: proc(st: ^Client_State, api: ^API_Client, channel_id: string, limit := 50) -> (added: int, err: string) {
	oldest_seq: i64 = 0
	sync.mutex_lock(&st.mu)
	if list, has := st.messages_by_channel[channel_id]; has && len(list) > 0 {
		oldest_seq = list[0].seq
	}
	sync.mutex_unlock(&st.mu)
	if oldest_seq <= 1 {
		return 0, ""
	}
	page, perr := api_list_messages_page(api, channel_id, before_seq = oldest_seq, limit = limit)
	if perr != "" {
		return 0, perr
	}
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	st.has_more_by_channel[channel_id] = page.has_more
	if len(page.messages) == 0 {
		bump_version_locked(st)
		return 0, ""
	}
	existing := st.messages_by_channel[channel_id]
	merged := make([dynamic]protocol.Message, 0, len(page.messages) + len(existing))
	seen := make(map[string]bool, len(existing), context.temp_allocator)
	for m in existing {
		seen[m.id] = true
	}
	for m in page.messages {
		if !(m.id in seen) {
			append(&merged, m)
			added += 1
		}
	}
	for m in existing {
		append(&merged, m)
	}
	delete(existing)
	st.messages_by_channel[channel_id] = merged
	bump_version_locked(st)
	return added, ""
}

state_load_thread :: proc(st: ^Client_State, api: ^API_Client, channel_id, thread_root_id: string) -> string {
	page, err := api_list_messages_page(api, channel_id, thread_root_id = thread_root_id, limit = 100)
	if err != "" {
		return err
	}
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	st.active_thread_root_id = strings.clone(thread_root_id)
	list := make([dynamic]protocol.Message, 0, len(page.messages))
	for m in page.messages {
		append(&list, m)
	}
	if old, had := st.thread_messages_by_root[thread_root_id]; had {
		delete(old)
		st.thread_messages_by_root[thread_root_id] = list
	} else {
		st.thread_messages_by_root[strings.clone(thread_root_id)] = list
	}
	bump_version_locked(st)
	return ""
}

// Applies a raw JSON WebSocket server frame (`{"op":"event",...}` or `{"op":"ephemeral",...}`) to Client_State.
state_apply_ws_frame :: proc(st: ^Client_State, raw_json: string) {
	Presence_Payload :: struct {
		actor_id: string `json:"actor_id"`,
		online:   bool   `json:"online"`,
	}
	Frame :: struct {
		op:       string           `json:"op"`,
		type:     string           `json:"type"`,
		actor_id: string           `json:"actor_id"`,
		online:   bool             `json:"online"`,
		payload:  Presence_Payload `json:"payload"`,
		event:    protocol.Event   `json:"event"`,
	}
	f: Frame
	if json.unmarshal(transmute([]byte)raw_json, &f, allocator = context.temp_allocator) != nil {
		return
	}
	if f.op == "ephemeral" {
		if f.type == "presence.updated" {
			aid := f.payload.actor_id if f.payload.actor_id != "" else f.actor_id
			is_on := f.payload.online if f.payload.actor_id != "" else f.online
			if aid != "" {
				sync.mutex_lock(&st.mu)
				if is_on {
					st.online_actor_ids[strings.clone(aid)] = true
				} else {
					delete_key(&st.online_actor_ids, aid)
				}
				bump_version_locked(st)
				sync.mutex_unlock(&st.mu)
			}
		}
		return
	}
	if f.op != "event" {
		return
	}
	evt := f.event

	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)

	switch evt.type {
	case "actor.status_updated":
		a: protocol.Actor
		if json.unmarshal(transmute([]byte)evt.payload_json, &a) == nil {
			for &existing in st.actors {
				if existing.id == a.id {
					existing.status_text = a.status_text
					existing.status_emoji = a.status_emoji
					break
				}
			}
			if st.has_me && st.me.id == a.id {
				st.me.status_text = a.status_text
				st.me.status_emoji = a.status_emoji
			}
			bump_version_locked(st)
		}

	case "actor.dnd_updated":
		a: protocol.Actor
		if json.unmarshal(transmute([]byte)evt.payload_json, &a) == nil {
			if st.has_me && st.me.id == a.id {
				st.dnd_until = a.dnd_until
				st.me.dnd_until = a.dnd_until
				bump_version_locked(st)
			}
		}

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
		if json.unmarshal(transmute([]byte)evt.payload_json, &msg) == nil {
			if msg.thread_root_id != "" {
				// Append to thread reply list & bump parent reply_count.
				tlist, thas := st.thread_messages_by_root[msg.thread_root_id]
				if !thas {
					tlist = make([dynamic]protocol.Message)
				}
				tdup := false
				for tm in tlist {
					if tm.id == msg.id {
						tdup = true
						break
					}
				}
				if !tdup {
					append(&tlist, msg)
					if !thas {
						st.thread_messages_by_root[strings.clone(msg.thread_root_id)] = tlist
					} else {
						st.thread_messages_by_root[msg.thread_root_id] = tlist
					}
					if clist, chas := st.messages_by_channel[msg.channel_id]; chas {
						for &cm in clist {
							if cm.id == msg.thread_root_id {
								cm.reply_count += 1
								cm.last_reply_at = msg.created_at
								break
							}
						}
					}
					bump_version_locked(st)
				}
			}
			if msg.thread_root_id == "" || msg.also_send_to_channel {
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
					is_other := !st.has_me || msg.author_id != st.me.id
					if msg.channel_id != st.active_channel_id && is_other {
						st.unread_by_channel[strings.clone(msg.channel_id)] = st.unread_by_channel[msg.channel_id] + 1
					}
					if is_other && st.notif_level_by_channel[msg.channel_id] != "muted" {
						author_name := msg.author_id
						for a in st.actors {
							if a.id == msg.author_id {
								author_name = a.display_name if a.display_name != "" else a.handle
								break
							}
						}
						st.notification_seq += 1
						st.notification_title = strings.clone(author_name)
						st.notification_body = strings.clone(msg.body)
						st.notification_channel_id = strings.clone(msg.channel_id)
					}
					bump_version_locked(st)
				}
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
