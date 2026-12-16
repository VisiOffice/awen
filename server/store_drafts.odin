package server

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:pq"
import "awen:protocol"

Draft_Send_Result :: struct {
	draft:   protocol.Agent_Draft `json:"draft"`,
	message: protocol.Message     `json:"message"`,
}

@(private)
can_resolve_draft_locked :: proc(
	s: ^Store,
	resolver: protocol.Actor,
	draft: protocol.Agent_Draft,
	require_channel_access: bool,
) -> (
	ok: bool,
	err_msg: string,
) {
	if resolver.kind != "human" {
		return false, "forbidden: only human actors can resolve drafts"
	}
	agent, aok := s.actors[draft.agent_actor_id]
	ch, cok := s.channels[draft.channel_id]

	is_owner := aok && agent.owner_actor_id != "" && resolver.id == agent.owner_actor_id
	is_member := cok && can_access_channel_locked(s, resolver, ch)

	if require_channel_access && !is_member {
		return false, "forbidden: channel access required to send draft"
	}

	// TODO(#52): When agent profiles support a per-agent "owner_only" draft approval policy,
	// check the agent profile here and restrict resolution to is_owner when enabled.
	if !is_owner && !is_member {
		return false, "forbidden: only the agent owner or channel members can resolve drafts"
	}
	return true, ""
}

// Creates a pending draft proposed by an agent actor in a channel where it is a member.
store_create_draft :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	body: string,
	thread_root_id: string,
	explicit_proactive := false,
) -> (
	draft: protocol.Agent_Draft,
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if actor.kind != "agent" {
		return {}, {}, "forbidden: only agent actors can create drafts"
	}
	if !agent_is_enabled_locked(s, actor.id) {
		return {}, {}, "agent is paused"
	}

	clean_ch := strings.trim_space(channel_id)
	if clean_ch == "" {
		return {}, {}, "channel_id is required"
	}
	ch, ok := s.channels[clean_ch]
	if !ok || ch.workspace_id != actor.workspace_id {
		return {}, {}, "channel not found"
	}
	if _, is_mem := s.members[member_key(ch.id, actor.id)]; !is_mem {
		return {}, {}, "forbidden: agent is not a member of channel"
	}
	if ch.archived_at != 0 {
		return {}, {}, "channel is archived"
	}

	if strings.trim_space(body) == "" {
		return {}, {}, "draft body required"
	}

	clean_root := strings.trim_space(thread_root_id)
	if clean_root != "" {
		root, rok := s.messages[clean_root]
		if !rok || root.channel_id != ch.id || root.deleted_at != 0 {
			return {}, {}, "thread_root_id not found in channel"
		}
	}

	now := protocol.now_unix()
	is_proactive, pro_err := check_proactive_post_allowed_locked(s, actor, ch.id, explicit_proactive, now, for_draft = true)
	if pro_err != "" {
		return {}, {}, pro_err
	}

	draft = protocol.Agent_Draft{
		id             = protocol.new_id("drf"),
		workspace_id   = strings.clone(ch.workspace_id),
		channel_id     = strings.clone(ch.id),
		thread_root_id = strings.clone(clean_root),
		agent_actor_id = strings.clone(actor.id),
		body           = strings.clone(body),
		state          = "pending",
		resolved_by    = "",
		resolved_at    = 0,
		message_id     = "",
		created_at     = now,
	}
	s.agent_drafts[draft.id] = draft

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO agent_drafts (id, workspace_id, channel_id, thread_root_id, agent_actor_id, body, state, resolved_by, resolved_at, message_id, created_at) VALUES ($1, $2, $3, $4, $5, $6, 'pending', NULL, 0, NULL, $7)",
			{
				draft.id,
				draft.workspace_id,
				draft.channel_id,
				draft.thread_root_id,
				draft.agent_actor_id,
				draft.body,
				fmt.tprintf("%d", draft.created_at),
			},
		)
	}

	if is_proactive {
		record_proactive_post_locked(s, actor, draft.channel_id, draft.thread_root_id, "draft", draft.id, now)
	}

	evt = append_event_locked(s, ch.workspace_id, ch.id, actor.id, "agent.draft", draft)
	return draft, evt, ""
}

// Lists pending drafts for a channel accessible to the actor, sorted oldest first.
store_list_channel_drafts :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	allocator := context.temp_allocator,
) -> (
	drafts: []protocol.Agent_Draft,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, actor, ch) {
		return nil, "channel not found"
	}

	out := make([dynamic]protocol.Agent_Draft, allocator)
	for _, d in s.agent_drafts {
		if d.channel_id != channel_id || d.workspace_id != ch.workspace_id || d.state != "pending" {
			continue
		}
		append(&out, d)
	}

	slice.sort_by(out[:], proc(a, b: protocol.Agent_Draft) -> bool {
		if a.created_at != b.created_at {
			return a.created_at < b.created_at
		}
		return a.id < b.id
	})
	return out[:], ""
}

// Approves and sends a pending draft as a normal message authored by the agent,
// recording approval metadata (approved_by, edited, draft_id).
store_send_draft :: proc(
	s: ^Store,
	resolver: protocol.Actor,
	draft_id: string,
	has_edited_body: bool,
	edited_body: string,
) -> (
	res: Draft_Send_Result,
	msg_evt: protocol.Event,
	resolved_evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	draft, ok := s.agent_drafts[draft_id]
	if !ok || draft.workspace_id != resolver.workspace_id {
		return {}, {}, {}, "draft not found"
	}

	allowed, perm_err := can_resolve_draft_locked(s, resolver, draft, true)
	if !allowed {
		return {}, {}, {}, perm_err
	}

	if draft.state != "pending" {
		return {}, {}, {}, "conflict: draft already resolved"
	}

	agent, aok := s.actors[draft.agent_actor_id]
	if !aok || agent.status != "active" || agent.status == "revoked" {
		return {}, {}, {}, "agent actor is not active"
	}
	ch, cok := s.channels[draft.channel_id]
	if !cok || ch.workspace_id != resolver.workspace_id {
		return {}, {}, {}, "channel not found"
	}
	if ch.archived_at != 0 {
		return {}, {}, {}, "channel is archived"
	}
	if _, agent_is_mem := s.members[member_key(ch.id, draft.agent_actor_id)]; !agent_is_mem {
		return {}, {}, {}, "forbidden: agent is no longer a member of channel"
	}

	final_body := draft.body
	edited := false
	if has_edited_body {
		if strings.trim_space(edited_body) == "" {
			return {}, {}, {}, "message body required"
		}
		if edited_body != draft.body {
			final_body = edited_body
			edited = true
		}
	}

	if draft.thread_root_id != "" {
		root, rok := s.messages[draft.thread_root_id]
		if !rok || root.channel_id != ch.id || root.deleted_at != 0 {
			return {}, {}, {}, "thread_root_id not found in channel"
		}
	}

	now := protocol.now_unix()
	if draft.thread_root_id != "" {
		root := s.messages[draft.thread_root_id]
		root.reply_count += 1
		root.last_reply_at = now
		s.messages[draft.thread_root_id] = root
	}

	approval := protocol.Message_Approval{
		approved_by = strings.clone(resolver.id),
		edited      = edited,
		draft_id    = strings.clone(draft.id),
	}
	msg := protocol.Message{
		id             = protocol.new_id("msg"),
		seq            = s.next_seq,
		workspace_id   = strings.clone(ch.workspace_id),
		channel_id     = strings.clone(ch.id),
		thread_root_id = strings.clone(draft.thread_root_id),
		author_id      = strings.clone(agent.id),
		body           = strings.clone(final_body),
		reply_count    = 0,
		created_at     = now,
		approval       = approval,
		proactive      = proactive_draft_locked(s, draft.id),
	}
	s.messages[msg.id] = msg
	append(&s.message_order, msg.id)

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO messages (id, seq, workspace_id, channel_id, thread_root_id, also_send_to_channel, author_id, body, client_nonce, created_at, approved_by, approval_edited, approval_draft_id) VALUES ($1, $2, $3, $4, $5, false, $6, $7, NULL, $8, $9, $10, $11)",
			{
				msg.id,
				fmt.tprintf("%d", msg.seq),
				msg.workspace_id,
				msg.channel_id,
				pq.opt_str(msg.thread_root_id),
				msg.author_id,
				msg.body,
				fmt.tprintf("%d", now),
				approval.approved_by,
				"true" if approval.edited else "false",
				approval.draft_id,
			},
		)
		if draft.thread_root_id != "" {
			_ = pg_exec_checked(
				s.pg,
				"UPDATE messages SET reply_count = reply_count + 1, last_reply_at = $2 WHERE id = $1",
				{draft.thread_root_id, fmt.tprintf("%d", now)},
			)
		}
	}

	msg_evt = append_event_locked(s, ch.workspace_id, ch.id, agent.id, "message.created", msg)
	evaluate_message_triggers_locked(s, msg, msg_evt.seq)

	draft.state = "edited_sent" if edited else "sent"
	draft.resolved_by = strings.clone(resolver.id)
	draft.resolved_at = now
	draft.message_id = strings.clone(msg.id)
	s.agent_drafts[draft.id] = draft

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE agent_drafts SET state = $2, resolved_by = $3, resolved_at = $4, message_id = $5 WHERE id = $1",
			{draft.id, draft.state, draft.resolved_by, fmt.tprintf("%d", draft.resolved_at), draft.message_id},
		)
	}

	resolved_evt = append_event_locked(s, ch.workspace_id, ch.id, resolver.id, "agent.draft_resolved", draft)
	return Draft_Send_Result{draft = draft, message = msg}, msg_evt, resolved_evt, ""
}

// Discards a pending draft without posting any message.
store_discard_draft :: proc(
	s: ^Store,
	resolver: protocol.Actor,
	draft_id: string,
) -> (
	draft: protocol.Agent_Draft,
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	found, ok := s.agent_drafts[draft_id]
	if !ok || found.workspace_id != resolver.workspace_id {
		return {}, {}, "draft not found"
	}

	allowed, perm_err := can_resolve_draft_locked(s, resolver, found, false)
	if !allowed {
		return {}, {}, perm_err
	}

	if found.state != "pending" {
		return {}, {}, "conflict: draft already resolved"
	}

	now := protocol.now_unix()
	found.state = "discarded"
	found.resolved_by = strings.clone(resolver.id)
	found.resolved_at = now
	s.agent_drafts[draft_id] = found

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE agent_drafts SET state = 'discarded', resolved_by = $2, resolved_at = $3 WHERE id = $1",
			{found.id, found.resolved_by, fmt.tprintf("%d", found.resolved_at)},
		)
	}

	evt = append_event_locked(s, found.workspace_id, found.channel_id, resolver.id, "agent.draft_resolved", found)
	resp := found
	if ch, cok := s.channels[found.channel_id]; !cok || !can_access_channel_locked(s, resolver, ch) {
		resp.body = ""
	}
	return resp, evt, ""
}

// Broadcasts a channel-scoped event strictly to connected WebSocket clients who are members of that channel.
@(private)
hub_broadcast_event_to_channel_members :: proc(srv: ^Server, evt: protocol.Event) {
	Envelope :: struct {
		op:    string         `json:"op"`,
		event: protocol.Event `json:"event"`,
	}
	data, err := json.marshal(Envelope{op = "event", event = evt}, allocator = context.temp_allocator)
	if err != nil {
		return
	}
	frame := protocol.encode_ws_frame(.Text, data, nil, context.temp_allocator)

	is_public := false
	allowed_actors := make(map[string]bool, 16, context.temp_allocator)
	{
		sync.mutex_lock(&srv.store.mu)
		if ch, ok := srv.store.channels[evt.channel_id]; ok && ch.workspace_id == evt.workspace_id {
			if ch.kind == "public" {
				is_public = true
			} else {
				for _, cm in srv.store.members {
					if cm.channel_id == evt.channel_id {
						allowed_actors[cm.actor_id] = true
					}
				}
			}
		}
		sync.mutex_unlock(&srv.store.mu)
	}

	sync.mutex_lock(&srv.hub.mu)
	targets := make([dynamic]^Ws_Client, context.temp_allocator)
	for _, c in srv.hub.clients {
		if c.closed || c.workspace_id != evt.workspace_id {
			continue
		}
		if !is_public && !(c.actor_id in allowed_actors) {
			continue
		}
		if evt.channel_id == "" || len(c.channels) == 0 || (evt.channel_id in c.channels) {
			sync.atomic_add(&c.refs, 1)
			append(&targets, c)
		}
	}
	sync.mutex_unlock(&srv.hub.mu)

	for c in targets {
		sync.mutex_lock(&c.send_mu)
		if !c.closed {
			_ = protocol.send_all(c.sock, frame)
		}
		sync.mutex_unlock(&c.send_mu)
		ws_client_release(c)
	}
}

@(private)
draft_error_status :: proc(serr: string) -> int {
	if strings.has_prefix(serr, "forbidden") {
		return 403
	}
	if strings.has_prefix(serr, "rate_limit") {
		return 429
	}
	if strings.has_prefix(serr, "conflict") || serr == "agent is paused" {
		return 409
	}
	if strings.contains(serr, "not found") {
		return 404
	}
	return 400
}

// Handles POST /v1/agents/me/drafts (and POST /v1/agents/:id/drafts when :id matches caller).
@(private)
handle_agent_drafts_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string, via_hosted_runtime := false) -> Http_Response {
	if len(segs) == 4 && segs[3] == "drafts" && req.method == "POST" {
		target := segs[2]
		if target != "me" && target != actor.id {
			return json_error(403, "forbidden: cannot create draft for another agent")
		}
		if resp, blocked := check_actor_rate_limit(srv, actor.id, "post", srv.cfg.rate_limit.post_per_min); blocked {
			return resp
		}
		Body :: struct {
			channel_id:     string `json:"channel_id"`,
			body:           string `json:"body"`,
			thread_root_id: string `json:"thread_root_id"`,
			proactive:      bool   `json:"proactive"`,
		}
		b: Body
		if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
			return json_error(400, "invalid JSON body")
		}
		draft, evt, serr := store_create_draft(
			&srv.store,
			actor,
			b.channel_id,
			b.body,
			b.thread_root_id,
			b.proactive || request_has_proactive_header(req),
		)
		if serr != "" {
			return json_error(draft_error_status(serr), serr)
		}
		if via_hosted_runtime {
			audit_runtime_draft_create(srv, actor, draft)
		}
		hub_broadcast_event_to_channel_members(srv, evt)
		return json_response(201, draft)
	}
	return json_error(404, "not found")
}

// Handles POST /v1/drafts/:id/send and POST /v1/drafts/:id/discard.
@(private)
handle_drafts_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	if len(segs) != 4 || req.method != "POST" {
		return json_error(404, "not found")
	}
	draft_id := segs[2]
	action := segs[3]

	switch action {
	case "send":
		has_edited_body := false
		edited_body := ""
		trimmed_req := strings.trim_space(req.body)
		if len(trimmed_req) > 0 {
			val, perr := json.parse(transmute([]byte)trimmed_req, allocator = context.temp_allocator)
			if perr != .None {
				return json_error(400, "invalid JSON body")
			}
			obj, is_obj := val.(json.Object)
			if !is_obj {
				return json_error(400, "JSON object expected")
			}
			if bv, has_b := obj["body"]; has_b {
				if bs, sok := bv.(json.String); sok {
					has_edited_body = true
					edited_body = bs
				} else if _, is_null := bv.(json.Null); !is_null {
					return json_error(400, "body must be a string")
				}
			}
		}

		res, msg_evt, resolved_evt, serr := store_send_draft(&srv.store, actor, draft_id, has_edited_body, edited_body)
		if serr != "" {
			return json_error(draft_error_status(serr), serr)
		}
		hub_broadcast_event_to_channel_members(srv, msg_evt)
		server_notify_triggers_for_seq(srv, msg_evt.seq)
		push_dispatch_message_wake(srv, res.message)
		unfurl_dispatch_message(srv, res.message)
		hub_broadcast_event_to_channel_members(srv, resolved_evt)
		return json_response(200, res)

	case "discard":
		draft, evt, serr := store_discard_draft(&srv.store, actor, draft_id)
		if serr != "" {
			return json_error(draft_error_status(serr), serr)
		}
		hub_broadcast_event_to_channel_members(srv, evt)
		return json_response(200, draft)
	}

	return json_error(404, "not found")
}
