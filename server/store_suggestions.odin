package server

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:pq"
import "awen:protocol"

// Proactive agents (#56):
//   - Agent suggestions (agent_suggestions, 24h expiry, accept -> suggestion_accepted trigger, dismiss -> thread suppression)
//   - Per-channel autonomy overrides (agent_channel_autonomy; effective = override ?? profile.autonomy)
//   - Server-side daily noise budget (unsolicited posts + suggestions per agent per channel per UTC day)
//   - Debounced `channel_activity` proactive trigger feed reusing the durable trigger inbox (#62)

DEFAULT_SUGGESTION_TTL_SECS :: i64(24 * 60 * 60)
DEFAULT_PROACTIVE_NOISE_BUDGET :: 5
DEFAULT_PROACTIVE_DEBOUNCE_SECS :: i64(15)
MAX_PROACTIVE_BATCH_MESSAGES :: 50
MAX_SUGGESTION_SUMMARY_BYTES :: 1024
MAX_SUGGESTION_ACTION_BYTES :: 8 * 1024

Proactive_Post_Record :: struct {
	id:             string,
	workspace_id:   string,
	agent_actor_id: string,
	channel_id:     string,
	thread_root_id: string,
	kind:           string, // "message" | "draft"
	target_id:      string,
	created_at:     i64,
}

Proactive_Activity_Batch :: struct {
	workspace_id:     string,
	agent_actor_id:   string,
	channel_id:       string,
	message_ids:      [dynamic]string,
	first_root_id:    string,
	multi_thread:     bool,
	last_source_seq:  i64,
	max_hop_count:    i32,
	first_msg_at:     i64,
	last_msg_at:      i64,
	flush_at:         i64,
}

Suggestion_Accept_Result :: struct {
	suggestion: protocol.Agent_Suggestion      `json:"suggestion"`,
	trigger:    Maybe(protocol.Agent_Trigger)  `json:"trigger,omitempty"`,
}

Channel_Autonomy_Response :: struct {
	agent_actor_id:     string `json:"agent_actor_id"`,
	channel_id:         string `json:"channel_id"`,
	override:           string `json:"override,omitempty"`,
	profile_autonomy:   string `json:"profile_autonomy"`,
	effective_autonomy: string `json:"effective_autonomy"`,
	updated_by:         string `json:"updated_by,omitempty"`,
	updated_at:         i64    `json:"updated_at,omitempty"`,
}

@(private)
agent_channel_key :: proc(agent_actor_id, channel_id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s:%s", agent_actor_id, channel_id, allocator = allocator)
}

init_proactive_store :: proc(s: ^Store) {
	s.agent_suggestions = make(map[string]protocol.Agent_Suggestion)
	s.agent_channel_autonomy = make(map[string]protocol.Agent_Channel_Autonomy)
	s.agent_proactive_posts = make([dynamic]Proactive_Post_Record)
	s.proactive_batches = make(map[string]Proactive_Activity_Batch)
	s.proactive_noise_budget = DEFAULT_PROACTIVE_NOISE_BUDGET
	s.proactive_debounce_secs = DEFAULT_PROACTIVE_DEBOUNCE_SECS
	s.suggestion_ttl_secs = DEFAULT_SUGGESTION_TTL_SECS
}

destroy_proactive_store :: proc(s: ^Store) {
	delete(s.agent_suggestions)
	delete(s.agent_channel_autonomy)
	delete(s.agent_proactive_posts)
	for _, b in s.proactive_batches {
		delete(b.message_ids)
	}
	delete(s.proactive_batches)
}

hydrate_agent_suggestions_from_pg :: proc(s: ^Store) -> string {
	if s.pg == nil {
		return ""
	}

	// 1. agent_suggestions
	{
		res, ok := pq.exec_params(
			s.pg,
			`SELECT id, workspace_id, channel_id, thread_root_id, agent_actor_id,
			        summary, proposed_action, state, COALESCE(resolved_by, ''),
			        resolved_at, created_at, expires_at
			 FROM agent_suggestions
			 ORDER BY created_at ASC, id ASC`,
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate agent_suggestions failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			sug := protocol.Agent_Suggestion{
				id              = pq.cell_string(res, i, 0),
				workspace_id    = pq.cell_string(res, i, 1),
				channel_id      = pq.cell_string(res, i, 2),
				thread_root_id  = pq.cell_string(res, i, 3),
				agent_actor_id  = pq.cell_string(res, i, 4),
				summary         = pq.cell_string(res, i, 5),
				proposed_action = pq.cell_string(res, i, 6),
				state           = pq.cell_string(res, i, 7),
				resolved_by     = pq.cell_string(res, i, 8),
				resolved_at     = pq.cell_i64(res, i, 9),
				created_at      = pq.cell_i64(res, i, 10),
				expires_at      = pq.cell_i64(res, i, 11),
			}
			s.agent_suggestions[sug.id] = sug
		}
	}

	// 2. agent_channel_autonomy
	{
		res, ok := pq.exec_params(
			s.pg,
			`SELECT workspace_id, agent_actor_id, channel_id, autonomy, COALESCE(updated_by, ''), updated_at
			 FROM agent_channel_autonomy`,
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate agent_channel_autonomy failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			ov := protocol.Agent_Channel_Autonomy{
				workspace_id   = pq.cell_string(res, i, 0),
				agent_actor_id = pq.cell_string(res, i, 1),
				channel_id     = pq.cell_string(res, i, 2),
				autonomy       = pq.cell_string(res, i, 3),
				updated_by     = pq.cell_string(res, i, 4),
				updated_at     = pq.cell_i64(res, i, 5),
			}
			key := agent_channel_key(ov.agent_actor_id, ov.channel_id, context.allocator)
			s.agent_channel_autonomy[key] = ov
		}
	}

	// 3. agent_proactive_posts
	{
		res, ok := pq.exec_params(
			s.pg,
			`SELECT id, workspace_id, agent_actor_id, channel_id, thread_root_id, kind, target_id, created_at
			 FROM agent_proactive_posts
			 ORDER BY created_at ASC, id ASC`,
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate agent_proactive_posts failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			rec := Proactive_Post_Record{
				id             = pq.cell_string(res, i, 0),
				workspace_id   = pq.cell_string(res, i, 1),
				agent_actor_id = pq.cell_string(res, i, 2),
				channel_id     = pq.cell_string(res, i, 3),
				thread_root_id = pq.cell_string(res, i, 4),
				kind           = pq.cell_string(res, i, 5),
				target_id      = pq.cell_string(res, i, 6),
				created_at     = pq.cell_i64(res, i, 7),
			}
			append(&s.agent_proactive_posts, rec)
		}
	}

	// 4. Mark hydrated messages that were posted proactively (directly or via an approved proactive draft).
	mark_proactive_messages_locked(s)

	return ""
}

// True when `draft_id` was recorded as a proactive draft. Caller holds `s.mu`.
proactive_draft_locked :: proc(s: ^Store, draft_id: string) -> bool {
	if draft_id == "" {
		return false
	}
	for rec in s.agent_proactive_posts {
		if rec.kind == "draft" && rec.target_id == draft_id {
			return true
		}
	}
	return false
}

// Sets `Message.proactive` from `agent_proactive_posts` after hydration. Caller holds `s.mu`.
mark_proactive_messages_locked :: proc(s: ^Store) {
	draft_ids := make(map[string]bool, allocator = context.temp_allocator)
	for rec in s.agent_proactive_posts {
		switch rec.kind {
		case "message":
			if m, ok := &s.messages[rec.target_id]; ok {
				m.proactive = true
			}
		case "draft":
			draft_ids[rec.target_id] = true
		}
	}
	if len(draft_ids) == 0 {
		return
	}
	for _, &m in s.messages {
		if ap, ok := m.approval.?; ok && draft_ids[ap.draft_id] {
			m.proactive = true
		}
	}
}

// Effective autonomy for an agent in a channel: override ?? profile.autonomy.
// Caller holds `s.mu`.
agent_effective_autonomy_locked :: proc(s: ^Store, agent_actor_id, channel_id: string) -> string {
	if channel_id != "" {
		if ov, ok := s.agent_channel_autonomy[agent_channel_key(agent_actor_id, channel_id)]; ok && ov.autonomy != "" {
			return ov.autonomy
		}
	}
	if prof, pok := agent_profile_get_locked(s, agent_actor_id, context.temp_allocator); pok && prof.autonomy != "" {
		return prof.autonomy
	}
	return "on_request"
}

@(private)
effective_noise_budget_locked :: proc(s: ^Store) -> int {
	if s.proactive_noise_budget > 0 {
		return s.proactive_noise_budget
	}
	return DEFAULT_PROACTIVE_NOISE_BUDGET
}

@(private)
effective_suggestion_ttl_locked :: proc(s: ^Store) -> i64 {
	if s.suggestion_ttl_secs > 0 {
		return s.suggestion_ttl_secs
	}
	return DEFAULT_SUGGESTION_TTL_SECS
}

@(private)
effective_proactive_debounce_locked :: proc(s: ^Store) -> i64 {
	if s.proactive_debounce_secs > 0 {
		return s.proactive_debounce_secs
	}
	return DEFAULT_PROACTIVE_DEBOUNCE_SECS
}

// Counts today's (UTC day) unsolicited actions (suggestions + proactive posts/drafts)
// for `(agent_actor_id, channel_id)`. Caller holds `s.mu`.
proactive_noise_used_today_locked :: proc(s: ^Store, agent_actor_id, channel_id: string, now: i64) -> int {
	day_start := trigger_utc_day_start(now)
	count := 0
	for _, sug in s.agent_suggestions {
		if sug.agent_actor_id == agent_actor_id && sug.channel_id == channel_id && sug.created_at >= day_start {
			count += 1
		}
	}
	for rec in s.agent_proactive_posts {
		if rec.agent_actor_id == agent_actor_id && rec.channel_id == channel_id && rec.created_at >= day_start {
			count += 1
		}
	}
	return count
}

// Returns true if this agent had a suggestion dismissed in `(channel_id, thread_root_id)`.
// Caller holds `s.mu`.
suggestion_thread_is_suppressed_locked :: proc(s: ^Store, agent_actor_id, channel_id, thread_root_id: string) -> bool {
	if thread_root_id == "" {
		return false
	}
	for _, sug in s.agent_suggestions {
		if sug.agent_actor_id == agent_actor_id &&
		   sug.channel_id == channel_id &&
		   sug.thread_root_id == thread_root_id &&
		   sug.state == "dismissed" {
			return true
		}
	}
	return false
}

// Returns the proactive trigger kind ("channel_activity" or "sync_ended") if the agent currently
// has ONLY proactive claimed triggers in `channel_id` and NO claimed solicited trigger
// (`mention`/`dm`/`thread_reply`/`automation_run`/`suggestion_accepted`/`sync_mention`).
// Caller holds `s.mu`.
agent_claimed_proactive_kind_locked :: proc(s: ^Store, agent_actor_id, channel_id: string) -> string {
	has_activity := false
	has_sync_ended := false
	for tid in s.agent_trigger_order {
		tr, ok := s.agent_triggers[tid]
		if !ok || tr.agent_actor_id != agent_actor_id || tr.channel_id != channel_id || tr.state != "claimed" {
			continue
		}
		if tr.kind == "channel_activity" {
			has_activity = true
		} else if tr.kind == "sync_ended" {
			has_sync_ended = true
		} else {
			return ""
		}
	}
	if has_sync_ended && !has_activity {
		return "sync_ended"
	}
	if has_activity {
		return "channel_activity"
	}
	return ""
}

// Returns true if the agent currently has at least one claimed trigger of `kind` in `channel_id`.
// Caller holds `s.mu`.
agent_has_claimed_trigger_kind_locked :: proc(s: ^Store, agent_actor_id, channel_id, kind: string) -> bool {
	for tid in s.agent_trigger_order {
		tr, ok := s.agent_triggers[tid]
		if !ok || tr.agent_actor_id != agent_actor_id || tr.channel_id != channel_id || tr.state != "claimed" {
			continue
		}
		if tr.kind == kind {
			return true
		}
	}
	return false
}

// Returns true if the agent currently has only proactive claimed triggers in `channel_id`.
// Caller holds `s.mu`.
agent_has_only_proactive_claimed_trigger_locked :: proc(s: ^Store, agent_actor_id, channel_id: string) -> bool {
	return agent_claimed_proactive_kind_locked(s, agent_actor_id, channel_id) != ""
}

// Checks whether a proactive message/draft by `actor` in `channel_id` is allowed.
// If `explicit_proactive` is false, checks whether the agent is currently executing an active
// `channel_activity` or `sync_ended` trigger in `channel_id`. Returns `(is_proactive, err_msg)`.
// For `sync_ended`, both `"suggest"` (drafts only) and `"act"` (drafts or direct) count against
// the daily per-channel proactive noise budget.
// Caller holds `s.mu`.
check_proactive_post_allowed_locked :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	explicit_proactive: bool,
	now: i64,
	for_draft := false,
) -> (
	is_proactive: bool,
	err_msg: string,
) {
	if actor.kind != "agent" {
		return false, ""
	}
	claimed_kind := agent_claimed_proactive_kind_locked(s, actor.id, channel_id)
	is_proactive = explicit_proactive || claimed_kind != ""
	if !is_proactive {
		return false, ""
	}

	eff := agent_effective_autonomy_locked(s, actor.id, channel_id)
	if eff == "on_request" {
		return true, "forbidden: agent autonomy is on_request for this channel"
	}
	if eff == "suggest" {
		if agent_has_claimed_trigger_kind_locked(s, actor.id, channel_id, "sync_ended") {
			if !for_draft {
				return true, "forbidden: agent autonomy is suggest for this channel; create a draft instead"
			}
		} else {
			return true, "forbidden: agent autonomy is suggest for this channel; create a suggestion instead"
		}
	}

	used := proactive_noise_used_today_locked(s, actor.id, channel_id, now)
	budget := effective_noise_budget_locked(s)
	if used >= budget {
		return true, fmt.tprintf("rate_limit: daily proactive noise budget (%d) exceeded for channel", budget)
	}
	return true, ""
}

// Records a proactive message or draft against the daily channel noise budget (Memory + Postgres).
// Caller holds `s.mu`.
record_proactive_post_locked :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	thread_root_id: string,
	kind: string, // "message" | "draft"
	target_id: string,
	now: i64,
) {
	if actor.kind != "agent" {
		return
	}
	rec := Proactive_Post_Record{
		id             = protocol.new_id("pnp"),
		workspace_id   = strings.clone(actor.workspace_id),
		agent_actor_id = strings.clone(actor.id),
		channel_id     = strings.clone(channel_id),
		thread_root_id = strings.clone(thread_root_id),
		kind           = strings.clone(kind),
		target_id      = strings.clone(target_id),
		created_at     = now,
	}
	append(&s.agent_proactive_posts, rec)
	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			`INSERT INTO agent_proactive_posts (id, workspace_id, agent_actor_id, channel_id, thread_root_id, kind, target_id, created_at)
			 VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`,
			{
				rec.id,
				rec.workspace_id,
				rec.agent_actor_id,
				rec.channel_id,
				rec.thread_root_id,
				rec.kind,
				rec.target_id,
				fmt.tprintf("%d", rec.created_at),
			},
		)
	}
}

store_check_proactive_post_allowed :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	explicit_proactive: bool,
	client_nonce := "",
	now_override: i64 = 0,
) -> (
	is_proactive: bool,
	err_msg: string,
) {
	if actor.kind != "agent" {
		return false, ""
	}
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	// Allow idempotent retry of an already-recorded message nonce without failing budget.
	if client_nonce != "" {
		nk := fmt.tprintf("%s:%s", actor.id, client_nonce)
		if _, dup := s.nonce_index[nk]; dup {
			return false, ""
		}
	}

	now := now_override if now_override > 0 else protocol.now_unix()
	return check_proactive_post_allowed_locked(s, actor, channel_id, explicit_proactive, now)
}

// Records a proactive message or draft against the daily channel noise budget (Memory + Postgres).
store_record_proactive_post :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	thread_root_id: string,
	kind: string, // "message" | "draft"
	target_id: string,
	now_override: i64 = 0,
) {
	if actor.kind != "agent" {
		return
	}
	now := now_override if now_override > 0 else protocol.now_unix()
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	record_proactive_post_locked(s, actor, channel_id, thread_root_id, kind, target_id, now)
}

// --- Per-Channel Autonomy Overrides ---

store_get_agent_channel_autonomy :: proc(
	s: ^Store,
	requester: protocol.Actor,
	actor_id: string,
	channel_id: string,
) -> (
	resp: Channel_Autonomy_Response,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	target_id := requester.id if actor_id == "me" else actor_id
	target, ok := s.actors[target_id]
	if !ok || target.kind != "agent" || target.workspace_id != requester.workspace_id {
		return {}, "agent not found"
	}
	ch, cok := s.channels[channel_id]
	if !cok || ch.workspace_id != requester.workspace_id || !can_access_channel_locked(s, requester, ch) {
		return {}, "channel not found"
	}

	prof, _ := agent_profile_get_locked(s, target.id, context.temp_allocator)
	resp = Channel_Autonomy_Response{
		agent_actor_id     = target.id,
		channel_id         = ch.id,
		profile_autonomy   = prof.autonomy,
		effective_autonomy = prof.autonomy,
	}
	if ov, has_ov := s.agent_channel_autonomy[agent_channel_key(target.id, ch.id)]; has_ov {
		resp.override = ov.autonomy
		resp.effective_autonomy = ov.autonomy
		resp.updated_by = ov.updated_by
		resp.updated_at = ov.updated_at
	}
	return resp, ""
}

store_list_agent_channel_autonomy :: proc(
	s: ^Store,
	requester: protocol.Actor,
	actor_id: string,
	allocator := context.temp_allocator,
) -> (
	target_id: string,
	profile_autonomy: string,
	overrides: []protocol.Agent_Channel_Autonomy,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	resolved_id := requester.id if actor_id == "me" else actor_id
	target, ok := s.actors[resolved_id]
	if !ok || target.kind != "agent" || target.workspace_id != requester.workspace_id {
		return "", "", nil, "agent not found"
	}
	prof, _ := agent_profile_get_locked(s, target.id, allocator)
	out := make([dynamic]protocol.Agent_Channel_Autonomy, 0, 4, allocator)
	for _, ov in s.agent_channel_autonomy {
		if ov.agent_actor_id != target.id || ov.workspace_id != target.workspace_id {
			continue
		}
		ch, cok := s.channels[ov.channel_id]
		if !cok || !can_access_channel_locked(s, requester, ch) {
			continue
		}
		append(&out, ov)
	}
	slice.sort_by(out[:], proc(a, b: protocol.Agent_Channel_Autonomy) -> bool {
		return a.channel_id < b.channel_id
	})
	return target.id, prof.autonomy, out[:], ""
}

// Sets or clears (when `autonomy == ""`) a per-channel autonomy override for an agent.
// Strictly limited to the agent's owner or a workspace admin.
store_set_agent_channel_autonomy :: proc(
	s: ^Store,
	requester: protocol.Actor,
	actor_id: string,
	channel_id: string,
	autonomy: string,
) -> (
	resp: Channel_Autonomy_Response,
	err_msg: string,
) {
	clean := strings.trim_space(autonomy)
	if clean != "" && clean != "on_request" && clean != "suggest" && clean != "act" {
		return {}, "autonomy must be 'on_request', 'suggest', 'act', or null to clear"
	}

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	target, ok := s.actors[actor_id]
	if !ok || target.kind != "agent" || target.workspace_id != requester.workspace_id {
		return {}, "agent not found"
	}
	is_owner := requester.kind == "human" && requester.status == "active" && target.owner_actor_id == requester.id
	is_admin := actor_is_workspace_admin_locked(s, requester)
	if !is_owner && !is_admin {
		return {}, "forbidden: agent owner or workspace admin required"
	}

	ch, cok := s.channels[channel_id]
	if !cok || ch.workspace_id != requester.workspace_id || !can_access_channel_locked(s, requester, ch) {
		return {}, "channel not found"
	}

	prof, _ := agent_profile_get_locked(s, target.id, context.temp_allocator)
	now := protocol.now_unix()
	lookup_key := agent_channel_key(target.id, ch.id)

	if clean == "" {
		if s.pg != nil {
			if perr := pg_exec_checked(
				s.pg,
				"DELETE FROM agent_channel_autonomy WHERE agent_actor_id = $1 AND channel_id = $2",
				{target.id, ch.id},
			); perr != "" {
				return {}, perr
			}
		}
		delete_key(&s.agent_channel_autonomy, lookup_key)
		_ = record_audit_log_locked(
			s,
			target.workspace_id,
			requester.id,
			"agent.channel_autonomy_cleared",
			target.id,
			fmt.tprintf("Cleared channel autonomy override for @%s in #%s (effective=%s)", target.handle, ch.name, prof.autonomy),
		)
		return Channel_Autonomy_Response{
			agent_actor_id     = target.id,
			channel_id         = ch.id,
			override           = "",
			profile_autonomy   = prof.autonomy,
			effective_autonomy = prof.autonomy,
		}, ""
	}

	ov := protocol.Agent_Channel_Autonomy{
		workspace_id   = strings.clone(target.workspace_id),
		agent_actor_id = strings.clone(target.id),
		channel_id     = strings.clone(ch.id),
		autonomy       = strings.clone(clean),
		updated_by     = strings.clone(requester.id),
		updated_at     = now,
	}
	if s.pg != nil {
		if perr := pg_exec_checked(
			s.pg,
			`INSERT INTO agent_channel_autonomy (workspace_id, agent_actor_id, channel_id, autonomy, updated_by, updated_at)
			 VALUES ($1, $2, $3, $4, $5, $6)
			 ON CONFLICT (agent_actor_id, channel_id) DO UPDATE SET
			   autonomy   = EXCLUDED.autonomy,
			   updated_by = EXCLUDED.updated_by,
			   updated_at = EXCLUDED.updated_at`,
			{
				ov.workspace_id,
				ov.agent_actor_id,
				ov.channel_id,
				ov.autonomy,
				ov.updated_by,
				fmt.tprintf("%d", ov.updated_at),
			},
		); perr != "" {
			return {}, perr
		}
	}

	owned_key := agent_channel_key(target.id, ch.id, context.allocator)
	s.agent_channel_autonomy[owned_key] = ov

	// If downgraded to on_request, clear any pending proactive batch for (agent, channel).
	if clean == "on_request" {
		if batch, has_b := s.proactive_batches[lookup_key]; has_b {
			delete(batch.message_ids)
			delete_key(&s.proactive_batches, lookup_key)
		}
	}

	_ = record_audit_log_locked(
		s,
		target.workspace_id,
		requester.id,
		"agent.channel_autonomy_updated",
		target.id,
		fmt.tprintf("Set channel autonomy override for @%s in #%s to %s", target.handle, ch.name, clean),
	)

	return Channel_Autonomy_Response{
		agent_actor_id     = target.id,
		channel_id         = ch.id,
		override           = ov.autonomy,
		profile_autonomy   = prof.autonomy,
		effective_autonomy = ov.autonomy,
		updated_by         = ov.updated_by,
		updated_at         = ov.updated_at,
	}, ""
}

// --- Agent Suggestions ---

@(private)
expire_pending_suggestions_locked :: proc(
	s: ^Store,
	now: i64,
	allocator := context.temp_allocator,
) -> []protocol.Event {
	expired_evts := make([dynamic]protocol.Event, 0, 4, allocator)
	for id, sug in s.agent_suggestions {
		if sug.state != "pending" {
			continue
		}
		exp := sug.expires_at
		if exp <= 0 {
			exp = sug.created_at + effective_suggestion_ttl_locked(s)
		}
		if exp <= now {
			updated := sug
			updated.state = "expired"
			updated.resolved_at = now
			s.agent_suggestions[id] = updated
			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"UPDATE agent_suggestions SET state = 'expired', resolved_at = $2 WHERE id = $1 AND state = 'pending'",
					{updated.id, fmt.tprintf("%d", now)},
				)
			}
			evt := append_event_locked(s, updated.workspace_id, updated.channel_id, updated.agent_actor_id, "agent.suggestion_resolved", updated)
			append(&expired_evts, evt)
		}
	}
	return expired_evts[:]
}

// Background ticker & test helper: expires all pending suggestions past their 24h TTL
// and broadcasts `agent.suggestion_resolved` strictly to channel members.
server_expire_stale_suggestions :: proc(srv: ^Server, now_override: i64 = 0) -> int {
	now := now_override if now_override > 0 else protocol.now_unix()
	evts: []protocol.Event
	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		evts = expire_pending_suggestions_locked(&srv.store, now, context.temp_allocator)
	}
	for evt in evts {
		hub_broadcast_event_to_channel_members(srv, evt)
	}
	return len(evts)
}

@(private)
can_resolve_suggestion_locked :: proc(
	s: ^Store,
	resolver: protocol.Actor,
	sug: protocol.Agent_Suggestion,
	require_channel_access: bool,
) -> (
	ok: bool,
	err_msg: string,
) {
	if resolver.kind != "human" {
		return false, "forbidden: only human actors can resolve suggestions"
	}
	agent, aok := s.actors[sug.agent_actor_id]
	ch, cok := s.channels[sug.channel_id]

	is_owner := aok && agent.owner_actor_id != "" && resolver.id == agent.owner_actor_id
	is_member := cok && can_access_channel_locked(s, resolver, ch)

	if require_channel_access && !is_member {
		return false, "forbidden: channel access required to accept suggestion"
	}
	if !is_owner && !is_member {
		return false, "forbidden: only the agent owner or channel members can resolve suggestions"
	}
	return true, ""
}

// Creates a pending suggestion proposed by an agent actor in a channel where it is a member
// and has effective autonomy `suggest` or `act`.
store_create_suggestion :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	summary: string,
	proposed_action: string,
	thread_root_id: string,
	now_override: i64 = 0,
) -> (
	sug: protocol.Agent_Suggestion,
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if actor.kind != "agent" {
		return {}, {}, "forbidden: only agent actors can create suggestions"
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

	eff_autonomy := agent_effective_autonomy_locked(s, actor.id, ch.id)
	if eff_autonomy != "suggest" && eff_autonomy != "act" {
		return {}, {}, "forbidden: agent autonomy must be 'suggest' or 'act' for this channel"
	}

	clean_summary := strings.trim_space(summary)
	if clean_summary == "" {
		return {}, {}, "summary is required"
	}
	if len(clean_summary) > MAX_SUGGESTION_SUMMARY_BYTES {
		return {}, {}, "summary exceeds maximum length"
	}

	clean_action := strings.trim_space(proposed_action)
	if clean_action == "" {
		return {}, {}, "proposed_action is required"
	}
	if len(clean_action) > MAX_SUGGESTION_ACTION_BYTES {
		return {}, {}, "proposed_action exceeds maximum length"
	}

	clean_root := strings.trim_space(thread_root_id)
	if clean_root != "" {
		root, rok := s.messages[clean_root]
		if !rok || root.channel_id != ch.id || root.deleted_at != 0 {
			return {}, {}, "thread_root_id not found in channel"
		}
		if suggestion_thread_is_suppressed_locked(s, actor.id, ch.id, clean_root) {
			return {}, {}, "conflict: suggestions are suppressed in this thread after dismissal"
		}
	}

	now := now_override if now_override > 0 else protocol.now_unix()
	used := proactive_noise_used_today_locked(s, actor.id, ch.id, now)
	budget := effective_noise_budget_locked(s)
	if used >= budget {
		return {}, {}, fmt.tprintf("rate_limit: daily proactive noise budget (%d) exceeded for channel", budget)
	}

	ttl := effective_suggestion_ttl_locked(s)
	sug = protocol.Agent_Suggestion{
		id              = protocol.new_id("sug"),
		workspace_id    = strings.clone(ch.workspace_id),
		channel_id      = strings.clone(ch.id),
		thread_root_id  = strings.clone(clean_root),
		agent_actor_id  = strings.clone(actor.id),
		summary         = strings.clone(clean_summary),
		proposed_action = strings.clone(clean_action),
		state           = "pending",
		resolved_by     = "",
		resolved_at     = 0,
		created_at      = now,
		expires_at      = now + ttl,
	}
	s.agent_suggestions[sug.id] = sug

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			`INSERT INTO agent_suggestions (
				id, workspace_id, channel_id, thread_root_id, agent_actor_id,
				summary, proposed_action, state, resolved_by, resolved_at, created_at, expires_at
			) VALUES ($1, $2, $3, $4, $5, $6, $7, 'pending', NULL, 0, $8, $9)`,
			{
				sug.id,
				sug.workspace_id,
				sug.channel_id,
				sug.thread_root_id,
				sug.agent_actor_id,
				sug.summary,
				sug.proposed_action,
				fmt.tprintf("%d", sug.created_at),
				fmt.tprintf("%d", sug.expires_at),
			},
		)
	}

	evt = append_event_locked(s, ch.workspace_id, ch.id, actor.id, "agent.suggestion", sug)
	return sug, evt, ""
}

// Lists pending (non-expired) suggestions in a channel, ordered oldest first.
store_list_channel_suggestions :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	now_override: i64 = 0,
	allocator := context.temp_allocator,
) -> (
	suggestions: []protocol.Agent_Suggestion,
	expired_evts: []protocol.Event,
	err_msg: string,
) {
	now := now_override if now_override > 0 else protocol.now_unix()
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, actor, ch) {
		return nil, nil, "channel not found"
	}

	expired_evts = expire_pending_suggestions_locked(s, now, allocator)

	out := make([dynamic]protocol.Agent_Suggestion, allocator)
	for _, sug in s.agent_suggestions {
		if sug.channel_id != channel_id || sug.workspace_id != ch.workspace_id || sug.state != "pending" {
			continue
		}
		append(&out, sug)
	}
	slice.sort_by(out[:], proc(a, b: protocol.Agent_Suggestion) -> bool {
		if a.created_at != b.created_at {
			return a.created_at < b.created_at
		}
		return a.id < b.id
	})
	return out[:], expired_evts, ""
}

// Accepts a pending suggestion (human only), transitioning it to `accepted`,
// emitting `agent.suggestion_resolved`, and enqueuing a `suggestion_accepted` trigger
// carrying `proposed_action` as context.
store_accept_suggestion :: proc(
	s: ^Store,
	resolver: protocol.Actor,
	suggestion_id: string,
	now_override: i64 = 0,
) -> (
	res: Suggestion_Accept_Result,
	resolved_evt: protocol.Event,
	expired_evts: []protocol.Event,
	err_msg: string,
) {
	now := now_override if now_override > 0 else protocol.now_unix()
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	expired_evts = expire_pending_suggestions_locked(s, now, context.temp_allocator)

	sug, ok := s.agent_suggestions[suggestion_id]
	if !ok || sug.workspace_id != resolver.workspace_id {
		return {}, {}, expired_evts, "suggestion not found"
	}

	allowed, perm_err := can_resolve_suggestion_locked(s, resolver, sug, true)
	if !allowed {
		return {}, {}, expired_evts, perm_err
	}

	if sug.state == "expired" {
		return {}, {}, expired_evts, "conflict: suggestion has expired"
	}
	if sug.state != "pending" {
		return {}, {}, expired_evts, "conflict: suggestion already resolved"
	}

	agent, aok := s.actors[sug.agent_actor_id]
	if !aok || agent.status != "active" {
		return {}, {}, expired_evts, "agent actor is not active"
	}
	if agent.owner_actor_id != "" {
		owner, ook := s.actors[agent.owner_actor_id]
		if !ook || owner.status != "active" {
			return {}, {}, expired_evts, "conflict: agent owner is not active"
		}
	}
	if !agent_is_enabled_locked(s, agent.id) {
		return {}, {}, expired_evts, "agent is paused"
	}
	ch, cok := s.channels[sug.channel_id]
	if !cok || ch.workspace_id != resolver.workspace_id {
		return {}, {}, expired_evts, "channel not found"
	}
	if ch.archived_at != 0 {
		return {}, {}, expired_evts, "channel is archived"
	}
	if _, is_mem := s.members[member_key(ch.id, agent.id)]; !is_mem {
		return {}, {}, expired_evts, "forbidden: agent is no longer a member of channel"
	}

	sug.state = "accepted"
	sug.resolved_by = strings.clone(resolver.id)
	sug.resolved_at = now
	s.agent_suggestions[sug.id] = sug

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE agent_suggestions SET state = 'accepted', resolved_by = $2, resolved_at = $3 WHERE id = $1",
			{sug.id, sug.resolved_by, fmt.tprintf("%d", sug.resolved_at)},
		)
	}

	resolved_evt = append_event_locked(s, ch.workspace_id, ch.id, resolver.id, "agent.suggestion_resolved", sug)

	tr, created := enqueue_agent_trigger_locked(
		s,
		agent.id,
		"suggestion_accepted",
		ch.id,
		sug.thread_root_id,
		"",
		resolved_evt.seq,
		0,
		author_id     = resolver.id,
		prompt        = sug.proposed_action,
		now_override  = now,
		suggestion_id = sug.id,
	)

	res = Suggestion_Accept_Result{suggestion = sug}
	if created {
		res.trigger = trigger_clone(tr, context.temp_allocator)
	}
	return res, resolved_evt, expired_evts, ""
}

// Dismisses a pending suggestion (human only), transitioning it to `dismissed`,
// emitting `agent.suggestion_resolved`, and suppressing future suggestions in that thread.
store_dismiss_suggestion :: proc(
	s: ^Store,
	resolver: protocol.Actor,
	suggestion_id: string,
	now_override: i64 = 0,
) -> (
	sug: protocol.Agent_Suggestion,
	resolved_evt: protocol.Event,
	expired_evts: []protocol.Event,
	err_msg: string,
) {
	now := now_override if now_override > 0 else protocol.now_unix()
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	expired_evts = expire_pending_suggestions_locked(s, now, context.temp_allocator)

	found, ok := s.agent_suggestions[suggestion_id]
	if !ok || found.workspace_id != resolver.workspace_id {
		return {}, {}, expired_evts, "suggestion not found"
	}

	allowed, perm_err := can_resolve_suggestion_locked(s, resolver, found, false)
	if !allowed {
		return {}, {}, expired_evts, perm_err
	}

	if found.state == "expired" {
		return {}, {}, expired_evts, "conflict: suggestion has expired"
	}
	if found.state != "pending" {
		return {}, {}, expired_evts, "conflict: suggestion already resolved"
	}

	found.state = "dismissed"
	found.resolved_by = strings.clone(resolver.id)
	found.resolved_at = now
	s.agent_suggestions[found.id] = found

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE agent_suggestions SET state = 'dismissed', resolved_by = $2, resolved_at = $3 WHERE id = $1",
			{found.id, found.resolved_by, fmt.tprintf("%d", found.resolved_at)},
		)
	}

	resolved_evt = append_event_locked(s, found.workspace_id, found.channel_id, resolver.id, "agent.suggestion_resolved", found)

	resp := found
	if ch, cok := s.channels[found.channel_id]; !cok || !can_access_channel_locked(s, resolver, ch) {
		resp.summary = ""
		resp.proposed_action = ""
	}
	return resp, resolved_evt, expired_evts, ""
}

// --- Debounced Proactive Feed (`channel_activity` triggers) ---

// Records a newly created message into the debounced proactive activity batch for `(agent, channel)`
// when the agent is active, enabled, has effective autonomy `suggest` or `act`, is not the author,
// and respects hop limits. Caller holds `s.mu`.
record_proactive_channel_activity_locked :: proc(
	s: ^Store,
	agent: protocol.Actor,
	ch: protocol.Channel,
	msg: protocol.Message,
	source_seq: i64,
	hop_count: i32,
) {
	if agent.kind != "agent" || agent.status != "active" {
		return
	}
	if agent.owner_actor_id != "" {
		if owner, ook := s.actors[agent.owner_actor_id]; !ook || owner.status != "active" {
			return
		}
	}
	// Never for the agent's own messages.
	if msg.author_id == agent.id {
		return
	}
	// Never in archived channels; explicit membership was already verified by caller.
	if ch.archived_at != 0 {
		return
	}
	if _, is_mem := s.members[member_key(ch.id, agent.id)]; !is_mem {
		return
	}
	prof, pok := agent_profile_get_locked(s, agent.id, context.temp_allocator)
	if !pok || !prof.enabled {
		return
	}
	eff := agent_effective_autonomy_locked(s, agent.id, ch.id)
	if eff != "suggest" && eff != "act" {
		return
	}
	max_hops := s.trigger_max_hops if s.trigger_max_hops > 0 else DEFAULT_TRIGGER_MAX_HOPS
	if hop_count > max_hops {
		return
	}

	effective_root := msg.thread_root_id if msg.thread_root_id != "" else msg.id
	// In suggest mode, immediately skip messages belonging to a thread where a suggestion was dismissed.
	if eff == "suggest" && suggestion_thread_is_suppressed_locked(s, agent.id, ch.id, effective_root) {
		return
	}

	debounce := effective_proactive_debounce_locked(s)
	max_debounce := max(debounce * 4, i64(60))
	ts := msg.created_at if msg.created_at > 0 else protocol.now_unix()
	key := agent_channel_key(agent.id, ch.id)

	if batch, exists := s.proactive_batches[key]; exists {
		append(&batch.message_ids, strings.clone(msg.id))
		if batch.first_root_id != effective_root {
			batch.multi_thread = true
		}
		if source_seq > batch.last_source_seq {
			batch.last_source_seq = source_seq
		}
		if hop_count > batch.max_hop_count {
			batch.max_hop_count = hop_count
		}
		if ts > batch.last_msg_at {
			batch.last_msg_at = ts
		}
		if len(batch.message_ids) >= MAX_PROACTIVE_BATCH_MESSAGES {
			batch.flush_at = ts
			s.proactive_batches[key] = batch
			_ = flush_due_proactive_batches_locked(s, agent.id, ts, ch.id)
		} else {
			batch.flush_at = min(batch.last_msg_at + debounce, batch.first_msg_at + max_debounce)
			s.proactive_batches[key] = batch
		}
	} else {
		mids := make([dynamic]string, 0, 4)
		append(&mids, strings.clone(msg.id))
		owned_key := agent_channel_key(agent.id, ch.id, context.allocator)
		s.proactive_batches[owned_key] = Proactive_Activity_Batch{
			workspace_id    = strings.clone(ch.workspace_id),
			agent_actor_id  = strings.clone(agent.id),
			channel_id      = strings.clone(ch.id),
			message_ids     = mids,
			first_root_id   = strings.clone(effective_root),
			multi_thread    = false,
			last_source_seq = source_seq,
			max_hop_count   = hop_count,
			first_msg_at    = ts,
			last_msg_at     = ts,
			flush_at        = ts + debounce,
		}
	}
}

// Flushes due debounced `channel_activity` batches for `agent_filter` (or all agents if `""`)
// and `channel_filter` (or all channels if `""`) into `s.agent_triggers`. Caller holds `s.mu`.
// Returns copies of newly emitted non-dropped triggers.
flush_due_proactive_batches_locked :: proc(
	s: ^Store,
	agent_filter: string,
	now: i64,
	channel_filter := "",
	allocator := context.temp_allocator,
) -> []protocol.Agent_Trigger {
	due_keys := make([dynamic]string, 0, 4, context.temp_allocator)
	for key, batch in s.proactive_batches {
		if agent_filter != "" && batch.agent_actor_id != agent_filter {
			continue
		}
		if channel_filter != "" && batch.channel_id != channel_filter {
			continue
		}
		if batch.flush_at <= now {
			append(&due_keys, key)
		}
	}
	if len(due_keys) == 0 {
		return nil
	}
	slice.sort(due_keys[:])

	emitted := make([dynamic]protocol.Agent_Trigger, 0, len(due_keys), allocator)
	for key in due_keys {
		batch, ok := s.proactive_batches[key]
		if !ok {
			continue
		}
		delete_key(&s.proactive_batches, key)
		defer delete(batch.message_ids)

		// Re-check effective autonomy, noise budget, and thread suppression at flush time.
		eff := agent_effective_autonomy_locked(s, batch.agent_actor_id, batch.channel_id)
		if eff != "suggest" && eff != "act" {
			continue
		}
		if proactive_noise_used_today_locked(s, batch.agent_actor_id, batch.channel_id, now) >= effective_noise_budget_locked(s) {
			continue
		}

		// Filter out deleted messages and (in suggest mode) dismissed-thread messages.
		valid_ids := make([dynamic]string, 0, len(batch.message_ids), context.temp_allocator)
		thread_root := ""
		multi := false
		for mid in batch.message_ids {
			m, mok := s.messages[mid]
			if !mok || m.deleted_at != 0 {
				continue
			}
			eff_root := m.thread_root_id if m.thread_root_id != "" else m.id
			if eff == "suggest" && suggestion_thread_is_suppressed_locked(s, batch.agent_actor_id, batch.channel_id, eff_root) {
				continue
			}
			if thread_root == "" {
				thread_root = eff_root
			} else if thread_root != eff_root {
				multi = true
			}
			append(&valid_ids, mid)
		}
		if len(valid_ids) == 0 {
			continue
		}
		final_root := "" if multi else thread_root

		tr, created := enqueue_agent_trigger_locked(
			s,
			batch.agent_actor_id,
			"channel_activity",
			batch.channel_id,
			final_root,
			"",
			batch.last_source_seq,
			batch.max_hop_count,
			now_override = now,
			message_ids  = valid_ids[:],
		)
		if created && tr.state != "dropped" {
			append(&emitted, trigger_clone(tr, allocator))
		}
	}
	return emitted[:]
}

// Returns the earliest unix timestamp at which a pending proactive batch for `agent_actor_id`
// becomes due (0 if none). Used by trigger long-poll to wake promptly on debounce expiry.
store_next_proactive_flush :: proc(s: ^Store, agent_actor_id: string) -> i64 {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	earliest: i64 = 0
	for _, batch in s.proactive_batches {
		if batch.agent_actor_id != agent_actor_id {
			continue
		}
		if earliest == 0 || batch.flush_at < earliest {
			earliest = batch.flush_at
		}
	}
	return earliest
}

// Background ticker & test helper: flushes all due debounced proactive channel_activity batches,
// waking long-pollers and broadcasting `agent.trigger` to connected agent WebSocket sessions.
server_flush_proactive_activity :: proc(srv: ^Server, now_override: i64 = 0) -> int {
	now := now_override if now_override > 0 else protocol.now_unix()
	emitted: []protocol.Agent_Trigger
	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		emitted = flush_due_proactive_batches_locked(&srv.store, "", now, "", context.temp_allocator)
	}
	if len(emitted) == 0 {
		return 0
	}
	trigger_notifier_wake(&srv.trigger_notifier)
	for tr in emitted {
		hub_broadcast_agent_trigger(&srv.hub, tr)
	}
	return len(emitted)
}

// --- Audit Helper ---

audit_runtime_suggestion_create :: proc(srv: ^Server, actor: protocol.Actor, sug: protocol.Agent_Suggestion) {
	detail := ""
	if sug.thread_root_id != "" {
		detail = fmt.tprintf("Created suggestion in channel %s thread %s via hosted runtime", sug.channel_id, sug.thread_root_id)
	} else {
		detail = fmt.tprintf("Created suggestion in channel %s via hosted runtime", sug.channel_id)
	}
	store_record_runtime_audit(&srv.store, actor, "agent.suggestion", sug.id, detail)
}

// --- HTTP Route Handlers ---

@(private)
suggestion_error_status :: proc(serr: string) -> int {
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

// Checks header `X-Awen-Proactive: true` (case-insensitive).
request_has_proactive_header :: proc(req: Http_Request) -> bool {
	if val, ok := get_header_ci(req, "x-awen-proactive"); ok {
		low := strings.to_lower(strings.trim_space(val), context.temp_allocator)
		return low == "true" || low == "1" || low == "yes"
	}
	return false
}

// Handles POST /v1/agents/me/suggestions (and /v1/agents/:id/suggestions when :id matches caller).
@(private)
handle_agent_suggestions_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string, via_hosted_runtime := false) -> Http_Response {
	if len(segs) == 4 && segs[3] == "suggestions" && req.method == "POST" {
		target := segs[2]
		if target != "me" && target != actor.id {
			return json_error(403, "forbidden: cannot create suggestion for another agent")
		}
		if resp, blocked := check_actor_rate_limit(srv, actor.id, "post", srv.cfg.rate_limit.post_per_min); blocked {
			return resp
		}
		Body :: struct {
			channel_id:      string `json:"channel_id"`,
			thread_root_id:  string `json:"thread_root_id"`,
			summary:         string `json:"summary"`,
			proposed_action: string `json:"proposed_action"`,
		}
		b: Body
		if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
			return json_error(400, "invalid JSON body")
		}
		sug, evt, serr := store_create_suggestion(&srv.store, actor, b.channel_id, b.summary, b.proposed_action, b.thread_root_id)
		if serr != "" {
			return json_error(suggestion_error_status(serr), serr)
		}
		if via_hosted_runtime {
			audit_runtime_suggestion_create(srv, actor, sug)
		}
		hub_broadcast_event_to_channel_members(srv, evt)
		return json_response(201, sug)
	}
	return json_error(404, "not found")
}

// Handles:
//   GET    /v1/agents/:actor_id/autonomy
//   GET    /v1/agents/:actor_id/channels/:channel_id/autonomy
//   PUT    /v1/agents/:actor_id/channels/:channel_id/autonomy
//   PATCH  /v1/agents/:actor_id/channels/:channel_id/autonomy
//   DELETE /v1/agents/:actor_id/channels/:channel_id/autonomy
@(private)
handle_agent_autonomy_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	// GET /v1/agents/:actor_id/autonomy
	if len(segs) == 4 && segs[3] == "autonomy" && req.method == "GET" {
		agent_id, prof_autonomy, overrides, serr := store_list_agent_channel_autonomy(&srv.store, actor, segs[2])
		if serr != "" {
			return json_error(suggestion_error_status(serr), serr)
		}
		Resp :: struct {
			agent_actor_id:   string                            `json:"agent_actor_id"`,
			profile_autonomy: string                            `json:"profile_autonomy"`,
			overrides:        []protocol.Agent_Channel_Autonomy `json:"overrides"`,
		}
		return json_response(200, Resp{agent_actor_id = agent_id, profile_autonomy = prof_autonomy, overrides = overrides})
	}

	// /v1/agents/:actor_id/channels/:channel_id/autonomy
	if len(segs) == 6 && segs[3] == "channels" && segs[5] == "autonomy" {
		agent_id := segs[2]
		channel_id := segs[4]

		if req.method == "GET" {
			resp, serr := store_get_agent_channel_autonomy(&srv.store, actor, agent_id, channel_id)
			if serr != "" {
				return json_error(suggestion_error_status(serr), serr)
			}
			return json_response(200, resp)
		}

		if req.method == "PUT" || req.method == "PATCH" {
			val, perr := json.parse(transmute([]byte)req.body, allocator = context.temp_allocator)
			if perr != .None {
				return json_error(400, "invalid JSON body")
			}
			obj, is_obj := val.(json.Object)
			if !is_obj {
				return json_error(400, "JSON object expected")
			}
			av, has_a := obj["autonomy"]
			if !has_a {
				return json_error(400, "autonomy field is required")
			}
			autonomy_str := ""
			switch x in av {
			case json.String:
				autonomy_str = x
			case json.Null:
				autonomy_str = ""
			case json.Integer, json.Float, json.Boolean, json.Array, json.Object:
				return json_error(400, "autonomy must be a string or null")
			}
			resp, serr := store_set_agent_channel_autonomy(&srv.store, actor, agent_id, channel_id, autonomy_str)
			if serr != "" {
				return json_error(suggestion_error_status(serr), serr)
			}
			return json_response(200, resp)
		}

		if req.method == "DELETE" {
			resp, serr := store_set_agent_channel_autonomy(&srv.store, actor, agent_id, channel_id, "")
			if serr != "" {
				return json_error(suggestion_error_status(serr), serr)
			}
			return json_response(200, resp)
		}
	}

	return json_error(404, "not found")
}

// Handles POST /v1/suggestions/:id/accept and POST /v1/suggestions/:id/dismiss.
@(private)
handle_suggestions_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	if len(segs) != 4 || req.method != "POST" {
		return json_error(404, "not found")
	}
	suggestion_id := segs[2]
	action := segs[3]

	switch action {
	case "accept":
		res, resolved_evt, expired_evts, serr := store_accept_suggestion(&srv.store, actor, suggestion_id)
		for exp_evt in expired_evts {
			hub_broadcast_event_to_channel_members(srv, exp_evt)
		}
		if serr != "" {
			return json_error(suggestion_error_status(serr), serr)
		}
		hub_broadcast_event_to_channel_members(srv, resolved_evt)
		server_notify_triggers_for_seq(srv, resolved_evt.seq)
		return json_response(200, res)

	case "dismiss":
		sug, resolved_evt, expired_evts, serr := store_dismiss_suggestion(&srv.store, actor, suggestion_id)
		for exp_evt in expired_evts {
			hub_broadcast_event_to_channel_members(srv, exp_evt)
		}
		if serr != "" {
			return json_error(suggestion_error_status(serr), serr)
		}
		hub_broadcast_event_to_channel_members(srv, resolved_evt)
		return json_response(200, sug)
	}

	return json_error(404, "not found")
}
