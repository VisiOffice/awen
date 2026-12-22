package server

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:pq"
import "awen:protocol"

MAX_DRAFT_EXTERNAL_REF_LEN :: 128
EXTERNAL_DRAFT_SENDING_TIMEOUT_SECS :: i64(60)

Draft_Send_Result :: struct {
	draft:   protocol.Agent_Draft `json:"draft"`,
	message: protocol.Message     `json:"message"`,
}

Draft_Only_Result :: struct {
	draft: protocol.Agent_Draft `json:"draft"`,
}

@(private)
resolve_actor_accounts_subject_locked :: proc(s: ^Store, actor: protocol.Actor, allocator := context.temp_allocator) -> string {
	if actor.kind != "human" || actor.user_id == "" {
		return ""
	}
	ws, wok := s.workspaces[actor.workspace_id]
	if !wok || strings.trim_space(ws.external_org_id) == "" {
		return ""
	}
	if u, uok := s.users[actor.user_id]; uok {
		sub := strings.trim_space(u.subject)
		if sub != "" {
			return strings.clone(sub, allocator)
		}
	}
	return ""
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

// Posts an approved draft as a normal message authored by `agent`, records approval metadata,
// persists to Postgres, appends `message.created`, and evaluates message triggers. Caller holds `s.mu`.
@(private)
post_approved_draft_message_locked :: proc(
	s: ^Store,
	ch: protocol.Channel,
	agent: protocol.Actor,
	draft: protocol.Agent_Draft,
	approved_by: string,
	final_body: string,
	edited: bool,
	now: i64,
) -> (
	msg: protocol.Message,
	msg_evt: protocol.Event,
) {
	if draft.thread_root_id != "" {
		if root, rok := s.messages[draft.thread_root_id]; rok && root.channel_id == ch.id && root.deleted_at == 0 {
			root.reply_count += 1
			root.last_reply_at = now
			s.messages[draft.thread_root_id] = root
		}
	}

	approval := protocol.Message_Approval{
		approved_by = strings.clone(approved_by),
		edited      = edited,
		draft_id    = strings.clone(draft.id),
	}
	msg = protocol.Message{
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
		internal       = draft.internal,
	}
	s.messages[msg.id] = msg
	append(&s.message_order, msg.id)

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO messages (id, seq, workspace_id, channel_id, thread_root_id, also_send_to_channel, author_id, body, client_nonce, created_at, approved_by, approval_edited, approval_draft_id, internal) VALUES ($1, $2, $3, $4, $5, false, $6, $7, NULL, $8, $9, $10, $11, $12)",
			{
				msg.id,
				fmt.tprintf("%d", msg.seq),
				msg.workspace_id,
				msg.channel_id,
				pq.opt_str(msg.thread_root_id),
				msg.author_id,
				msg.body,
				fmt.tprintf("%d", now),
				pq.opt_str(approval.approved_by),
				"true" if approval.edited else "false",
				approval.draft_id,
				"true" if msg.internal else "false",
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
	return msg, msg_evt
}

// Creates a pending draft proposed by an agent actor in a channel where it is a member.
store_create_draft :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	body: string,
	thread_root_id: string,
	explicit_proactive := false,
	delivery_mode := "awen",
	external_ref := "",
	via_hosted_runtime := false,
	internal := false,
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

	clean_mode := strings.trim_space(delivery_mode)
	if clean_mode == "" {
		clean_mode = "awen"
	}
	if clean_mode != "awen" && clean_mode != "external" {
		return {}, {}, "delivery_mode must be 'awen' or 'external'"
	}
	if clean_mode == "external" {
		prof, pok := agent_profile_get_locked(s, actor.id, context.temp_allocator)
		if via_hosted_runtime || !pok || prof.runtime != "external" {
			return {}, {}, "forbidden: external delivery_mode is only allowed for external runtime agents"
		}
	}

	clean_ext_ref := strings.trim_space(external_ref)
	if len(clean_ext_ref) > MAX_DRAFT_EXTERNAL_REF_LEN {
		return {}, {}, "external_ref must be at most 128 characters"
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
	// An internal note never leaves Awen, so it is never handed to an external agent to deliver.
	if internal && clean_mode == "external" {
		return {}, {}, "internal notes cannot use external delivery_mode"
	}
	if internal && clean_root == "" {
		return {}, {}, "internal notes are only allowed on external thread replies"
	}
	if clean_root != "" {
		root, rok := s.messages[clean_root]
		if !rok || root.channel_id != ch.id || root.deleted_at != 0 {
			return {}, {}, "thread_root_id not found in channel"
		}
		if internal {
			if _, is_ext := root.external_thread.?; !is_ext {
				return {}, {}, "internal notes are only allowed on external threads"
			}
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
		delivery_mode  = strings.clone(clean_mode),
		external_ref   = strings.clone(clean_ext_ref),
		internal       = internal,
		edited         = false,
		delivery_error = "",
		void_reason    = "",
		resolved_by    = "",
		resolved_at    = 0,
		message_id     = "",
		created_at     = now,
	}
	s.agent_drafts[draft.id] = draft

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			`INSERT INTO agent_drafts (
				id, workspace_id, channel_id, thread_root_id, agent_actor_id, body, state,
				resolved_by, resolved_at, message_id, created_at,
				delivery_mode, external_ref, edited, delivery_error, void_reason, internal
			) VALUES ($1, $2, $3, $4, $5, $6, 'pending', NULL, 0, NULL, $7, $8, $9, false, '', '', $10)`,
			{
				draft.id,
				draft.workspace_id,
				draft.channel_id,
				draft.thread_root_id,
				draft.agent_actor_id,
				draft.body,
				fmt.tprintf("%d", draft.created_at),
				draft.delivery_mode,
				draft.external_ref,
				"true" if draft.internal else "false",
			},
		)
	}

	if is_proactive {
		record_proactive_post_locked(s, actor, draft.channel_id, draft.thread_root_id, "draft", draft.id, now)
	}

	evt = append_event_locked(s, ch.workspace_id, ch.id, actor.id, "agent.draft", draft)
	return draft, evt, ""
}

// Lists active (`pending`, `sending`, or `failed`) drafts for a channel accessible to the actor,
// sorted oldest first. Sets `sending_timed_out` when a `sending` draft has exceeded 60s.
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

	now := protocol.now_unix()
	out := make([dynamic]protocol.Agent_Draft, allocator)
	for _, d in s.agent_drafts {
		if d.channel_id != channel_id || d.workspace_id != ch.workspace_id {
			continue
		}
		if d.state != "pending" && d.state != "sending" && d.state != "failed" {
			continue
		}
		item := d
		if item.state == "sending" && item.resolved_at > 0 && now - item.resolved_at >= EXTERNAL_DRAFT_SENDING_TIMEOUT_SECS {
			item.sending_timed_out = true
		}
		append(&out, item)
	}

	slice.sort_by(out[:], proc(a, b: protocol.Agent_Draft) -> bool {
		if a.created_at != b.created_at {
			return a.created_at < b.created_at
		}
		return a.id < b.id
	})
	return out[:], ""
}

// Approves and sends a pending draft.
//   - `delivery_mode == "awen"` (default): immediately posts the message authored by the agent,
//     records approval metadata, and emits `message.created` + `agent.draft_resolved`.
//   - `delivery_mode == "external"`: transitions `pending -> sending`, emits `agent.draft_updated`,
//     and enqueues a durable `draft_resolved` trigger for the owning external agent without posting
//     the final Awen message yet.
store_send_draft :: proc(
	s: ^Store,
	resolver: protocol.Actor,
	draft_id: string,
	has_edited_body: bool,
	edited_body: string,
) -> (
	res: Draft_Send_Result,
	has_message: bool,
	msg_evt: protocol.Event,
	draft_evt: protocol.Event,
	trigger_seq: i64,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	draft, ok := s.agent_drafts[draft_id]
	if !ok || draft.workspace_id != resolver.workspace_id {
		return {}, false, {}, {}, 0, "draft not found"
	}

	allowed, perm_err := can_resolve_draft_locked(s, resolver, draft, true)
	if !allowed {
		return {}, false, {}, {}, 0, perm_err
	}

	if draft.state != "pending" {
		return {}, false, {}, {}, 0, "conflict: draft already resolved"
	}

	agent, aok := s.actors[draft.agent_actor_id]
	if !aok || agent.status != "active" || agent.status == "revoked" {
		return {}, false, {}, {}, 0, "agent actor is not active"
	}
	ch, cok := s.channels[draft.channel_id]
	if !cok || ch.workspace_id != resolver.workspace_id {
		return {}, false, {}, {}, 0, "channel not found"
	}
	if ch.archived_at != 0 {
		return {}, false, {}, {}, 0, "channel is archived"
	}
	if _, agent_is_mem := s.members[member_key(ch.id, draft.agent_actor_id)]; !agent_is_mem {
		return {}, false, {}, {}, 0, "forbidden: agent is no longer a member of channel"
	}

	final_body := draft.body
	edited := false
	if has_edited_body {
		if strings.trim_space(edited_body) == "" {
			return {}, false, {}, {}, 0, "message body required"
		}
		if edited_body != draft.body {
			final_body = edited_body
			edited = true
		}
	}

	if draft.thread_root_id != "" {
		root, rok := s.messages[draft.thread_root_id]
		if !rok || root.channel_id != ch.id || root.deleted_at != 0 {
			return {}, false, {}, {}, 0, "thread_root_id not found in channel"
		}
		if draft.internal {
			if _, is_ext := root.external_thread.?; !is_ext {
				return {}, false, {}, {}, 0, "internal notes are only allowed on external threads"
			}
		}
	} else if draft.internal {
		return {}, false, {}, {}, 0, "internal notes are only allowed on external thread replies"
	}

	now := protocol.now_unix()

	// External-delivery draft: transition pending -> sending, emit agent.draft_updated,
	// and enqueue a durable `draft_resolved` trigger (bypassing daily_turn_budget).
	if draft.delivery_mode == "external" {
		if !agent_is_enabled_locked(s, draft.agent_actor_id) {
			return {}, false, {}, {}, 0, "agent is paused"
		}
		draft.state = "sending"
		draft.body = strings.clone(final_body)
		draft.edited = edited
		draft.resolved_by = strings.clone(resolver.id)
		draft.resolved_at = now
		draft.delivery_error = ""
		s.agent_drafts[draft.id] = draft

		if s.pg != nil {
			_ = pg_exec_checked(
				s.pg,
				"UPDATE agent_drafts SET body = $2, state = 'sending', edited = $3, resolved_by = $4, resolved_at = $5, delivery_error = '' WHERE id = $1",
				{
					draft.id,
					draft.body,
					"true" if draft.edited else "false",
					draft.resolved_by,
					fmt.tprintf("%d", draft.resolved_at),
				},
			)
		}

		draft_evt = append_event_locked(s, ch.workspace_id, ch.id, resolver.id, "agent.draft_updated", draft)
		resolver_sub := resolve_actor_accounts_subject_locked(s, resolver, context.temp_allocator)
		_, trig_created := enqueue_agent_trigger_locked(
			s,
			draft.agent_actor_id,
			"draft_resolved",
			ch.id,
			draft.thread_root_id,
			"",
			draft_evt.seq,
			0,
			author_id                 = resolver.id,
			now_override              = now,
			draft_id                  = draft.id,
			draft_decision            = "send",
			draft_edited              = edited,
			draft_body                = draft.body,
			external_ref              = draft.external_ref,
			resolver_actor_id         = resolver.id,
			resolver_accounts_subject = resolver_sub,
		)
		if !trig_created {
			// The agent could not be handed the decision (for example its owner is no longer
			// active), so nothing would ever move the draft out of `sending`. Mark it failed so
			// a person can see that and discard it.
			draft.state = "failed"
			draft.delivery_error = "could not hand the draft to its agent"
			s.agent_drafts[draft.id] = draft
			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"UPDATE agent_drafts SET state = 'failed', delivery_error = $2 WHERE id = $1",
					{draft.id, draft.delivery_error},
				)
			}
			draft_evt = append_event_locked(s, ch.workspace_id, ch.id, resolver.id, "agent.draft_updated", draft)
			return Draft_Send_Result{draft = draft}, false, {}, draft_evt, 0, ""
		}
		return Draft_Send_Result{draft = draft}, false, {}, draft_evt, draft_evt.seq, ""
	}

	// Standard "awen" delivery mode: post immediately as before.
	msg, m_evt := post_approved_draft_message_locked(s, ch, agent, draft, resolver.id, final_body, edited, now)

	draft.state = "edited_sent" if edited else "sent"
	draft.edited = edited
	draft.resolved_by = strings.clone(resolver.id)
	draft.resolved_at = now
	draft.message_id = strings.clone(msg.id)
	s.agent_drafts[draft.id] = draft

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE agent_drafts SET state = $2, edited = $3, resolved_by = $4, resolved_at = $5, message_id = $6 WHERE id = $1",
			{
				draft.id,
				draft.state,
				"true" if draft.edited else "false",
				draft.resolved_by,
				fmt.tprintf("%d", draft.resolved_at),
				draft.message_id,
			},
		)
	}

	draft_evt = append_event_locked(s, ch.workspace_id, ch.id, resolver.id, "agent.draft_resolved", draft)
	return Draft_Send_Result{draft = draft, message = msg}, true, m_evt, draft_evt, 0, ""
}

// Discards a pending draft (or a failed external draft) without posting any message.
// For pending external drafts, enqueues a durable `draft_resolved` trigger with `decision: "discard"`.
// Discarding a `failed` draft dismisses the error card without re-triggering the external agent.
store_discard_draft :: proc(
	s: ^Store,
	resolver: protocol.Actor,
	draft_id: string,
) -> (
	draft: protocol.Agent_Draft,
	evt: protocol.Event,
	trigger_seq: i64,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	found, ok := s.agent_drafts[draft_id]
	if !ok || found.workspace_id != resolver.workspace_id {
		return {}, {}, 0, "draft not found"
	}

	allowed, perm_err := can_resolve_draft_locked(s, resolver, found, false)
	if !allowed {
		return {}, {}, 0, perm_err
	}

	now := protocol.now_unix()
	was_pending := found.state == "pending"
	// A `sending` draft whose delivery has timed out can be discarded too, so a draft whose
	// agent never reports back does not stay stuck.
	sending_timed_out := found.state == "sending" && found.resolved_at > 0 && now - found.resolved_at >= EXTERNAL_DRAFT_SENDING_TIMEOUT_SECS
	if !was_pending && found.state != "failed" && !sending_timed_out {
		return {}, {}, 0, "conflict: draft already resolved"
	}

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

	tseq: i64 = 0
	if was_pending && found.delivery_mode == "external" {
		resolver_sub := resolve_actor_accounts_subject_locked(s, resolver, context.temp_allocator)
		_, trig_created := enqueue_agent_trigger_locked(
			s,
			found.agent_actor_id,
			"draft_resolved",
			found.channel_id,
			found.thread_root_id,
			"",
			evt.seq,
			0,
			author_id                 = resolver.id,
			now_override              = now,
			draft_id                  = found.id,
			draft_decision            = "discard",
			draft_edited              = false,
			draft_body                = "",
			external_ref              = found.external_ref,
			resolver_actor_id         = resolver.id,
			resolver_accounts_subject = resolver_sub,
		)
		if trig_created {
			tseq = evt.seq
		}
	}

	resp := found
	if ch, cok := s.channels[found.channel_id]; !cok || !can_access_channel_locked(s, resolver, ch) {
		resp.body = ""
	}
	return resp, evt, tseq, ""
}

// Reports external delivery confirmation (`sent`) or refusal (`failed`) from the owning external agent.
store_report_draft_delivery :: proc(
	s: ^Store,
	actor: protocol.Actor,
	draft_id: string,
	status: string,
	error_text: string,
) -> (
	res: Draft_Send_Result,
	has_message: bool,
	idempotent: bool,
	msg_evt: protocol.Event,
	draft_evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if actor.kind != "agent" {
		return {}, false, false, {}, {}, "forbidden: only the owning external agent can report draft delivery"
	}

	clean_status := strings.trim_space(status)
	if clean_status != "sent" && clean_status != "failed" {
		return {}, false, false, {}, {}, "status must be 'sent' or 'failed'"
	}

	draft, ok := s.agent_drafts[draft_id]
	if !ok || draft.workspace_id != actor.workspace_id {
		return {}, false, false, {}, {}, "draft not found"
	}
	if draft.agent_actor_id != actor.id {
		return {}, false, false, {}, {}, "forbidden: only the owning agent can report draft delivery"
	}
	if draft.delivery_mode != "external" {
		return {}, false, false, {}, {}, "draft is not an external-delivery draft"
	}

	if clean_status == "sent" {
		// Idempotent retry: if already sent/edited_sent, return 200 with existing {draft, message}.
		if draft.state == "sent" || draft.state == "edited_sent" {
			existing_msg: protocol.Message
			if draft.message_id != "" {
				if m, mok := s.messages[draft.message_id]; mok {
					existing_msg = m
				}
			}
			return Draft_Send_Result{draft = draft, message = existing_msg}, true, true, {}, {}, ""
		}
		if draft.state != "sending" {
			return {}, false, false, {}, {}, "conflict: draft is not in sending state"
		}

		ch, cok := s.channels[draft.channel_id]
		if !cok || ch.workspace_id != actor.workspace_id {
			return {}, false, false, {}, {}, "channel not found"
		}
		agent, aok := s.actors[draft.agent_actor_id]
		if !aok {
			return {}, false, false, {}, {}, "agent actor not found"
		}

		now := protocol.now_unix()
		msg, m_evt := post_approved_draft_message_locked(s, ch, agent, draft, draft.resolved_by, draft.body, draft.edited, now)

		draft.state = "edited_sent" if draft.edited else "sent"
		draft.message_id = strings.clone(msg.id)
		draft.delivery_error = ""
		s.agent_drafts[draft.id] = draft

		if s.pg != nil {
			_ = pg_exec_checked(
				s.pg,
				"UPDATE agent_drafts SET state = $2, message_id = $3, delivery_error = '' WHERE id = $1",
				{draft.id, draft.state, draft.message_id},
			)
		}

		draft_evt = append_event_locked(s, ch.workspace_id, ch.id, actor.id, "agent.draft_resolved", draft)
		return Draft_Send_Result{draft = draft, message = msg}, true, false, m_evt, draft_evt, ""
	}

	// status == "failed"
	if draft.state != "sending" {
		return {}, false, false, {}, {}, "conflict: draft is not in sending state"
	}

	clean_err := strings.trim_space(error_text)
	if clean_err == "" {
		clean_err = "External delivery failed"
	}
	draft.state = "failed"
	draft.delivery_error = strings.clone(clean_err)
	s.agent_drafts[draft.id] = draft

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE agent_drafts SET state = 'failed', delivery_error = $2 WHERE id = $1",
			{draft.id, draft.delivery_error},
		)
	}

	draft_evt = append_event_locked(s, draft.workspace_id, draft.channel_id, actor.id, "agent.draft_updated", draft)
	return Draft_Send_Result{draft = draft}, false, false, {}, draft_evt, ""
}

// Voids a pending draft from the owning agent (e.g., when external state changed and the draft is stale).
// Idempotent when already voided; returns 409 conflict if already sending/sent/discarded/failed.
store_void_draft :: proc(
	s: ^Store,
	actor: protocol.Actor,
	draft_id: string,
	reason: string,
) -> (
	draft: protocol.Agent_Draft,
	evt: protocol.Event,
	idempotent: bool,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if actor.kind != "agent" {
		return {}, {}, false, "forbidden: only the owning agent can void a draft"
	}

	found, ok := s.agent_drafts[draft_id]
	if !ok || found.workspace_id != actor.workspace_id {
		return {}, {}, false, "draft not found"
	}
	if found.agent_actor_id != actor.id {
		return {}, {}, false, "forbidden: only the owning agent can void a draft"
	}
	if found.state == "voided" {
		return found, {}, true, ""
	}
	if found.state != "pending" {
		return {}, {}, false, "conflict: draft can only be voided while pending"
	}

	now := protocol.now_unix()
	found.state = "voided"
	found.void_reason = strings.clone(strings.trim_space(reason))
	found.resolved_by = strings.clone(actor.id)
	found.resolved_at = now
	s.agent_drafts[draft_id] = found

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE agent_drafts SET state = 'voided', void_reason = $2, resolved_by = $3, resolved_at = $4 WHERE id = $1",
			{found.id, found.void_reason, found.resolved_by, fmt.tprintf("%d", found.resolved_at)},
		)
	}

	evt = append_event_locked(s, found.workspace_id, found.channel_id, actor.id, "agent.draft_resolved", found)
	return found, evt, false, ""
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

// Handles:
//   POST /v1/agents/me/drafts (and /v1/agents/:id/drafts when :id matches caller)
//   POST /v1/agents/me/drafts/:draft_id/delivery (and /v1/agents/:id/drafts/:draft_id/delivery)
//   POST /v1/agents/me/drafts/:draft_id/void (and /v1/agents/:id/drafts/:draft_id/void)
@(private)
handle_agent_drafts_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string, via_hosted_runtime := false) -> Http_Response {
	target := segs[2]
	if target != "me" && target != actor.id {
		return json_error(403, "forbidden: cannot manage drafts for another agent")
	}

	if len(segs) == 4 && segs[3] == "drafts" && req.method == "POST" {
		if resp, blocked := check_actor_rate_limit(srv, actor.id, "post", srv.cfg.rate_limit.post_per_min); blocked {
			return resp
		}
		Body :: struct {
			channel_id:     string `json:"channel_id"`,
			body:           string `json:"body"`,
			thread_root_id: string `json:"thread_root_id"`,
			proactive:      bool   `json:"proactive"`,
			delivery_mode:  string `json:"delivery_mode"`,
			external_ref:   string `json:"external_ref"`,
			internal:       bool   `json:"internal"`,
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
			b.delivery_mode,
			b.external_ref,
			via_hosted_runtime,
			b.internal,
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

	if len(segs) == 6 && segs[3] == "drafts" && req.method == "POST" {
		draft_id := segs[4]
		action := segs[5]

		switch action {
		case "delivery":
			Body :: struct {
				status: string `json:"status"`,
				error:  string `json:"error"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			res, has_msg, idempotent, msg_evt, draft_evt, serr := store_report_draft_delivery(&srv.store, actor, draft_id, b.status, b.error)
			if serr != "" {
				return json_error(draft_error_status(serr), serr)
			}
			if !idempotent {
				if has_msg {
					hub_broadcast_event_to_channel_members(srv, msg_evt)
					server_notify_triggers_for_seq(srv, msg_evt.seq)
					push_dispatch_message_wake(srv, res.message)
					unfurl_dispatch_message(srv, res.message)
				}
				hub_broadcast_event_to_channel_members(srv, draft_evt)
			}
			if has_msg {
				return json_response(200, res)
			}
			return json_response(200, Draft_Only_Result{draft = res.draft})

		case "void":
			reason := ""
			trimmed_req := strings.trim_space(req.body)
			if len(trimmed_req) > 0 {
				Body :: struct {
					reason: string `json:"reason"`,
				}
				b: Body
				if err := json.unmarshal(transmute([]byte)trimmed_req, &b, allocator = context.temp_allocator); err != nil {
					return json_error(400, "invalid JSON body")
				}
				reason = b.reason
			}
			draft, evt, idempotent, serr := store_void_draft(&srv.store, actor, draft_id, reason)
			if serr != "" {
				return json_error(draft_error_status(serr), serr)
			}
			if !idempotent {
				hub_broadcast_event_to_channel_members(srv, evt)
			}
			return json_response(200, Draft_Only_Result{draft = draft})
		}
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

		res, has_msg, msg_evt, draft_evt, trigger_seq, serr := store_send_draft(&srv.store, actor, draft_id, has_edited_body, edited_body)
		if serr != "" {
			return json_error(draft_error_status(serr), serr)
		}
		if has_msg {
			hub_broadcast_event_to_channel_members(srv, msg_evt)
			server_notify_triggers_for_seq(srv, msg_evt.seq)
			push_dispatch_message_wake(srv, res.message)
			unfurl_dispatch_message(srv, res.message)
			hub_broadcast_event_to_channel_members(srv, draft_evt)
			return json_response(200, res)
		}
		hub_broadcast_event_to_channel_members(srv, draft_evt)
		if trigger_seq > 0 {
			server_notify_triggers_for_seq(srv, trigger_seq)
		}
		return json_response(200, Draft_Only_Result{draft = res.draft})

	case "discard":
		draft, evt, trigger_seq, serr := store_discard_draft(&srv.store, actor, draft_id)
		if serr != "" {
			return json_error(draft_error_status(serr), serr)
		}
		hub_broadcast_event_to_channel_members(srv, evt)
		if trigger_seq > 0 {
			server_notify_triggers_for_seq(srv, trigger_seq)
		}
		return json_response(200, draft)
	}

	return json_error(404, "not found")
}
