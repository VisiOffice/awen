package server

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

import "awen:pq"
import "awen:protocol"

// Durable agent trigger inbox (#62): shared by hosted runtime (#53) and external agents (#58).
// All trigger eligibility rules (explicit channel membership, enabled profile, no self-triggers,
// per-thread agent-to-agent hop limit, per-(agent, message) dedup, daily_turn_budget) are
// enforced in a single place (`enqueue_agent_trigger_locked`).

DEFAULT_TRIGGER_MAX_HOPS :: i32(3)
DEFAULT_TRIGGER_CLAIM_TIMEOUT_SECS :: i64(120)
MAX_TRIGGER_WAIT_SECS :: i64(60)
TRIGGER_THREAD_CONTEXT_MAX_MESSAGES :: 50
TRIGGER_THREAD_CONTEXT_MAX_BYTES :: 32 * 1024
TRIGGER_RECENT_CONTEXT_MAX_MESSAGES :: 20
TRIGGER_RECENT_CONTEXT_MAX_BYTES :: 16 * 1024

// Condition-variable wakeup primitive for HTTP long-polling (`GET /v1/agents/me/triggers?wait=N`).
// Uses its own mutex so long-pollers never hold `Store.mu` while sleeping.
Trigger_Notifier :: struct {
	mu:   sync.Mutex,
	cond: sync.Cond,
	gen:  u64,
}

trigger_notifier_wake :: proc(n: ^Trigger_Notifier) {
	sync.mutex_lock(&n.mu)
	n.gen += 1
	sync.cond_broadcast(&n.cond)
	sync.mutex_unlock(&n.mu)
}

@(private)
trigger_notifier_gen :: proc(n: ^Trigger_Notifier) -> u64 {
	sync.mutex_lock(&n.mu)
	g := n.gen
	sync.mutex_unlock(&n.mu)
	return g
}

@(private)
trigger_notifier_wait :: proc(n: ^Trigger_Notifier, srv: ^Server, seen_gen: u64, dur: time.Duration) {
	if dur <= 0 {
		return
	}
	sync.mutex_lock(&n.mu)
	if n.gen == seen_gen && sync.atomic_load(&srv.running) {
		_ = sync.cond_wait_with_timeout(&n.cond, &n.mu, dur)
	}
	sync.mutex_unlock(&n.mu)
}

@(private)
trigger_dedup_key :: proc(agent_actor_id, message_id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s:%s", agent_actor_id, message_id, allocator = allocator)
}

@(private)
trigger_reaction_dedup_key :: proc(
	agent_actor_id: string,
	message_id: string,
	reaction_actor_id: string,
	emoji: string,
	source_seq: i64,
	allocator := context.temp_allocator,
) -> string {
	return fmt.aprintf(
		"rx:%s:%s:%s:%s:%d",
		agent_actor_id,
		message_id,
		reaction_actor_id,
		emoji,
		source_seq,
		allocator = allocator,
	)
}

// Which daily_turn_budget pool a trigger kind draws from. Reactions get their own pool of the
// same size, so emoji toggling can neither starve normal turns nor run unbounded agent turns.
// `draft_resolved` is never budgeted: a human's Send/Discard must always reach the agent.
@(private)
trigger_budget_pool :: proc(kind: string) -> string {
	switch kind {
	case "draft_resolved":
		return ""
	case "thread_reaction":
		return "reaction"
	}
	return "turn"
}

@(private)
trigger_utc_day_start :: proc(ts: i64) -> i64 {
	if ts <= 0 {
		return 0
	}
	return ts - (ts % 86400)
}

is_valid_trigger_kind :: proc(kind: string) -> bool {
	switch kind {
	case "mention", "dm", "thread_reply", "thread_reaction", "suggestion_accepted", "automation_run", "channel_activity", "sync_mention", "sync_ended", "draft_resolved":
		return true
	}
	return false
}

@(private)
trigger_clone :: proc(tr: protocol.Agent_Trigger, allocator := context.temp_allocator) -> protocol.Agent_Trigger {
	cloned_ids: []string
	if len(tr.message_ids) > 0 {
		cloned_ids = make([]string, len(tr.message_ids), allocator)
		for mid, idx in tr.message_ids {
			cloned_ids[idx] = strings.clone(mid, allocator)
		}
	}
	return protocol.Agent_Trigger{
		id                        = strings.clone(tr.id, allocator),
		workspace_id              = strings.clone(tr.workspace_id, allocator),
		agent_actor_id            = strings.clone(tr.agent_actor_id, allocator),
		kind                      = strings.clone(tr.kind, allocator),
		channel_id                = strings.clone(tr.channel_id, allocator),
		thread_root_id            = strings.clone(tr.thread_root_id, allocator),
		message_id                = strings.clone(tr.message_id, allocator),
		automation_id             = strings.clone(tr.automation_id, allocator),
		prompt                    = strings.clone(tr.prompt, allocator),
		source_seq                = tr.source_seq,
		hop_count                 = tr.hop_count,
		state                     = strings.clone(tr.state, allocator),
		claimed_at                = tr.claimed_at,
		completed_at              = tr.completed_at,
		created_at                = tr.created_at,
		suggestion_id             = strings.clone(tr.suggestion_id, allocator),
		message_ids               = cloned_ids,
		jam_id                    = strings.clone(tr.jam_id, allocator),
		transcript_id             = strings.clone(tr.transcript_id, allocator),
		reaction_actor_id = strings.clone(tr.reaction_actor_id, allocator),
		emoji             = strings.clone(tr.emoji, allocator),
		action            = strings.clone(tr.action, allocator),
		draft_id                  = strings.clone(tr.draft_id, allocator),
		external_ref              = strings.clone(tr.external_ref, allocator),
		decision                  = strings.clone(tr.decision, allocator),
		body                      = strings.clone(tr.body, allocator),
		edited                    = tr.edited,
		resolver_actor_id         = strings.clone(tr.resolver_actor_id, allocator),
		resolver_accounts_subject = strings.clone(tr.resolver_accounts_subject, allocator),
	}
}

@(private)
pg_insert_agent_trigger_locked :: proc(s: ^Store, tr: protocol.Agent_Trigger) {
	if s.pg == nil {
		return
	}
	mids_param: pq.Param = nil
	if len(tr.message_ids) > 0 {
		if mb, merr := json.marshal(tr.message_ids, allocator = context.temp_allocator); merr == nil {
			mids_param = string(mb)
		}
	}
	draft_edited_val, _ := tr.edited.?
	_ = pg_exec_checked(
		s.pg,
		`INSERT INTO agent_triggers (
			id, workspace_id, agent_actor_id, kind, channel_id, thread_root_id,
			message_id, automation_id, prompt, source_seq, hop_count,
			state, claimed_at, completed_at, created_at, suggestion_id, message_ids,
			jam_id, transcript_id, reaction_actor_id, reaction_emoji, reaction_action,
			draft_id, draft_decision, draft_edited, draft_body, external_ref,
			resolver_actor_id, resolver_accounts_subject
		) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17::jsonb, $18, $19, $20, $21, $22, $23, $24, $25, $26, $27, $28, $29)
		ON CONFLICT DO NOTHING`,
		{
			tr.id,
			tr.workspace_id,
			tr.agent_actor_id,
			tr.kind,
			tr.channel_id,
			tr.thread_root_id,
			pq.opt_str(tr.message_id),
			pq.opt_str(tr.automation_id),
			tr.prompt,
			fmt.tprintf("%d", tr.source_seq),
			fmt.tprintf("%d", tr.hop_count),
			tr.state,
			fmt.tprintf("%d", tr.claimed_at),
			fmt.tprintf("%d", tr.completed_at),
			fmt.tprintf("%d", tr.created_at),
			pq.opt_str(tr.suggestion_id),
			mids_param,
			pq.opt_str(tr.jam_id),
			pq.opt_str(tr.transcript_id),
			pq.opt_str(tr.reaction_actor_id),
			tr.emoji,
			tr.action,
			pq.opt_str(tr.draft_id),
			tr.decision,
			"true" if draft_edited_val else "false",
			tr.body,
			tr.external_ref,
			tr.resolver_actor_id,
			tr.resolver_accounts_subject,
		},
	)
}

hydrate_agent_triggers_from_pg :: proc(s: ^Store) -> string {
	if s.pg == nil {
		return ""
	}
	res, ok := pq.exec_params(
		s.pg,
		`SELECT id, workspace_id, agent_actor_id, kind, channel_id, thread_root_id,
		        COALESCE(message_id, ''), COALESCE(automation_id, ''), prompt,
		        source_seq, hop_count, state, claimed_at, completed_at, created_at,
		        COALESCE(suggestion_id, ''), COALESCE(message_ids::text, ''),
		        COALESCE(jam_id, ''), COALESCE(transcript_id, ''),
		        COALESCE(reaction_actor_id, ''), COALESCE(reaction_emoji, ''), COALESCE(reaction_action, ''),
		        COALESCE(draft_id, ''), draft_decision, draft_edited, draft_body,
		        external_ref, resolver_actor_id, resolver_accounts_subject
		 FROM agent_triggers
		 ORDER BY created_at ASC, source_seq ASC, id ASC`,
		nil,
	)
	if res == nil || !ok {
		defer if res != nil { pq.PQclear(res) }
		return fmt.tprintf("hydrate agent_triggers failed: %s", pq.result_error(res))
	}
	defer pq.PQclear(res)

	for i := 0; i < pq.row_count(res); i += 1 {
		kind := pq.cell_string(res, i, 3)
		edited_opt: Maybe(bool) = nil
		if kind == "draft_resolved" {
			edited_opt = pq.cell_bool(res, i, 24)
		}
		tr := protocol.Agent_Trigger{
			id                        = pq.cell_string(res, i, 0),
			workspace_id              = pq.cell_string(res, i, 1),
			agent_actor_id            = pq.cell_string(res, i, 2),
			kind                      = kind,
			channel_id                = pq.cell_string(res, i, 4),
			thread_root_id            = pq.cell_string(res, i, 5),
			message_id                = pq.cell_string(res, i, 6),
			automation_id             = pq.cell_string(res, i, 7),
			prompt                    = pq.cell_string(res, i, 8),
			source_seq                = pq.cell_i64(res, i, 9),
			hop_count                 = pq.cell_i32(res, i, 10),
			state                     = pq.cell_string(res, i, 11),
			claimed_at                = pq.cell_i64(res, i, 12),
			completed_at              = pq.cell_i64(res, i, 13),
			created_at                = pq.cell_i64(res, i, 14),
			suggestion_id             = pq.cell_string(res, i, 15),
			jam_id                    = pq.cell_string(res, i, 17),
			transcript_id             = pq.cell_string(res, i, 18),
			reaction_actor_id = pq.cell_string(res, i, 19),
			emoji             = pq.cell_string(res, i, 20),
			action            = pq.cell_string(res, i, 21),
			draft_id                  = pq.cell_string(res, i, 22),
			decision                  = pq.cell_string(res, i, 23),
			edited                    = edited_opt,
			body                      = pq.cell_string(res, i, 25),
			external_ref              = pq.cell_string(res, i, 26),
			resolver_actor_id         = pq.cell_string(res, i, 27),
			resolver_accounts_subject = pq.cell_string(res, i, 28),
		}
		raw_mids := pq.cell_string(res, i, 16, context.temp_allocator)
		if raw_mids != "" {
			parsed_mids: []string
			if uerr := json.unmarshal(transmute([]byte)raw_mids, &parsed_mids, allocator = context.allocator); uerr == nil {
				tr.message_ids = parsed_mids
			}
		}
		s.agent_triggers[tr.id] = tr
		append(&s.agent_trigger_order, tr.id)
		if tr.message_id != "" {
			dk: string
			if tr.kind == "thread_reaction" {
				dk = trigger_reaction_dedup_key(
					tr.agent_actor_id,
					tr.message_id,
					tr.reaction_actor_id,
					tr.emoji,
					tr.source_seq,
					context.allocator,
				)
			} else {
				dk = trigger_dedup_key(tr.agent_actor_id, tr.message_id, context.allocator)
			}
			s.agent_trigger_dedup[dk] = tr.id
		}
	}
	return ""
}

// Single authoritative rule gate for creating durable triggers. Caller holds `s.mu`.
// Enforces:
//   - valid kind, active agent (and active owner if owned)
//   - no self-triggers (`author_id != agent_actor_id`)
//   - explicit channel membership (`channel_members`) and non-archived channel
//   - enabled agent profile (`profile.enabled == true`)
//   - agent-to-agent hop limit (`hop_count <= max_hops`, default 3)
//   - dedup per `(agent_actor_id, message_id)`
//   - per-agent `daily_turn_budget` (over-budget triggers are recorded as `state = "dropped"`)
enqueue_agent_trigger_locked :: proc(
	s: ^Store,
	agent_actor_id: string,
	kind: string,
	channel_id: string,
	thread_root_id: string,
	message_id: string,
	source_seq: i64,
	hop_count: i32,
	author_id := "",
	automation_id := "",
	prompt := "",
	now_override: i64 = 0,
	suggestion_id := "",
	message_ids: []string = nil,
	jam_id := "",
	transcript_id := "",
	reaction_actor_id := "",
	emoji := "",
	action := "",
	draft_id := "",
	draft_decision := "",
	draft_edited: Maybe(bool) = nil,
	draft_body := "",
	external_ref := "",
	resolver_actor_id := "",
	resolver_accounts_subject := "",
) -> (
	tr: protocol.Agent_Trigger,
	created: bool,
) {
	if !is_valid_trigger_kind(kind) {
		return {}, false
	}

	// 1. Active agent + active owner check.
	agent, aok := s.actors[agent_actor_id]
	if !aok || agent.kind != "agent" || agent.status != "active" {
		return {}, false
	}
	if agent.owner_actor_id != "" {
		owner, ook := s.actors[agent.owner_actor_id]
		if !ook || owner.status != "active" {
			return {}, false
		}
	}

	// 2. No self-triggers.
	if author_id != "" && author_id == agent.id {
		return {}, false
	}

	// 3. Explicit channel membership boundary (even for public channels).
	ch, cok := s.channels[channel_id]
	if !cok || ch.workspace_id != agent.workspace_id || ch.archived_at != 0 {
		return {}, false
	}
	if _, is_member := s.members[member_key(ch.id, agent.id)]; !is_member {
		return {}, false
	}

	// 4. Profile must be enabled (paused agents receive no triggers).
	prof, pok := agent_profile_get_locked(s, agent.id, context.temp_allocator)
	if !pok || !prof.enabled {
		return {}, false
	}

	// 5. Agent-to-agent hop limit per thread (default 3).
	max_hops := s.trigger_max_hops if s.trigger_max_hops > 0 else DEFAULT_TRIGGER_MAX_HOPS
	if hop_count > max_hops {
		return {}, false
	}

	// 6. Dedup per (agent_actor_id, message_id) for non-reaction triggers, and per
	// (agent_actor_id, message_id, reaction_actor_id, emoji, source_seq) for thread_reaction triggers.
	if message_id != "" {
		dk: string
		if kind == "thread_reaction" {
			dk = trigger_reaction_dedup_key(agent.id, message_id, reaction_actor_id, emoji, source_seq)
		} else {
			dk = trigger_dedup_key(agent.id, message_id)
		}
		if _, exists := s.agent_trigger_dedup[dk]; exists {
			return {}, false
		}
	}

	// 7. Per-agent daily_turn_budget: over-budget triggers are recorded as "dropped".
	//    `draft_resolved` is exempt (human approvals are never stranded in `sending`), and
	//    `thread_reaction` is counted in its own pool of the same size (see trigger_budget_pool).
	now := now_override if now_override > 0 else protocol.now_unix()
	state := "pending"
	if pool := trigger_budget_pool(kind); pool != "" {
		if budget, has_budget := prof.daily_turn_budget.?; has_budget {
			day_start := trigger_utc_day_start(now)
			used_today := 0
			for _, existing in s.agent_triggers {
				if existing.agent_actor_id == agent.id &&
				   existing.created_at >= day_start &&
				   existing.state != "dropped" &&
				   trigger_budget_pool(existing.kind) == pool {
					used_today += 1
				}
			}
			if used_today >= int(budget) {
				state = "dropped"
			}
		}
	}

	owned_mids: []string
	if len(message_ids) > 0 {
		owned_mids = make([]string, len(message_ids), context.allocator)
		for mid, idx in message_ids {
			owned_mids[idx] = strings.clone(mid, context.allocator)
		}
	}
	tr = protocol.Agent_Trigger{
		id                        = protocol.new_id("trg"),
		workspace_id              = strings.clone(ch.workspace_id),
		agent_actor_id            = strings.clone(agent.id),
		kind                      = strings.clone(kind),
		channel_id                = strings.clone(ch.id),
		thread_root_id            = strings.clone(thread_root_id),
		message_id                = strings.clone(message_id),
		automation_id             = strings.clone(automation_id),
		prompt                    = strings.clone(prompt),
		source_seq                = source_seq,
		hop_count                 = hop_count,
		state                     = strings.clone(state),
		claimed_at                = 0,
		completed_at              = 0,
		created_at                = now,
		suggestion_id             = strings.clone(suggestion_id),
		message_ids               = owned_mids,
		jam_id                    = strings.clone(jam_id),
		transcript_id             = strings.clone(transcript_id),
		reaction_actor_id = strings.clone(reaction_actor_id),
		emoji             = strings.clone(emoji),
		action            = strings.clone(action),
		draft_id                  = strings.clone(draft_id),
		external_ref              = strings.clone(external_ref),
		decision                  = strings.clone(draft_decision),
		body                      = strings.clone(draft_body),
		edited                    = draft_edited,
		resolver_actor_id         = strings.clone(resolver_actor_id),
		resolver_accounts_subject = strings.clone(resolver_accounts_subject),
	}
	s.agent_triggers[tr.id] = tr
	append(&s.agent_trigger_order, tr.id)
	if message_id != "" {
		owned_dk: string
		if kind == "thread_reaction" {
			owned_dk = trigger_reaction_dedup_key(
				agent.id,
				message_id,
				reaction_actor_id,
				emoji,
				source_seq,
				context.allocator,
			)
		} else {
			owned_dk = trigger_dedup_key(agent.id, message_id, context.allocator)
		}
		s.agent_trigger_dedup[owned_dk] = tr.id
	}
	pg_insert_agent_trigger_locked(s, tr)
	return tr, true
}

// Evaluates a newly added or removed reaction against the message author and enqueues a durable
// `thread_reaction` trigger strictly when a human reacts to a root message authored by an enabled
// external agent actor (`profile.runtime == "external"`) who is a member of the channel.
// Caller holds `s.mu`.
evaluate_reaction_trigger_locked :: proc(
	s: ^Store,
	msg: protocol.Message,
	reactor: protocol.Actor,
	emoji: string,
	action: string,
	source_seq: i64,
	now_override: i64 = 0,
) {
	if reactor.kind != "human" || reactor.status != "active" {
		return
	}
	if msg.thread_root_id != "" || msg.deleted_at != 0 {
		return
	}
	if emoji == "" || (action != "added" && action != "removed") {
		return
	}
	author, aok := s.actors[msg.author_id]
	if !aok || author.kind != "agent" || author.status != "active" {
		return
	}
	if author.id == reactor.id {
		return
	}
	prof, pok := agent_profile_get_locked(s, author.id, context.temp_allocator)
	if !pok || !prof.enabled || prof.runtime != "external" {
		return
	}
	_, _ = enqueue_agent_trigger_locked(
		s,
		author.id,
		"thread_reaction",
		msg.channel_id,
		msg.id,
		msg.id,
		source_seq,
		0,
		author_id         = reactor.id,
		now_override      = now_override,
		reaction_actor_id = reactor.id,
		emoji             = emoji,
		action            = action,
	)
}

// Computes the carried agent-to-agent `hop_count` for a newly created message.
// Human messages always start at hop 0 (resetting any prior agent chain in the thread or channel).
// Agent messages carry forward `prev_hop + 1` within the thread, or across top-level channel / DM
// messages since the last top-level human message (ignoring unrelated thread replies).
@(private)
compute_message_hop_count_locked :: proc(
	s: ^Store,
	ch: protocol.Channel,
	msg: protocol.Message,
	author: protocol.Actor,
	effective_root: string,
) -> i32 {
	if author.kind != "agent" {
		return 0
	}

	is_threaded := msg.thread_root_id != ""

	// Find the most recent human message seq in this conversation scope so human intervention resets hops.
	last_human_seq: i64 = 0
	if is_threaded {
		if root, rok := s.messages[effective_root]; rok && root.deleted_at == 0 && root.id != msg.id {
			if ra, raok := s.actors[root.author_id]; raok && ra.kind == "human" && root.seq > last_human_seq {
				last_human_seq = root.seq
			}
		}
		for mid in s.message_order {
			if mid == msg.id {
				continue
			}
			m := s.messages[mid]
			if m.deleted_at != 0 || m.channel_id != ch.id || m.thread_root_id != effective_root {
				continue
			}
			if ma, maok := s.actors[m.author_id]; maok && ma.kind == "human" && m.seq > last_human_seq {
				last_human_seq = m.seq
			}
		}
	} else {
		// Top-level channel or DM / group DM: track consecutive agent-to-agent hops since last top-level human message.
		for mid in s.message_order {
			if mid == msg.id {
				continue
			}
			m := s.messages[mid]
			if m.deleted_at != 0 || m.channel_id != ch.id || m.thread_root_id != "" {
				continue
			}
			if ma, maok := s.actors[m.author_id]; maok && ma.kind == "human" && m.seq > last_human_seq {
				last_human_seq = m.seq
			}
		}
	}

	// Carry forward hop_count from the author's latest non-dropped trigger in this scope since last_human_seq.
	author_best_seq: i64 = -1
	author_best_hop: i32 = -1
	any_best_hop: i32 = -1

	for tid in s.agent_trigger_order {
		tr, tok := s.agent_triggers[tid]
		if !tok || tr.workspace_id != msg.workspace_id || tr.channel_id != ch.id || tr.state == "dropped" {
			continue
		}
		if tr.source_seq < last_human_seq {
			continue
		}
		if is_threaded {
			if tr.thread_root_id != effective_root {
				continue
			}
		} else {
			// Top-level channel / DM: match triggers produced by non-threaded messages or automations,
			// ignoring unrelated thread replies and thread reactions.
			if tr.kind == "thread_reply" || tr.kind == "thread_reaction" {
				continue
			}
			if tr.message_id != "" {
				if orig, ook := s.messages[tr.message_id]; ook && orig.thread_root_id != "" {
					continue
				}
			}
		}
		if tr.agent_actor_id == author.id {
			if tr.source_seq > author_best_seq || (tr.source_seq == author_best_seq && tr.hop_count > author_best_hop) {
				author_best_seq = tr.source_seq
				author_best_hop = tr.hop_count
			}
		}
		if tr.hop_count > any_best_hop {
			any_best_hop = tr.hop_count
		}
	}

	if author_best_hop >= 0 {
		return author_best_hop + 1
	}
	if any_best_hop >= 0 {
		return any_best_hop + 1
	}
	return 1
}

// Evaluates a newly created message against all eligible agents in the channel and writes
// durable triggers to `s.agent_triggers` (and Postgres). Caller holds `s.mu`.
evaluate_message_triggers_locked :: proc(s: ^Store, msg: protocol.Message, source_seq: i64) {
	ch, cok := s.channels[msg.channel_id]
	if !cok || ch.workspace_id != msg.workspace_id || ch.archived_at != 0 {
		return
	}
	author, aok := s.actors[msg.author_id]
	if !aok {
		return
	}

	effective_root := msg.thread_root_id if msg.thread_root_id != "" else msg.id
	hop_count := compute_message_hop_count_locked(s, ch, msg, author, effective_root)

	// Collect thread participants (root author + prior non-deleted reply authors) if this is a thread reply.
	thread_participants := make(map[string]bool, 8, context.temp_allocator)
	if msg.thread_root_id != "" {
		if root, rok := s.messages[msg.thread_root_id]; rok && root.deleted_at == 0 {
			thread_participants[root.author_id] = true
		}
		for mid in s.message_order {
			if mid == msg.id {
				continue
			}
			m := s.messages[mid]
			if m.deleted_at == 0 && m.thread_root_id == msg.thread_root_id {
				thread_participants[m.author_id] = true
			}
		}
	}

	// Collect candidate agent members of this channel in deterministic order.
	candidate_ids := make([dynamic]string, 0, 8, context.temp_allocator)
	for _, cm in s.members {
		if cm.channel_id != ch.id {
			continue
		}
		if ag, agok := s.actors[cm.actor_id]; agok && ag.kind == "agent" {
			append(&candidate_ids, ag.id)
		}
	}
	if len(candidate_ids) == 0 {
		return
	}
	slice.sort(candidate_ids[:])

	lower_body := strings.to_lower(msg.body, context.temp_allocator)
	is_dm := ch.kind == "dm" || ch.kind == "group_dm"
	active_jam, has_active_jam := find_active_jam_in_channel_locked(s, ch.id)

	for ag_id in candidate_ids {
		ag := s.actors[ag_id]
		lower_handle := strings.to_lower(strings.trim_space(ag.handle), context.temp_allocator)

		kind := ""
		if body_mentions_token(lower_body, lower_handle) {
			kind = "mention"
		} else if is_dm {
			kind = "dm"
		} else if msg.thread_root_id != "" && (ag.id in thread_participants) {
			kind = "thread_reply"
		}
		if kind == "" {
			record_proactive_channel_activity_locked(s, ag, ch, msg, source_seq, hop_count)
			continue
		}

		mention_jam_id := active_jam.id if (kind == "mention" && has_active_jam) else ""
		_, _ = enqueue_agent_trigger_locked(
			s,
			ag.id,
			kind,
			ch.id,
			effective_root,
			msg.id,
			source_seq,
			hop_count,
			author_id    = msg.author_id,
			now_override = msg.created_at,
			jam_id       = mention_jam_id,
		)
	}
}

// Requeues expired claimed triggers for a specific agent (or all agents if `agent_actor_id == ""`).
// Caller holds `s.mu`. Returns copies of triggers that transitioned `claimed -> pending`.
@(private)
requeue_expired_triggers_locked :: proc(
	s: ^Store,
	agent_actor_id: string,
	timeout_secs: i64,
	now: i64,
	allocator := context.temp_allocator,
) -> []protocol.Agent_Trigger {
	eff_timeout := timeout_secs if timeout_secs > 0 else DEFAULT_TRIGGER_CLAIM_TIMEOUT_SECS
	requeued := make([dynamic]protocol.Agent_Trigger, 0, 4, allocator)

	for tid in s.agent_trigger_order {
		tr, ok := s.agent_triggers[tid]
		if !ok || tr.state != "claimed" {
			continue
		}
		if agent_actor_id != "" && tr.agent_actor_id != agent_actor_id {
			continue
		}
		if tr.claimed_at > 0 && tr.claimed_at + eff_timeout <= now {
			tr.state = strings.clone("pending")
			tr.claimed_at = 0
			s.agent_triggers[tid] = tr
			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"UPDATE agent_triggers SET state = 'pending', claimed_at = 0 WHERE id = $1 AND state = 'claimed'",
					{tr.id},
				)
			}
			append(&requeued, trigger_clone(tr, allocator))
		}
	}
	return requeued[:]
}

// Returns the earliest unix timestamp at which a currently-claimed trigger for `agent_actor_id`
// will expire (0 if none are currently claimed or the agent is inactive/paused).
// Used by long-poll to wake on claim expiry.
@(private)
store_next_claim_expiry :: proc(s: ^Store, agent_actor_id: string, timeout_secs: i64) -> i64 {
	eff_timeout := timeout_secs if timeout_secs > 0 else DEFAULT_TRIGGER_CLAIM_TIMEOUT_SECS
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	existing_actor, aok := s.actors[agent_actor_id]
	if !aok || existing_actor.kind != "agent" || existing_actor.status != "active" {
		return 0
	}
	if !agent_is_enabled_locked(s, agent_actor_id) {
		return 0
	}

	earliest: i64 = 0
	for tid in s.agent_trigger_order {
		tr, ok := s.agent_triggers[tid]
		if !ok || tr.agent_actor_id != agent_actor_id || tr.workspace_id != existing_actor.workspace_id || tr.state != "claimed" || tr.claimed_at <= 0 {
			continue
		}
		exp := tr.claimed_at + eff_timeout
		if earliest == 0 || exp < earliest {
			earliest = exp
		}
	}
	return earliest
}

// Collects the thread root + newest non-deleted replies (oldest first) for an in-thread
// `mention` or `thread_reply` trigger, enforcing both a message count cap and a total body
// byte budget while always preserving the non-deleted thread root message. Caller holds `s.mu`.
@(private)
collect_trigger_thread_messages_locked :: proc(
	s: ^Store,
	channel_id: string,
	thread_root_id: string,
	max_seq: i64,
	hide_internal_notes: bool,
	max_messages: int,
	max_bytes: int,
	s3_cfg: protocol.S3_Config,
	allocator := context.temp_allocator,
) -> []protocol.Message {
	if thread_root_id == "" || max_messages <= 0 {
		return nil
	}

	root, has_root := s.messages[thread_root_id]
	root_valid := has_root && root.channel_id == channel_id && root.deleted_at == 0 && !(hide_internal_notes && root.internal)

	reply_slot_cap := max_messages
	reply_byte_budget := max_bytes
	if root_valid {
		reply_slot_cap = max(0, max_messages - 1)
		reply_byte_budget = max(0, max_bytes - len(root.body))
	}

	selected_replies := make([dynamic]protocol.Message, 0, min(reply_slot_cap, 16), context.temp_allocator)
	used_reply_bytes := 0
	for i := len(s.message_order) - 1; i >= 0; i -= 1 {
		if len(selected_replies) >= reply_slot_cap {
			break
		}
		m := s.messages[s.message_order[i]]
		if m.channel_id != channel_id || m.deleted_at != 0 {
			continue
		}
		if m.thread_root_id != thread_root_id {
			continue
		}
		if max_seq > 0 && m.seq > max_seq {
			continue
		}
		if hide_internal_notes && m.internal {
			continue
		}
		msg_bytes := len(m.body)
		if used_reply_bytes + msg_bytes > reply_byte_budget {
			break
		}
		used_reply_bytes += msg_bytes
		append(&selected_replies, m)
	}

	total_len := len(selected_replies) + (1 if root_valid else 0)
	if total_len == 0 {
		return nil
	}
	out := make([dynamic]protocol.Message, 0, total_len, allocator)
	if root_valid {
		append(&out, hydrate_message_locked(s, root, s3_cfg, allocator))
	}
	for i := len(selected_replies) - 1; i >= 0; i -= 1 {
		append(&out, hydrate_message_locked(s, selected_replies[i], s3_cfg, allocator))
	}
	return out[:]
}

// Collects the most recent non-deleted top-level channel messages (oldest first) before a
// top-level `mention` trigger, enforcing both count and body byte caps. Caller holds `s.mu`.
@(private)
collect_trigger_recent_messages_locked :: proc(
	s: ^Store,
	channel_id: string,
	exclude_message_id: string,
	max_seq: i64,
	hide_internal_notes: bool,
	max_messages: int,
	max_bytes: int,
	s3_cfg: protocol.S3_Config,
	allocator := context.temp_allocator,
) -> []protocol.Message {
	if max_messages <= 0 {
		return nil
	}

	selected := make([dynamic]protocol.Message, 0, min(max_messages, 16), context.temp_allocator)
	used_bytes := 0
	for i := len(s.message_order) - 1; i >= 0; i -= 1 {
		if len(selected) >= max_messages {
			break
		}
		m := s.messages[s.message_order[i]]
		if m.channel_id != channel_id || m.deleted_at != 0 {
			continue
		}
		if exclude_message_id != "" && m.id == exclude_message_id {
			continue
		}
		if max_seq > 0 && m.seq > max_seq {
			continue
		}
		if m.thread_root_id != "" && !m.also_send_to_channel {
			continue
		}
		if hide_internal_notes && m.internal {
			continue
		}
		msg_bytes := len(m.body)
		if used_bytes + msg_bytes > max_bytes {
			break
		}
		used_bytes += msg_bytes
		append(&selected, m)
	}

	if len(selected) == 0 {
		return nil
	}
	out := make([dynamic]protocol.Message, 0, len(selected), allocator)
	for i := len(selected) - 1; i >= 0; i -= 1 {
		append(&out, hydrate_message_locked(s, selected[i], s3_cfg, allocator))
	}
	return out[:]
}

// Populates `ctx.authors` with hydrated actors for every unique `author_id` appearing in
// `ctx.message`, `ctx.thread_messages`, and `ctx.recent_messages`. Caller holds `s.mu`.
@(private)
collect_trigger_context_authors_locked :: proc(
	s: ^Store,
	ctx: ^protocol.Agent_Trigger_Context,
	allocator := context.temp_allocator,
) {
	has_any := len(ctx.thread_messages) > 0 || len(ctx.recent_messages) > 0
	if _, has_msg := ctx.message.?; has_msg {
		has_any = true
	}
	if !has_any {
		return
	}

	authors := make(map[string]protocol.Actor, 8, allocator)
	if msg, has_msg := ctx.message.?; has_msg && msg.author_id != "" {
		if a, aok := s.actors[msg.author_id]; aok {
			authors[strings.clone(msg.author_id, allocator)] = hydrate_actor_locked(s, a, allocator)
		}
	}
	for m in ctx.thread_messages {
		if m.author_id == "" || (m.author_id in authors) {
			continue
		}
		if a, aok := s.actors[m.author_id]; aok {
			authors[strings.clone(m.author_id, allocator)] = hydrate_actor_locked(s, a, allocator)
		}
	}
	for m in ctx.recent_messages {
		if m.author_id == "" || (m.author_id in authors) {
			continue
		}
		if a, aok := s.actors[m.author_id]; aok {
			authors[strings.clone(m.author_id, allocator)] = hydrate_actor_locked(s, a, allocator)
		}
	}
	if len(authors) > 0 {
		ctx.authors = authors
	} else {
		delete(authors)
	}
}

// Atomically releases expired claims for `actor` and claims the oldest `pending` trigger,
// returning it together with hydrated channel/message/author context.
store_claim_next_trigger :: proc(
	s: ^Store,
	actor: protocol.Actor,
	s3_cfg := protocol.S3_Config{},
	claim_timeout_secs: i64 = DEFAULT_TRIGGER_CLAIM_TIMEOUT_SECS,
	now_override: i64 = 0,
	allocator := context.temp_allocator,
) -> (
	delivery: protocol.Agent_Trigger_Delivery,
	found: bool,
	err_msg: string,
) {
	if actor.kind != "agent" {
		return {}, false, "forbidden: only agent actors can consume triggers"
	}

	now := now_override if now_override > 0 else protocol.now_unix()

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	existing_actor, aok := s.actors[actor.id]
	if !aok || existing_actor.kind != "agent" || existing_actor.status != "active" {
		return {}, false, "forbidden: active agent actor required"
	}
	if !agent_is_enabled_locked(s, actor.id) {
		return {}, false, ""
	}

	_ = requeue_expired_triggers_locked(s, actor.id, claim_timeout_secs, now)
	_ = flush_due_proactive_batches_locked(s, actor.id, now)

	for tid in s.agent_trigger_order {
		tr, ok := s.agent_triggers[tid]
		if !ok || tr.agent_actor_id != actor.id || tr.workspace_id != actor.workspace_id || tr.state != "pending" {
			continue
		}

		// Re-verify channel existence and explicit membership before handing over context.
		ch, cok := s.channels[tr.channel_id]
		if !cok || ch.workspace_id != actor.workspace_id {
			tr.state = strings.clone("dropped")
			s.agent_triggers[tid] = tr
			if s.pg != nil {
				_ = pg_exec_checked(s.pg, "UPDATE agent_triggers SET state = 'dropped' WHERE id = $1", {tr.id})
			}
			continue
		}
		if _, is_member := s.members[member_key(ch.id, actor.id)]; !is_member {
			tr.state = strings.clone("dropped")
			s.agent_triggers[tid] = tr
			if s.pg != nil {
				_ = pg_exec_checked(s.pg, "UPDATE agent_triggers SET state = 'dropped' WHERE id = $1", {tr.id})
			}
			continue
		}

		// A draft decision is only worth delivering while the draft is still in the state it
		// left: a send whose draft was already reported sent/failed (or discarded after a
		// timeout), or a discard that was superseded, is dropped instead of redelivered.
		if tr.kind == "draft_resolved" {
			want := "sending" if tr.decision == "send" else "discarded"
			d, dok := s.agent_drafts[tr.draft_id]
			if tr.draft_id == "" || !dok || d.state != want {
				tr.state = strings.clone("dropped")
				s.agent_triggers[tid] = tr
				if s.pg != nil {
					_ = pg_exec_checked(s.pg, "UPDATE agent_triggers SET state = 'dropped' WHERE id = $1", {tr.id})
				}
				continue
			}
		}

		// Re-verify channel_activity eligibility (non-archived channel, autonomy != on_request,
		// and at least one live non-deleted message) before claiming.
		eff_autonomy := agent_effective_autonomy_locked(s, actor.id, ch.id)
		if tr.kind == "channel_activity" {
			if ch.archived_at != 0 || eff_autonomy == "on_request" {
				tr.state = strings.clone("dropped")
				s.agent_triggers[tid] = tr
				if s.pg != nil {
					_ = pg_exec_checked(s.pg, "UPDATE agent_triggers SET state = 'dropped' WHERE id = $1", {tr.id})
				}
				continue
			}
			live_count := 0
			for mid in tr.message_ids {
				if m, mok := s.messages[mid]; mok && m.deleted_at == 0 {
					live_count += 1
				}
			}
			if live_count == 0 {
				tr.state = strings.clone("dropped")
				s.agent_triggers[tid] = tr
				if s.pg != nil {
					_ = pg_exec_checked(s.pg, "UPDATE agent_triggers SET state = 'dropped' WHERE id = $1", {tr.id})
				}
				continue
			}
		}

		if tr.kind == "sync_ended" {
			if ch.archived_at != 0 || eff_autonomy == "on_request" {
				tr.state = strings.clone("dropped")
				s.agent_triggers[tid] = tr
				if s.pg != nil {
					_ = pg_exec_checked(s.pg, "UPDATE agent_triggers SET state = 'dropped' WHERE id = $1", {tr.id})
				}
				continue
			}
		}

		if tr.kind == "thread_reaction" {
			prof, pok := agent_profile_get_locked(s, actor.id, context.temp_allocator)
			if !pok || prof.runtime != "external" || ch.archived_at != 0 {
				tr.state = strings.clone("dropped")
				s.agent_triggers[tid] = tr
				if s.pg != nil {
					_ = pg_exec_checked(s.pg, "UPDATE agent_triggers SET state = 'dropped' WHERE id = $1", {tr.id})
				}
				continue
			}
		}

		// Do not deliver or hydrate triggers referencing missing or soft-deleted messages.
		trigger_msg: protocol.Message
		has_trigger_msg := false
		if tr.message_id != "" {
			m, mok := s.messages[tr.message_id]
			if !mok || m.deleted_at != 0 {
				tr.state = strings.clone("dropped")
				s.agent_triggers[tid] = tr
				if s.pg != nil {
					_ = pg_exec_checked(s.pg, "UPDATE agent_triggers SET state = 'dropped' WHERE id = $1", {tr.id})
				}
				continue
			}
			trigger_msg = m
			has_trigger_msg = true
		}

		tr.state = strings.clone("claimed")
		tr.claimed_at = now
		s.agent_triggers[tid] = tr

		if s.pg != nil {
			_ = pg_exec_checked(
				s.pg,
				"UPDATE agent_triggers SET state = 'claimed', claimed_at = $2 WHERE id = $1",
				{tr.id, fmt.tprintf("%d", tr.claimed_at)},
			)
		}

		ctx := protocol.Agent_Trigger_Context{
			channel_id                = strings.clone(ch.id, allocator),
			channel_name              = strings.clone(ch.name, allocator),
			channel_kind              = strings.clone(ch.kind, allocator),
			channel_topic             = strings.clone(ch.topic, allocator),
			thread_root_id            = strings.clone(tr.thread_root_id, allocator),
			message_id         = strings.clone(tr.message_id, allocator),
			emoji              = strings.clone(tr.emoji, allocator),
			action             = strings.clone(tr.action, allocator),
			prompt                    = strings.clone(tr.prompt, allocator),
			automation_id             = strings.clone(tr.automation_id, allocator),
			suggestion_id             = strings.clone(tr.suggestion_id, allocator),
			effective_autonomy        = strings.clone(eff_autonomy, allocator),
			draft_id                  = strings.clone(tr.draft_id, allocator),
			external_ref              = strings.clone(tr.external_ref, allocator),
			decision                  = strings.clone(tr.decision, allocator),
			body                      = strings.clone(tr.body, allocator),
			edited                    = tr.edited,
			resolver_actor_id         = strings.clone(tr.resolver_actor_id, allocator),
			resolver_accounts_subject = strings.clone(tr.resolver_accounts_subject, allocator),
		}
		if tr.draft_id != "" {
			if d, dok := s.agent_drafts[tr.draft_id]; dok {
				ctx.draft = d
			}
		}
		if tr.resolver_actor_id != "" {
			if res_actor, rok := s.actors[tr.resolver_actor_id]; rok {
				ctx.author = res_actor
			}
		}
		if has_trigger_msg && trigger_msg.deleted_at == 0 {
			ctx.message = hydrate_message_locked(s, trigger_msg, s3_cfg, allocator)
		}
		if tr.kind == "thread_reaction" {
			if tr.reaction_actor_id != "" {
				if reactor, rok := s.actors[tr.reaction_actor_id]; rok {
					ctx.author = hydrate_actor_locked(s, reactor, allocator)
				}
			}
		} else if has_trigger_msg && trigger_msg.deleted_at == 0 {
			if auth, auth_ok := s.actors[trigger_msg.author_id]; auth_ok {
				ctx.author = hydrate_actor_locked(s, auth, allocator)
			}
		}
		if tr.jam_id != "" {
			ctx.jam_id = strings.clone(tr.jam_id, allocator)
			if j, jok := s.jams[tr.jam_id]; jok {
				ctx.jam = hydrate_jam_locked(s, j, allocator)
				if tr.kind == "sync_ended" {
					ctx.recent_transcripts = collect_recent_sync_transcripts_locked(
						s,
						j.id,
						0,
						SYNC_CONTEXT_MAX_SEGMENTS,
						0,
						allocator,
					)
				} else {
					ref_ts := tr.created_at if tr.created_at > 0 else now
					ctx.recent_transcripts = collect_recent_sync_transcripts_locked(
						s,
						j.id,
						ref_ts,
						SYNC_CONTEXT_MAX_SEGMENTS,
						SYNC_CONTEXT_WINDOW_SECS,
						allocator,
					)
				}
			}
		}
		if tr.transcript_id != "" {
			if seg, seg_ok := find_sync_transcript_by_id_locked(s, tr.transcript_id); seg_ok {
				ctx.transcript_segment = seg
				if _, has_auth := ctx.author.?; !has_auth && seg.speaker_actor_id != "" {
					if sp, spok := s.actors[seg.speaker_actor_id]; spok {
						ctx.author = hydrate_actor_locked(s, sp, allocator)
					}
				}
			}
		}
		delivered_tr := trigger_clone(tr, allocator)
		if len(tr.message_ids) > 0 {
			mids_out := make([dynamic]string, 0, len(tr.message_ids), allocator)
			msgs_out := make([dynamic]protocol.Message, 0, len(tr.message_ids), allocator)
			for mid in tr.message_ids {
				if m, mok := s.messages[mid]; mok && m.deleted_at == 0 {
					append(&mids_out, strings.clone(mid, allocator))
					append(&msgs_out, hydrate_message_locked(s, m, s3_cfg, allocator))
				}
			}
			if len(mids_out) > 0 {
				ctx.message_ids = mids_out[:]
				tr_mids := make([]string, len(mids_out), allocator)
				for mid, idx in mids_out {
					tr_mids[idx] = strings.clone(mid, allocator)
				}
				delivered_tr.message_ids = tr_mids
			} else {
				delivered_tr.message_ids = nil
			}
			if len(msgs_out) > 0 {
				ctx.messages = msgs_out[:]
				if _, has_msg := ctx.message.?; !has_msg {
					last_m := msgs_out[len(msgs_out) - 1]
					ctx.message = last_m
					if auth, auth_ok := s.actors[last_m.author_id]; auth_ok {
						ctx.author = hydrate_actor_locked(s, auth, allocator)
					}
				}
			}
		}

		if tr.kind == "mention" || tr.kind == "thread_reply" {
			prof, pok := agent_profile_get_locked(s, actor.id, context.temp_allocator)
			// Hosted agents and external bridge agents see internal notes (matching GET /messages);
			// only non-bridge external agents have internal notes omitted from hydrated thread context.
			hide_internal_notes := pok && prof.runtime == "external" && !actor_can_manage_external_thread_locked(s, actor, false)
			is_in_thread := tr.thread_root_id != "" && (!has_trigger_msg || trigger_msg.thread_root_id != "")
			if is_in_thread {
				ctx.thread_messages = collect_trigger_thread_messages_locked(
					s,
					ch.id,
					tr.thread_root_id,
					tr.source_seq,
					hide_internal_notes,
					TRIGGER_THREAD_CONTEXT_MAX_MESSAGES,
					TRIGGER_THREAD_CONTEXT_MAX_BYTES,
					s3_cfg,
					allocator,
				)
			} else if tr.kind == "mention" {
				ctx.recent_messages = collect_trigger_recent_messages_locked(
					s,
					ch.id,
					tr.message_id,
					tr.source_seq,
					hide_internal_notes,
					TRIGGER_RECENT_CONTEXT_MAX_MESSAGES,
					TRIGGER_RECENT_CONTEXT_MAX_BYTES,
					s3_cfg,
					allocator,
				)
			}
		}
		collect_trigger_context_authors_locked(s, &ctx, allocator)

		delivery = protocol.Agent_Trigger_Delivery{
			trigger = delivered_tr,
			ctx     = ctx,
		}
		return delivery, true, ""
	}

	return {}, false, ""
}

// Acknowledges a claimed trigger as `done` or `failed`.
store_ack_trigger :: proc(
	s: ^Store,
	actor: protocol.Actor,
	trigger_id: string,
	result: string,
	now_override: i64 = 0,
	allocator := context.temp_allocator,
) -> (
	updated: protocol.Agent_Trigger,
	err_msg: string,
) {
	if actor.kind != "agent" {
		return {}, "forbidden: only agent actors can ack triggers"
	}
	clean_result := strings.trim_space(result)
	if clean_result != "done" && clean_result != "failed" {
		return {}, "result must be 'done' or 'failed'"
	}

	now := now_override if now_override > 0 else protocol.now_unix()

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	tr, ok := s.agent_triggers[trigger_id]
	if !ok || tr.workspace_id != actor.workspace_id {
		return {}, "trigger not found"
	}
	if tr.agent_actor_id != actor.id {
		return {}, "forbidden: trigger belongs to another agent"
	}
	if tr.state != "claimed" {
		return {}, "conflict: trigger is not claimed"
	}

	tr.state = strings.clone(clean_result)
	tr.completed_at = now
	s.agent_triggers[trigger_id] = tr

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE agent_triggers SET state = $2, completed_at = $3 WHERE id = $1",
			{tr.id, tr.state, fmt.tprintf("%d", tr.completed_at)},
		)
	}

	return trigger_clone(tr, allocator), ""
}

// Broadcasts an `agent.trigger` event frame over WebSocket strictly to the target agent's sessions.
hub_broadcast_agent_trigger :: proc(h: ^Hub, tr: protocol.Agent_Trigger) {
	payload_bytes, perr := json.marshal(tr, allocator = context.temp_allocator)
	if perr != nil {
		return
	}
	evt := protocol.Event{
		seq          = tr.source_seq,
		id           = tr.id,
		workspace_id = tr.workspace_id,
		channel_id   = tr.channel_id,
		actor_id     = tr.agent_actor_id,
		type         = "agent.trigger",
		payload_json = string(payload_bytes),
		created_at   = tr.created_at,
	}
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
		if c.closed || c.workspace_id != tr.workspace_id || c.actor_id != tr.agent_actor_id {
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

// Wakes long-pollers and broadcasts `agent.trigger` WebSocket frames for all non-dropped triggers
// created at `source_seq`. Called outside `Store.mu` after message creation or automation dispatch.
server_notify_triggers_for_seq :: proc(srv: ^Server, source_seq: i64) {
	if source_seq <= 0 {
		return
	}
	to_notify := make([dynamic]protocol.Agent_Trigger, 0, 4, context.temp_allocator)
	has_proactive_batch := false
	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		for i := len(srv.store.agent_trigger_order) - 1; i >= 0; i -= 1 {
			tid := srv.store.agent_trigger_order[i]
			tr, ok := srv.store.agent_triggers[tid]
			if !ok {
				continue
			}
			if tr.source_seq == source_seq && tr.state != "dropped" {
				append(&to_notify, trigger_clone(tr, context.temp_allocator))
			}
		}
		for _, batch in srv.store.proactive_batches {
			if batch.last_source_seq == source_seq {
				has_proactive_batch = true
				break
			}
		}
	}
	if len(to_notify) == 0 {
		if has_proactive_batch {
			trigger_notifier_wake(&srv.trigger_notifier)
		}
		return
	}
	slice.reverse(to_notify[:])
	trigger_notifier_wake(&srv.trigger_notifier)
	for tr in to_notify {
		hub_broadcast_agent_trigger(&srv.hub, tr)
	}
}

// Background ticker & test helper: requeues all claimed triggers whose claim timeout has elapsed,
// waking waiting long-pollers and re-notifying connected agent WebSockets.
server_requeue_expired_triggers :: proc(srv: ^Server, now_override: i64 = 0) -> int {
	now := now_override if now_override > 0 else protocol.now_unix()
	timeout := srv.cfg.trigger_claim_timeout_secs
	if timeout <= 0 {
		timeout = DEFAULT_TRIGGER_CLAIM_TIMEOUT_SECS
	}

	requeued: []protocol.Agent_Trigger
	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		requeued = requeue_expired_triggers_locked(&srv.store, "", timeout, now, context.temp_allocator)
	}

	if len(requeued) == 0 {
		return 0
	}

	trigger_notifier_wake(&srv.trigger_notifier)
	for tr in requeued {
		should_notify := false
		{
			sync.mutex_lock(&srv.store.mu)
			if ag, aok := srv.store.actors[tr.agent_actor_id]; aok && ag.status == "active" {
				should_notify = agent_is_enabled_locked(&srv.store, tr.agent_actor_id)
			}
			sync.mutex_unlock(&srv.store.mu)
		}
		if should_notify {
			hub_broadcast_agent_trigger(&srv.hub, tr)
		}
	}
	return len(requeued)
}

@(private)
trigger_error_status :: proc(serr: string) -> int {
	if strings.has_prefix(serr, "forbidden") {
		return 403
	}
	if strings.has_prefix(serr, "conflict") {
		return 409
	}
	if strings.contains(serr, "not found") {
		return 404
	}
	return 400
}

// Handles:
//   GET  /v1/agents/me/triggers[?wait=N]
//   POST /v1/agents/me/triggers/:id/ack
@(private)
handle_agent_triggers_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	target := segs[2]
	if target != "me" && target != actor.id {
		return json_error(403, "forbidden: cannot access triggers for another agent")
	}
	if actor.kind != "agent" {
		return json_error(403, "forbidden: only agent actors can consume triggers")
	}

	// GET /v1/agents/me/triggers?wait=N (long-poll)
	if len(segs) == 4 && req.method == "GET" {
		wait_secs: i64 = 0
		if raw_wait := query_param(req.query, "wait"); raw_wait != "" {
			parsed, pok := strconv.parse_i64(raw_wait)
			if !pok || parsed < 0 {
				return json_error(400, "wait must be a non-negative integer")
			}
			wait_secs = min(parsed, MAX_TRIGGER_WAIT_SECS)
		}

		claim_timeout := srv.cfg.trigger_claim_timeout_secs
		if claim_timeout <= 0 {
			claim_timeout = DEFAULT_TRIGGER_CLAIM_TIMEOUT_SECS
		}

		deadline := time.time_add(time.now(), time.Duration(wait_secs) * time.Second)
		retried_expiry := false
		for {
			seen_gen := trigger_notifier_gen(&srv.trigger_notifier)

			delivery, found, serr := store_claim_next_trigger(&srv.store, actor, srv.cfg.s3, claim_timeout)
			if serr != "" {
				return json_error(trigger_error_status(serr), serr)
			}
			if found {
				return json_response(200, delivery)
			}
			if wait_secs <= 0 || !sync.atomic_load(&srv.running) {
				return json_response(200, protocol.Agent_Trigger_Delivery{trigger = nil})
			}

			remaining := time.diff(time.now(), deadline)
			if remaining <= 0 {
				return json_response(200, protocol.Agent_Trigger_Delivery{trigger = nil})
			}

			// If this agent has an in-flight claim expiring or a debounced proactive batch due before `deadline`, wake in time.
			sleep_dur := remaining
			next_wake: i64 = 0
			if next_exp := store_next_claim_expiry(&srv.store, actor.id, claim_timeout); next_exp > 0 {
				next_wake = next_exp
			}
			if next_flush := store_next_proactive_flush(&srv.store, actor.id); next_flush > 0 {
				if next_wake == 0 || next_flush < next_wake {
					next_wake = next_flush
				}
			}
			if next_wake > 0 {
				now_unix := protocol.now_unix()
				if next_wake <= now_unix {
					if !retried_expiry {
						retried_expiry = true
						continue
					}
					if 50 * time.Millisecond < sleep_dur {
						sleep_dur = 50 * time.Millisecond
					}
				} else {
					retried_expiry = false
					diff_secs := next_wake - now_unix
					until_wake := 200 * time.Millisecond if diff_secs <= 1 else time.Duration(diff_secs) * time.Second
					if until_wake < sleep_dur {
						sleep_dur = until_wake
					}
				}
			} else {
				retried_expiry = false
			}

			// Never holds `srv.store.mu` while sleeping.
			trigger_notifier_wait(&srv.trigger_notifier, srv, seen_gen, sleep_dur)
		}
	}

	// POST /v1/agents/me/triggers/:id/ack
	if len(segs) == 6 && segs[5] == "ack" && req.method == "POST" {
		Body :: struct {
			result: string `json:"result"`,
		}
		b: Body
		if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
			return json_error(400, "invalid JSON body")
		}
		updated, serr := store_ack_trigger(&srv.store, actor, segs[4], b.result)
		if serr != "" {
			return json_error(trigger_error_status(serr), serr)
		}
		return json_response(200, updated)
	}

	return json_error(404, "not found")
}
