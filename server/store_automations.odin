package server

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:protocol"

@(private)
MAX_AUTOMATION_PROMPT_BYTES :: 4000

@(private)
can_manage_agent_automation_locked :: proc(s: ^Store, caller: protocol.Actor, agent: protocol.Actor) -> bool {
	if caller.kind != "human" || caller.status != "active" {
		return false
	}
	if caller.workspace_id != agent.workspace_id {
		return false
	}
	if agent.owner_actor_id == caller.id {
		return true
	}
	return actor_is_workspace_admin_locked(s, caller)
}

@(private)
agent_is_channel_member_locked :: proc(s: ^Store, workspace_id, channel_id, agent_actor_id: string) -> (ok: bool, err_msg: string) {
	ch, cok := s.channels[channel_id]
	if !cok || ch.workspace_id != workspace_id {
		return false, "channel not found"
	}
	if ch.archived_at != 0 {
		return false, "cannot target an archived channel"
	}
	mk := member_key(ch.id, agent_actor_id)
	if _, is_member := s.members[mk]; !is_member {
		return false, "agent must be a member of the target channel"
	}
	return true, ""
}

// Lists automations visible to caller in workspace_id (optional agent_actor_id filter).
// Workspace admins see all automations in the workspace; non-admin human owners see only their own agents' automations.
store_list_automations :: proc(
	s: ^Store,
	caller: protocol.Actor,
	workspace_id: string,
	agent_filter := "",
	allocator := context.temp_allocator,
) -> (
	items: []protocol.Agent_Automation,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if caller.workspace_id != workspace_id || caller.kind != "human" || caller.status != "active" {
		return nil, "forbidden: owner or workspace admin required"
	}

	is_admin := actor_is_workspace_admin_locked(s, caller)
	clean_agent := strings.trim_space(agent_filter)
	if clean_agent != "" {
		ag, aok := s.actors[clean_agent]
		if !aok || ag.workspace_id != workspace_id || ag.kind != "agent" {
			return nil, "agent not found"
		}
		if !is_admin && ag.owner_actor_id != caller.id {
			return nil, "forbidden: owner or workspace admin required"
		}
	}

	out := make([dynamic]protocol.Agent_Automation, allocator)
	for _, auto in s.agent_automations {
		if auto.workspace_id != workspace_id {
			continue
		}
		if clean_agent != "" && auto.agent_actor_id != clean_agent {
			continue
		}
		if !is_admin {
			ag, aok := s.actors[auto.agent_actor_id]
			if !aok || ag.owner_actor_id != caller.id {
				continue
			}
		}
		append(&out, auto)
	}

	slice.sort_by(out[:], proc(a, b: protocol.Agent_Automation) -> bool {
		if a.created_at != b.created_at {
			return a.created_at < b.created_at
		}
		return a.id < b.id
	})
	return out[:], ""
}

// Retrieves a single automation by ID (owner of the agent or workspace admin only).
store_get_automation :: proc(
	s: ^Store,
	caller: protocol.Actor,
	automation_id: string,
) -> (
	auto: protocol.Agent_Automation,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	existing, ok := s.agent_automations[automation_id]
	if !ok || existing.workspace_id != caller.workspace_id {
		return {}, "automation not found"
	}
	if caller.kind != "human" || caller.status != "active" {
		return {}, "forbidden: owner or workspace admin required"
	}
	if ag, aok := s.actors[existing.agent_actor_id]; aok {
		if !can_manage_agent_automation_locked(s, caller, ag) {
			return {}, "forbidden: owner or workspace admin required"
		}
	} else if !actor_is_workspace_admin_locked(s, caller) {
		return {}, "forbidden: owner or workspace admin required"
	}
	return existing, ""
}

// Creates a scheduled automation for an agent.
// Caller must be the agent's owner or a workspace admin; the agent must be an explicit member of channel_id.
store_create_automation :: proc(
	s: ^Store,
	caller: protocol.Actor,
	workspace_id: string,
	agent_actor_id: string,
	schedule: string,
	timezone_raw: string,
	channel_id: string,
	prompt: string,
	enabled: bool,
) -> (
	auto: protocol.Agent_Automation,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if caller.workspace_id != workspace_id || caller.kind != "human" || caller.status != "active" {
		return {}, "forbidden: owner or workspace admin required"
	}

	clean_agent_id := strings.trim_space(agent_actor_id)
	agent, aok := s.actors[clean_agent_id]
	if !aok || agent.workspace_id != workspace_id || agent.kind != "agent" {
		return {}, "agent not found"
	}
	if !can_manage_agent_automation_locked(s, caller, agent) {
		return {}, "forbidden: owner or workspace admin required"
	}
	if agent.status != "active" {
		return {}, "agent is not active"
	}

	clean_channel_id := strings.trim_space(channel_id)
	ch, ch_ok := s.channels[clean_channel_id]
	if !ch_ok || ch.workspace_id != workspace_id || !can_access_channel_locked(s, caller, ch) {
		return {}, "channel not found"
	}
	if ok, cerr := agent_is_channel_member_locked(s, workspace_id, clean_channel_id, agent.id); !ok {
		return {}, cerr
	}

	clean_prompt := strings.trim_space(prompt)
	if clean_prompt == "" {
		return {}, "prompt is required"
	}
	if len(clean_prompt) > MAX_AUTOMATION_PROMPT_BYTES {
		return {}, "prompt exceeds maximum length"
	}

	clean_sched := strings.trim_space(schedule)
	parsed_sched, serr := cron_parse(clean_sched)
	if serr != "" {
		return {}, serr
	}
	clean_tz, tz_err := cron_validate_timezone(timezone_raw)
	if tz_err != "" {
		return {}, tz_err
	}

	now := protocol.now_unix()
	computed_next, nerr := cron_next_run(parsed_sched, clean_tz, now)
	if nerr != "" {
		return {}, nerr
	}

	auto = protocol.Agent_Automation{
		id             = protocol.new_id("auto"),
		workspace_id   = strings.clone(workspace_id),
		agent_actor_id = strings.clone(agent.id),
		schedule       = strings.clone(clean_sched),
		timezone       = strings.clone(clean_tz),
		channel_id     = strings.clone(clean_channel_id),
		prompt         = strings.clone(clean_prompt),
		enabled        = enabled,
		next_run_at    = computed_next if enabled else 0,
		last_run_at    = 0,
		last_result    = "",
		created_by     = strings.clone(caller.id),
		created_at     = now,
		updated_at     = now,
	}
	s.agent_automations[auto.id] = auto

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO agent_automations (id, workspace_id, agent_actor_id, schedule, timezone, channel_id, prompt, enabled, next_run_at, last_run_at, last_result, created_by, created_at, updated_at) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, 0, '', $10, $11, $12)",
			{
				auto.id,
				auto.workspace_id,
				auto.agent_actor_id,
				auto.schedule,
				auto.timezone,
				auto.channel_id,
				auto.prompt,
				"true" if auto.enabled else "false",
				fmt.tprintf("%d", auto.next_run_at),
				auto.created_by,
				fmt.tprintf("%d", auto.created_at),
				fmt.tprintf("%d", auto.updated_at),
			},
		)
	}

	_ = record_audit_log_locked(
		s,
		workspace_id,
		caller.id,
		"automation.created",
		auto.id,
		fmt.tprintf("Created automation for agent @%s (%s %s)", agent.handle, auto.schedule, auto.timezone),
	)
	return auto, ""
}

// Updates an existing automation (partial update; owner of the agent or workspace admin only).
store_update_automation :: proc(
	s: ^Store,
	caller: protocol.Actor,
	automation_id: string,
	has_schedule: bool,
	schedule: string,
	has_timezone: bool,
	timezone_raw: string,
	has_channel_id: bool,
	channel_id: string,
	has_prompt: bool,
	prompt: string,
	has_enabled: bool,
	enabled: bool,
) -> (
	updated: protocol.Agent_Automation,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	existing, ok := s.agent_automations[automation_id]
	if !ok || existing.workspace_id != caller.workspace_id {
		return {}, "automation not found"
	}
	if caller.kind != "human" || caller.status != "active" {
		return {}, "forbidden: owner or workspace admin required"
	}
	agent, aok := s.actors[existing.agent_actor_id]
	if aok {
		if !can_manage_agent_automation_locked(s, caller, agent) {
			return {}, "forbidden: owner or workspace admin required"
		}
	} else if !actor_is_workspace_admin_locked(s, caller) {
		return {}, "forbidden: owner or workspace admin required"
	}

	updated = existing

	if has_channel_id {
		clean_ch := strings.trim_space(channel_id)
		target_ch, tcok := s.channels[clean_ch]
		if !tcok || target_ch.workspace_id != existing.workspace_id || !can_access_channel_locked(s, caller, target_ch) {
			return {}, "channel not found"
		}
		if cok, cerr := agent_is_channel_member_locked(s, existing.workspace_id, clean_ch, existing.agent_actor_id); !cok {
			return {}, cerr
		}
		updated.channel_id = strings.clone(clean_ch)
	} else if has_prompt || has_schedule || has_timezone || (has_enabled && enabled) {
		cur_ch, cur_ok := s.channels[existing.channel_id]
		if !cur_ok || cur_ch.workspace_id != existing.workspace_id || !can_access_channel_locked(s, caller, cur_ch) {
			return {}, "channel not found"
		}
	}

	if has_prompt {
		clean_prompt := strings.trim_space(prompt)
		if clean_prompt == "" {
			return {}, "prompt is required"
		}
		if len(clean_prompt) > MAX_AUTOMATION_PROMPT_BYTES {
			return {}, "prompt exceeds maximum length"
		}
		updated.prompt = strings.clone(clean_prompt)
	}

	if has_schedule {
		clean_sched := strings.trim_space(schedule)
		if _, serr := cron_parse(clean_sched); serr != "" {
			return {}, serr
		}
		updated.schedule = strings.clone(clean_sched)
	}

	if has_timezone {
		clean_tz, tz_err := cron_validate_timezone(timezone_raw)
		if tz_err != "" {
			return {}, tz_err
		}
		updated.timezone = strings.clone(clean_tz)
	}

	if has_enabled {
		updated.enabled = enabled
	}

	now := protocol.now_unix()
	needs_recompute := has_schedule || has_timezone || (has_enabled && updated.enabled && !existing.enabled)
	if needs_recompute {
		computed_next, nerr := cron_next_run_str(updated.schedule, updated.timezone, now)
		if nerr != "" {
			return {}, nerr
		}
		updated.next_run_at = computed_next if updated.enabled else 0
	} else if !updated.enabled {
		updated.next_run_at = 0
	}
	updated.updated_at = now
	s.agent_automations[automation_id] = updated

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE agent_automations SET schedule = $2, timezone = $3, channel_id = $4, prompt = $5, enabled = $6, next_run_at = $7, updated_at = $8 WHERE id = $1",
			{
				updated.id,
				updated.schedule,
				updated.timezone,
				updated.channel_id,
				updated.prompt,
				"true" if updated.enabled else "false",
				fmt.tprintf("%d", updated.next_run_at),
				fmt.tprintf("%d", updated.updated_at),
			},
		)
	}

	_ = record_audit_log_locked(
		s,
		updated.workspace_id,
		caller.id,
		"automation.updated",
		updated.id,
		fmt.tprintf("Updated automation %s (enabled=%v, schedule=%s %s)", updated.id, updated.enabled, updated.schedule, updated.timezone),
	)
	return updated, ""
}

// Deletes an automation (owner of the agent or workspace admin only).
store_delete_automation :: proc(
	s: ^Store,
	caller: protocol.Actor,
	automation_id: string,
) -> (
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	existing, ok := s.agent_automations[automation_id]
	if !ok || existing.workspace_id != caller.workspace_id {
		return "automation not found"
	}
	if caller.kind != "human" || caller.status != "active" {
		return "forbidden: owner or workspace admin required"
	}
	if ag, aok := s.actors[existing.agent_actor_id]; aok {
		if !can_manage_agent_automation_locked(s, caller, ag) {
			return "forbidden: owner or workspace admin required"
		}
	} else if !actor_is_workspace_admin_locked(s, caller) {
		return "forbidden: owner or workspace admin required"
	}

	delete_key(&s.agent_automations, automation_id)

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"DELETE FROM agent_automations WHERE id = $1",
			{automation_id},
		)
	}

	_ = record_audit_log_locked(
		s,
		existing.workspace_id,
		caller.id,
		"automation.deleted",
		existing.id,
		fmt.tprintf("Deleted automation %s", existing.id),
	)
	return ""
}

// Triggers an automation immediately on demand (owner of the agent or workspace admin only).
// Emits an `agent.automation_due` event addressed to the agent without altering the regular cron next_run_at schedule.
store_run_automation_now :: proc(
	s: ^Store,
	caller: protocol.Actor,
	automation_id: string,
) -> (
	updated: protocol.Agent_Automation,
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	existing, ok := s.agent_automations[automation_id]
	if !ok || existing.workspace_id != caller.workspace_id {
		return {}, {}, "automation not found"
	}
	if caller.kind != "human" || caller.status != "active" {
		return {}, {}, "forbidden: owner or workspace admin required"
	}
	agent, aok := s.actors[existing.agent_actor_id]
	if !aok || agent.workspace_id != existing.workspace_id || agent.kind != "agent" {
		return {}, {}, "agent not found"
	}
	if !can_manage_agent_automation_locked(s, caller, agent) {
		return {}, {}, "forbidden: owner or workspace admin required"
	}
	if agent.status != "active" {
		return {}, {}, "agent is not active"
	}
	if !agent_is_enabled_locked(s, agent.id) {
		return {}, {}, "agent is paused"
	}
	ch, ch_ok := s.channels[existing.channel_id]
	if !ch_ok || ch.workspace_id != existing.workspace_id || !can_access_channel_locked(s, caller, ch) {
		return {}, {}, "channel not found"
	}
	if cok, cerr := agent_is_channel_member_locked(s, existing.workspace_id, existing.channel_id, agent.id); !cok {
		return {}, {}, cerr
	}

	now := protocol.now_unix()
	updated = existing
	updated.last_run_at = now
	updated.last_result = strings.clone("dispatched")
	updated.updated_at = now
	s.agent_automations[automation_id] = updated

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE agent_automations SET last_run_at = $2, last_result = $3, updated_at = $4 WHERE id = $1",
			{
				updated.id,
				fmt.tprintf("%d", updated.last_run_at),
				updated.last_result,
				fmt.tprintf("%d", updated.updated_at),
			},
		)
	}

	payload := protocol.Agent_Automation_Due{
		automation_id  = updated.id,
		workspace_id   = updated.workspace_id,
		agent_actor_id = updated.agent_actor_id,
		channel_id     = updated.channel_id,
		prompt         = updated.prompt,
		schedule       = updated.schedule,
		timezone       = updated.timezone,
		triggered_at   = now,
		manual         = true,
	}
	evt = append_event_locked(
		s,
		updated.workspace_id,
		updated.channel_id,
		updated.agent_actor_id,
		"agent.automation_due",
		payload,
	)
	_, _ = enqueue_agent_trigger_locked(
		s,
		updated.agent_actor_id,
		"automation_run",
		updated.channel_id,
		"",
		"",
		evt.seq,
		0,
		automation_id = updated.id,
		prompt        = updated.prompt,
		now_override  = now,
	)

	_ = record_audit_log_locked(
		s,
		updated.workspace_id,
		caller.id,
		"automation.run_now",
		updated.id,
		fmt.tprintf("Manually triggered automation %s for agent @%s", updated.id, agent.handle),
	)
	return updated, evt, ""
}

// Delivers all due enabled agent automations: marks them run, advances next_run_at,
// and emits an `agent.automation_due` event addressed to the agent (over WebSocket + event log).
// Callable from both the background scheduler loop and unit tests (with optional now_override).
server_deliver_due_automations :: proc(srv: ^Server, now_override: i64 = 0) -> (delivered: int) {
	now := now_override if now_override > 0 else protocol.now_unix()

	Due_Automation :: struct {
		auto: protocol.Agent_Automation,
		evt:  protocol.Event,
	}

	due_items := make([dynamic]Due_Automation, context.temp_allocator)

	// Claim due automations atomically under store lock so concurrent ticks cannot double-fire.
	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)

		raw_due := make([dynamic]protocol.Agent_Automation, context.temp_allocator)
		for _, auto in srv.store.agent_automations {
			if !auto.enabled || auto.next_run_at <= 0 || auto.next_run_at > now {
				continue
			}
			append(&raw_due, auto)
		}

		slice.sort_by(raw_due[:], proc(a, b: protocol.Agent_Automation) -> bool {
			if a.next_run_at != b.next_run_at {
				return a.next_run_at < b.next_run_at
			}
			if a.created_at != b.created_at {
				return a.created_at < b.created_at
			}
			return a.id < b.id
		})

		for auto in raw_due {
			// Revoking or pausing the agent stops its automations.
			agent, aok := srv.store.actors[auto.agent_actor_id]
			if !aok || agent.kind != "agent" || agent.status != "active" {
				continue
			}
			if !agent_is_enabled_locked(&srv.store, agent.id) {
				continue
			}
			// Enforce channel membership boundary at trigger time as well.
			if cok, _ := agent_is_channel_member_locked(&srv.store, auto.workspace_id, auto.channel_id, agent.id); !cok {
				continue
			}

			next_at, nerr := cron_next_run_str(auto.schedule, auto.timezone, now)
			updated := auto
			updated.last_run_at = now
			updated.last_result = strings.clone("dispatched")
			updated.updated_at = now
			if nerr == "" {
				updated.next_run_at = next_at
			} else {
				updated.next_run_at = 0
				updated.enabled = false
			}
			srv.store.agent_automations[auto.id] = updated

			if srv.store.pg != nil {
				_ = pg_exec_checked(
					srv.store.pg,
					"UPDATE agent_automations SET last_run_at = $2, next_run_at = $3, last_result = $4, enabled = $5, updated_at = $6 WHERE id = $1",
					{
						updated.id,
						fmt.tprintf("%d", updated.last_run_at),
						fmt.tprintf("%d", updated.next_run_at),
						updated.last_result,
						"true" if updated.enabled else "false",
						fmt.tprintf("%d", updated.updated_at),
					},
				)
			}

			payload := protocol.Agent_Automation_Due{
				automation_id  = updated.id,
				workspace_id   = updated.workspace_id,
				agent_actor_id = updated.agent_actor_id,
				channel_id     = updated.channel_id,
				prompt         = updated.prompt,
				schedule       = updated.schedule,
				timezone       = updated.timezone,
				triggered_at   = now,
				manual         = false,
			}
			evt := append_event_locked(
				&srv.store,
				updated.workspace_id,
				updated.channel_id,
				updated.agent_actor_id,
				"agent.automation_due",
				payload,
			)
			_, _ = enqueue_agent_trigger_locked(
				&srv.store,
				updated.agent_actor_id,
				"automation_run",
				updated.channel_id,
				"",
				"",
				evt.seq,
				0,
				automation_id = updated.id,
				prompt        = updated.prompt,
				now_override  = now,
			)
			append(&due_items, Due_Automation{auto = updated, evt = evt})
		}
	}

	// Broadcast due automation events and durable trigger notifications to the target agent.
	for item in due_items {
		hub_broadcast_event_to_actor(&srv.hub, item.evt, item.auto.agent_actor_id)
		server_notify_triggers_for_seq(srv, item.evt.seq)
		delivered += 1
	}

	return delivered
}
