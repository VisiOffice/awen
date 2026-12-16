package server

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import "awen:protocol"

// Lists pending (undelivered) reminders for the actor in their workspace, sorted earliest first.
store_list_reminders :: proc(
	s: ^Store,
	actor: protocol.Actor,
	allocator := context.temp_allocator,
) -> []protocol.Reminder {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	out := make([dynamic]protocol.Reminder, allocator)
	for _, rem in s.reminders {
		if rem.actor_id != actor.id || rem.workspace_id != actor.workspace_id || rem.delivered_at != 0 {
			continue
		}
		append(&out, rem)
	}

	slice.sort_by(out[:], proc(a, b: protocol.Reminder) -> bool {
		if a.remind_at != b.remind_at {
			return a.remind_at < b.remind_at
		}
		if a.created_at != b.created_at {
			return a.created_at < b.created_at
		}
		return a.id < b.id
	})
	return out[:]
}

// Creates a new reminder for the actor and persists it to PostgreSQL if enabled.
store_create_reminder :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	text: string,
	remind_at: i64,
) -> (
	rem: protocol.Reminder,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	clean_text := strings.trim_space(text)
	if clean_text == "" {
		return {}, "reminder text required"
	}
	if remind_at <= 0 {
		return {}, "remind_at must be a positive unix timestamp"
	}
	clean_ch := strings.trim_space(channel_id)
	if clean_ch != "" {
		ch, ok := s.channels[clean_ch]
		if !ok || !can_access_channel_locked(s, actor, ch) {
			return {}, "channel not found"
		}
	}

	now := protocol.now_unix()
	rem = protocol.Reminder{
		id           = protocol.new_id("rem"),
		workspace_id = strings.clone(actor.workspace_id),
		channel_id   = strings.clone(clean_ch),
		actor_id     = strings.clone(actor.id),
		text         = strings.clone(clean_text),
		remind_at    = remind_at,
		delivered_at = 0,
		created_at   = now,
	}
	s.reminders[rem.id] = rem

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO reminders (id, workspace_id, channel_id, actor_id, text, remind_at, delivered_at, created_at) VALUES ($1, $2, $3, $4, $5, $6, 0, $7)",
			{
				rem.id,
				rem.workspace_id,
				rem.channel_id,
				rem.actor_id,
				rem.text,
				fmt.tprintf("%d", rem.remind_at),
				fmt.tprintf("%d", rem.created_at),
			},
		)
	}
	return rem, ""
}

// Deletes/cancels a pending reminder belonging to the actor.
store_delete_reminder :: proc(
	s: ^Store,
	actor: protocol.Actor,
	reminder_id: string,
) -> bool {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	rem, exists := s.reminders[reminder_id]
	if !exists || rem.actor_id != actor.id || rem.workspace_id != actor.workspace_id || rem.delivered_at != 0 {
		return false
	}
	delete_key(&s.reminders, reminder_id)

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"DELETE FROM reminders WHERE id = $1 AND actor_id = $2",
			{reminder_id, actor.id},
		)
	}
	return true
}

// Lists pending (unsent, uncanceled) scheduled messages for the actor, sorted earliest first.
store_list_scheduled_messages :: proc(
	s: ^Store,
	actor: protocol.Actor,
	allocator := context.temp_allocator,
) -> []protocol.Scheduled_Message {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	out := make([dynamic]protocol.Scheduled_Message, allocator)
	for _, sm in s.scheduled_messages {
		if sm.author_id != actor.id || sm.workspace_id != actor.workspace_id || sm.sent_at != 0 || sm.canceled_at != 0 {
			continue
		}
		append(&out, sm)
	}

	slice.sort_by(out[:], proc(a, b: protocol.Scheduled_Message) -> bool {
		if a.send_at != b.send_at {
			return a.send_at < b.send_at
		}
		if a.created_at != b.created_at {
			return a.created_at < b.created_at
		}
		return a.id < b.id
	})
	return out[:]
}

// Creates a scheduled message in an accessible channel and persists it to PostgreSQL if enabled.
store_create_scheduled_message :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	body: string,
	thread_root_id: string,
	send_at: i64,
) -> (
	sm: protocol.Scheduled_Message,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, actor, ch) {
		return {}, "channel not found"
	}
	clean_body := strings.trim_space(body)
	if clean_body == "" {
		return {}, "message body required"
	}
	if send_at <= 0 {
		return {}, "send_at must be a positive unix timestamp"
	}
	clean_root := strings.trim_space(thread_root_id)
	if clean_root != "" {
		root, rok := s.messages[clean_root]
		if !rok || root.channel_id != channel_id || root.deleted_at != 0 {
			return {}, "thread_root_id not found in channel"
		}
	}

	now := protocol.now_unix()
	sm = protocol.Scheduled_Message{
		id             = protocol.new_id("sch"),
		workspace_id   = strings.clone(ch.workspace_id),
		channel_id     = strings.clone(ch.id),
		thread_root_id = strings.clone(clean_root),
		author_id      = strings.clone(actor.id),
		body           = strings.clone(clean_body),
		send_at        = send_at,
		sent_at        = 0,
		canceled_at    = 0,
		created_at     = now,
	}
	s.scheduled_messages[sm.id] = sm

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO scheduled_messages (id, workspace_id, channel_id, thread_root_id, author_id, body, send_at, sent_at, canceled_at, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7, 0, 0, $8)",
			{
				sm.id,
				sm.workspace_id,
				sm.channel_id,
				sm.thread_root_id,
				sm.author_id,
				sm.body,
				fmt.tprintf("%d", sm.send_at),
				fmt.tprintf("%d", sm.created_at),
			},
		)
	}
	return sm, ""
}

// Cancels a pending scheduled message authored by the actor.
store_cancel_scheduled_message :: proc(
	s: ^Store,
	actor: protocol.Actor,
	scheduled_id: string,
) -> bool {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	sm, exists := s.scheduled_messages[scheduled_id]
	if !exists || sm.author_id != actor.id || sm.workspace_id != actor.workspace_id || sm.sent_at != 0 || sm.canceled_at != 0 {
		return false
	}

	now := protocol.now_unix()
	sm.canceled_at = now
	s.scheduled_messages[scheduled_id] = sm

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE scheduled_messages SET canceled_at = $2 WHERE id = $1 AND author_id = $3",
			{scheduled_id, fmt.tprintf("%d", now), actor.id},
		)
	}
	return true
}

@(private)
hub_broadcast_event_to_actor :: proc(h: ^Hub, evt: protocol.Event, target_actor_id: string) {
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
		if c.closed || c.workspace_id != evt.workspace_id || c.actor_id != target_actor_id {
			continue
		}
		append(&targets, c)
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

// Delivers all due scheduled messages (posting them to their channels + broadcasting + push wake)
// and all due reminders (emitting reminder.triggered events to the target actor), marking them delivered.
// Callable from both the background ticker loop and directly from unit tests.
server_deliver_due_scheduled :: proc(srv: ^Server) -> (delivered_messages: int, delivered_reminders: int) {
	now := protocol.now_unix()

	Due_Scheduled :: struct {
		sm:     protocol.Scheduled_Message,
		author: protocol.Actor,
	}
	Due_Reminder :: struct {
		rem: protocol.Reminder,
		evt: protocol.Event,
	}

	due_msgs := make([dynamic]Due_Scheduled, context.temp_allocator)
	due_rems := make([dynamic]Due_Reminder, context.temp_allocator)

	// Claim due items atomically under store lock so concurrent ticks cannot double-deliver.
	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)

		raw_msgs := make([dynamic]protocol.Scheduled_Message, context.temp_allocator)
		for _, sm in srv.store.scheduled_messages {
			if sm.sent_at == 0 && sm.canceled_at == 0 && sm.send_at <= now {
				append(&raw_msgs, sm)
			}
		}
		slice.sort_by(raw_msgs[:], proc(a, b: protocol.Scheduled_Message) -> bool {
			if a.send_at != b.send_at {
				return a.send_at < b.send_at
			}
			if a.created_at != b.created_at {
				return a.created_at < b.created_at
			}
			return a.id < b.id
		})

		for sm in raw_msgs {
			updated := sm
			updated.sent_at = now
			srv.store.scheduled_messages[sm.id] = updated
			if srv.store.pg != nil {
				_ = pg_exec_checked(
					srv.store.pg,
					"UPDATE scheduled_messages SET sent_at = $2 WHERE id = $1",
					{sm.id, fmt.tprintf("%d", now)},
				)
			}
			if author, aok := srv.store.actors[sm.author_id]; aok && author.status == "active" {
				append(&due_msgs, Due_Scheduled{sm = updated, author = author})
			}
		}

		raw_rems := make([dynamic]protocol.Reminder, context.temp_allocator)
		for _, rem in srv.store.reminders {
			if rem.delivered_at == 0 && rem.remind_at <= now {
				append(&raw_rems, rem)
			}
		}
		slice.sort_by(raw_rems[:], proc(a, b: protocol.Reminder) -> bool {
			if a.remind_at != b.remind_at {
				return a.remind_at < b.remind_at
			}
			if a.created_at != b.created_at {
				return a.created_at < b.created_at
			}
			return a.id < b.id
		})

		for rem in raw_rems {
			updated := rem
			updated.delivered_at = now
			srv.store.reminders[rem.id] = updated
			if srv.store.pg != nil {
				_ = pg_exec_checked(
					srv.store.pg,
					"UPDATE reminders SET delivered_at = $2 WHERE id = $1",
					{rem.id, fmt.tprintf("%d", now)},
				)
			}
			evt := append_event_locked(
				&srv.store,
				updated.workspace_id,
				updated.channel_id,
				updated.actor_id,
				"reminder.triggered",
				updated,
			)
			append(&due_rems, Due_Reminder{rem = updated, evt = evt})
		}
	}

	// Deliver claimed scheduled messages into their target channels.
	for item in due_msgs {
		nonce := fmt.tprintf("sched:%s", item.sm.id)
		msg, evt, dup, err := store_post_message(
			&srv.store,
			item.author,
			item.sm.channel_id,
			item.sm.body,
			item.sm.thread_root_id,
			nonce,
			nil,
			srv.cfg.s3,
			false,
		)
		if err == "" && !dup {
			hub_broadcast_event(&srv.hub, evt)
			server_notify_triggers_for_seq(srv, evt.seq)
			push_dispatch_message_wake(srv, msg)
			delivered_messages += 1
		}
	}

	// Broadcast triggered reminders to the target actor's connected WebSocket sessions.
	for item in due_rems {
		hub_broadcast_event_to_actor(&srv.hub, item.evt, item.rem.actor_id)
		delivered_reminders += 1
	}

	return delivered_messages, delivered_reminders
}

// Lightweight background ticker waking every 2 seconds while the server is running.
@(private)
schedule_delivery_loop :: proc(srv: ^Server) {
	for sync.atomic_load(&srv.running) {
		for step := 0; step < 10 && sync.atomic_load(&srv.running); step += 1 {
			time.sleep(200 * time.Millisecond)
			if step == 4 && sync.atomic_load(&srv.running) {
				_ = server_flush_proactive_activity(srv)
			}
		}
		if !sync.atomic_load(&srv.running) {
			break
		}
		_, _ = server_deliver_due_scheduled(srv)
		_ = server_expire_stale_agent_statuses(srv)
		_ = server_expire_stale_agent_clients(srv)
		_ = server_deliver_due_automations(srv)
		_ = server_requeue_expired_triggers(srv)
		_ = server_flush_proactive_activity(srv)
		_ = server_expire_stale_suggestions(srv)
		free_all(context.temp_allocator)
	}
}
