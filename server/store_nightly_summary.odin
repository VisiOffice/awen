package server

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

import "awen:httpclient"
import "awen:pq"
import "awen:protocol"

NIGHTLY_SUMMARY_PROMPT_PREFIX :: "[awen:nightly_summary]"
DEFAULT_NIGHTLY_SUMMARY_PROMPT :: "[awen:nightly_summary] Summarize public channel activity since the last run and update VisiWrite team memory."
DEFAULT_NIGHTLY_CRON :: "0 2 * * *"
DEFAULT_NIGHTLY_TIMEZONE :: "UTC"
DEFAULT_NIGHTLY_MAX_TOKENS_PER_RUN :: i32(40000)
DEFAULT_NIGHTLY_MAX_TOKENS_PER_CHANNEL :: i32(8000)
MAX_NIGHTLY_RUNS_PER_WORKSPACE :: 100

Public_Channel_Activity_Entry :: struct {
	channel:  protocol.Channel   `json:"channel"`,
	messages: []protocol.Message `json:"messages"`,
}

Public_Activity_Response :: struct {
	workspace_id: string                          `json:"workspace_id"`,
	since:        i64                             `json:"since"`,
	until:        i64                             `json:"until"`,
	channels:     []Public_Channel_Activity_Entry `json:"channels"`,
	actors:       []protocol.Actor                `json:"actors"`,
}

init_nightly_summary_store :: proc(s: ^Store) {
	s.nightly_summary_configs = make(map[string]protocol.Nightly_Summary_Config)
	s.nightly_summary_runs = make([dynamic]protocol.Nightly_Summary_Run)
}

destroy_nightly_summary_store :: proc(s: ^Store) {
	delete(s.nightly_summary_configs)
	delete(s.nightly_summary_runs)
}

@(private)
default_nightly_summary_config :: proc(workspace_id: string, allocator := context.allocator) -> protocol.Nightly_Summary_Config {
	return protocol.Nightly_Summary_Config{
		workspace_id           = strings.clone(workspace_id, allocator),
		enabled                = false,
		agent_actor_id         = "",
		automation_id          = "",
		cron_expr              = strings.clone(DEFAULT_NIGHTLY_CRON, allocator),
		timezone               = strings.clone(DEFAULT_NIGHTLY_TIMEZONE, allocator),
		max_tokens_per_run     = DEFAULT_NIGHTLY_MAX_TOKENS_PER_RUN,
		max_tokens_per_channel = DEFAULT_NIGHTLY_MAX_TOKENS_PER_CHANNEL,
		last_run_at            = 0,
		last_message_cutoff_at = 0,
		updated_at             = 0,
	}
}

@(private)
pg_upsert_nightly_config_locked :: proc(s: ^Store, cfg: protocol.Nightly_Summary_Config) -> string {
	if s.pg == nil {
		return ""
	}
	return pg_exec_checked(
		s.pg,
		`INSERT INTO nightly_summary_configs (
			workspace_id, enabled, agent_actor_id, automation_id, cron_expr, timezone,
			max_tokens_per_run, max_tokens_per_channel, last_run_at, last_message_cutoff_at, updated_at
		) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
		ON CONFLICT (workspace_id) DO UPDATE SET
			enabled                = EXCLUDED.enabled,
			agent_actor_id         = EXCLUDED.agent_actor_id,
			automation_id          = EXCLUDED.automation_id,
			cron_expr              = EXCLUDED.cron_expr,
			timezone               = EXCLUDED.timezone,
			max_tokens_per_run     = EXCLUDED.max_tokens_per_run,
			max_tokens_per_channel = EXCLUDED.max_tokens_per_channel,
			last_run_at            = EXCLUDED.last_run_at,
			last_message_cutoff_at = EXCLUDED.last_message_cutoff_at,
			updated_at             = EXCLUDED.updated_at`,
		{
			cfg.workspace_id,
			"true" if cfg.enabled else "false",
			pq.opt_str(cfg.agent_actor_id),
			pq.opt_str(cfg.automation_id),
			cfg.cron_expr,
			cfg.timezone,
			fmt.tprintf("%d", cfg.max_tokens_per_run),
			fmt.tprintf("%d", cfg.max_tokens_per_channel),
			fmt.tprintf("%d", cfg.last_run_at),
			fmt.tprintf("%d", cfg.last_message_cutoff_at),
			fmt.tprintf("%d", cfg.updated_at),
		},
	)
}

@(private)
pg_upsert_nightly_run_locked :: proc(s: ^Store, run: protocol.Nightly_Summary_Run) -> string {
	if s.pg == nil {
		return ""
	}
	changes_json := "[]"
	if len(run.changes) > 0 {
		if b, err := json.marshal(run.changes, allocator = context.temp_allocator); err == nil {
			changes_json = string(b)
		}
	}
	errors_json := "[]"
	if len(run.errors) > 0 {
		if b, err := json.marshal(run.errors, allocator = context.temp_allocator); err == nil {
			errors_json = string(b)
		}
	}
	return pg_exec_checked(
		s.pg,
		`INSERT INTO nightly_summary_runs (
			id, workspace_id, agent_actor_id, trigger_id, status, started_at, finished_at,
			cutoff_from, cutoff_to, channels_scanned, channels_skipped, tokens_used, changes, errors
		) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13::jsonb, $14::jsonb)
		ON CONFLICT (id) DO UPDATE SET
			status           = EXCLUDED.status,
			finished_at      = EXCLUDED.finished_at,
			cutoff_from      = EXCLUDED.cutoff_from,
			cutoff_to        = EXCLUDED.cutoff_to,
			channels_scanned = EXCLUDED.channels_scanned,
			channels_skipped = EXCLUDED.channels_skipped,
			tokens_used      = EXCLUDED.tokens_used,
			changes          = EXCLUDED.changes,
			errors           = EXCLUDED.errors`,
		{
			run.id,
			run.workspace_id,
			run.agent_actor_id,
			run.trigger_id,
			run.status,
			fmt.tprintf("%d", run.started_at),
			fmt.tprintf("%d", run.finished_at),
			fmt.tprintf("%d", run.cutoff_from),
			fmt.tprintf("%d", run.cutoff_to),
			fmt.tprintf("%d", run.channels_scanned),
			fmt.tprintf("%d", run.channels_skipped),
			fmt.tprintf("%d", run.tokens_used),
			changes_json,
			errors_json,
		},
	)
}

hydrate_nightly_summary_from_pg :: proc(s: ^Store) -> string {
	if s.pg == nil {
		return ""
	}
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT workspace_id, enabled, COALESCE(agent_actor_id, ''), COALESCE(automation_id, ''), cron_expr, timezone, max_tokens_per_run, max_tokens_per_channel, last_run_at, last_message_cutoff_at, updated_at FROM nightly_summary_configs",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate nightly_summary_configs failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			cfg := protocol.Nightly_Summary_Config{
				workspace_id           = pq.cell_string(res, i, 0),
				enabled                = pq.cell_bool(res, i, 1),
				agent_actor_id         = pq.cell_string(res, i, 2),
				automation_id          = pq.cell_string(res, i, 3),
				cron_expr              = pq.cell_string(res, i, 4),
				timezone               = pq.cell_string(res, i, 5),
				max_tokens_per_run     = pq.cell_i32(res, i, 6),
				max_tokens_per_channel = pq.cell_i32(res, i, 7),
				last_run_at            = pq.cell_i64(res, i, 8),
				last_message_cutoff_at = pq.cell_i64(res, i, 9),
				updated_at             = pq.cell_i64(res, i, 10),
			}
			s.nightly_summary_configs[cfg.workspace_id] = cfg
		}
	}
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, workspace_id, agent_actor_id, trigger_id, status, started_at, finished_at, cutoff_from, cutoff_to, channels_scanned, channels_skipped, tokens_used, changes::text, errors::text FROM nightly_summary_runs ORDER BY started_at ASC",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate nightly_summary_runs failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			run := protocol.Nightly_Summary_Run{
				id               = pq.cell_string(res, i, 0),
				workspace_id     = pq.cell_string(res, i, 1),
				agent_actor_id   = pq.cell_string(res, i, 2),
				trigger_id       = pq.cell_string(res, i, 3),
				status           = pq.cell_string(res, i, 4),
				started_at       = pq.cell_i64(res, i, 5),
				finished_at      = pq.cell_i64(res, i, 6),
				cutoff_from      = pq.cell_i64(res, i, 7),
				cutoff_to        = pq.cell_i64(res, i, 8),
				channels_scanned = pq.cell_i32(res, i, 9),
				channels_skipped = pq.cell_i32(res, i, 10),
				tokens_used      = pq.cell_i32(res, i, 11),
			}
			raw_ch := pq.cell_string(res, i, 12, context.temp_allocator)
			if raw_ch != "" {
				parsed: []protocol.Nightly_Summary_Change
				if json.unmarshal(transmute([]byte)raw_ch, &parsed, allocator = context.allocator) == nil {
					run.changes = parsed
				}
			}
			raw_err := pq.cell_string(res, i, 13, context.temp_allocator)
			if raw_err != "" {
				parsed_e: []string
				if json.unmarshal(transmute([]byte)raw_err, &parsed_e, allocator = context.allocator) == nil {
					run.errors = parsed_e
				}
			}
			append(&s.nightly_summary_runs, run)
		}
	}
	return ""
}

store_get_nightly_summary_config :: proc(s: ^Store, workspace_id: string, allocator := context.temp_allocator) -> protocol.Nightly_Summary_Config {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if cfg, ok := s.nightly_summary_configs[workspace_id]; ok {
		return cfg
	}
	return default_nightly_summary_config(workspace_id, allocator)
}

store_list_nightly_summary_runs :: proc(s: ^Store, workspace_id: string, limit := 20, allocator := context.temp_allocator) -> []protocol.Nightly_Summary_Run {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	cap_n := clamp(limit, 1, 50)
	out := make([dynamic]protocol.Nightly_Summary_Run, 0, min(cap_n, len(s.nightly_summary_runs)), allocator)
	for i := len(s.nightly_summary_runs) - 1; i >= 0; i -= 1 {
		r := s.nightly_summary_runs[i]
		if r.workspace_id != workspace_id {
			continue
		}
		append(&out, r)
		if len(out) >= cap_n {
			break
		}
	}
	return out[:]
}

// Finds a public, non-archived channel in `workspace_id` that `agent_id` belongs to
// (preferring #general) so the linked Agent_Automation has a valid public anchor channel.
@(private)
find_agent_public_anchor_channel_locked :: proc(s: ^Store, workspace_id, agent_id: string) -> string {
	best_id := ""
	for cid, ch in s.channels {
		if ch.workspace_id != workspace_id || ch.kind != "public" || ch.archived_at != 0 {
			continue
		}
		if _, is_mem := s.members[member_key(cid, agent_id)]; !is_mem {
			continue
		}
		if ch.name == "general" {
			return cid
		}
		if best_id == "" || cid < best_id {
			best_id = cid
		}
	}
	return best_id
}

Nightly_Summary_Config_Patch :: struct {
	has_enabled:                bool,
	enabled:                    bool,
	has_agent_actor_id:         bool,
	agent_actor_id:             string,
	has_cron_expr:              bool,
	cron_expr:                  string,
	has_timezone:               bool,
	timezone:                   string,
	has_max_tokens_per_run:     bool,
	max_tokens_per_run:         i32,
	has_max_tokens_per_channel: bool,
	max_tokens_per_channel:     i32,
}

store_upsert_nightly_summary_config :: proc(
	s: ^Store,
	caller: protocol.Actor,
	workspace_id: string,
	patch: Nightly_Summary_Config_Patch,
) -> (
	cfg: protocol.Nightly_Summary_Config,
	err_msg: string,
) {
	// Check admin authorization & validate fields before touching linked automation.
	anchor_ch_id := ""
	existing_auto_id := ""
	{
		sync.mutex_lock(&s.mu)
		defer sync.mutex_unlock(&s.mu)

		if caller.workspace_id != workspace_id || caller.kind != "human" || caller.status != "active" || !actor_is_workspace_admin_locked(s, caller) {
			return {}, "forbidden: workspace admin required"
		}
		if _, wok := s.workspaces[workspace_id]; !wok {
			return {}, "workspace not found"
		}

		cur, has_cur := s.nightly_summary_configs[workspace_id]
		if !has_cur {
			cur = default_nightly_summary_config(workspace_id)
		}
		cfg = cur

		if patch.has_enabled {
			cfg.enabled = patch.enabled
		}
		if patch.has_agent_actor_id {
			cfg.agent_actor_id = strings.clone(strings.trim_space(patch.agent_actor_id))
		}
		if patch.has_cron_expr {
			clean_cron := strings.trim_space(patch.cron_expr)
			if _, cerr := cron_parse(clean_cron); cerr != "" {
				return {}, cerr
			}
			cfg.cron_expr = strings.clone(clean_cron)
		}
		if patch.has_timezone {
			clean_tz, tzerr := cron_validate_timezone(patch.timezone)
			if tzerr != "" {
				return {}, tzerr
			}
			cfg.timezone = strings.clone(clean_tz)
		}
		if patch.has_max_tokens_per_run {
			if patch.max_tokens_per_run < 1000 || patch.max_tokens_per_run > 2_000_000 {
				return {}, "max_tokens_per_run must be between 1000 and 2000000"
			}
			cfg.max_tokens_per_run = patch.max_tokens_per_run
		}
		if patch.has_max_tokens_per_channel {
			if patch.max_tokens_per_channel < 500 || patch.max_tokens_per_channel > 500_000 {
				return {}, "max_tokens_per_channel must be between 500 and 500000"
			}
			cfg.max_tokens_per_channel = patch.max_tokens_per_channel
		}

		if cfg.agent_actor_id != "" {
			ag, aok := s.actors[cfg.agent_actor_id]
			if !aok || ag.workspace_id != workspace_id || ag.kind != "agent" || ag.status != "active" {
				return {}, "agent not found"
			}
			anchor_ch_id = find_agent_public_anchor_channel_locked(s, workspace_id, cfg.agent_actor_id)
			if anchor_ch_id == "" {
				return {}, "selected agent must be a member of at least one public channel"
			}
		} else if cfg.enabled {
			return {}, "agent_actor_id is required when enabling nightly summary"
		}

		existing_auto_id = cfg.automation_id
	}

	// Sync linked Agent_Automation (#57) so the standard cron scheduler executes it automatically.
	if cfg.agent_actor_id != "" && anchor_ch_id != "" {
		need_create := true
		if existing_auto_id != "" {
			sync.mutex_lock(&s.mu)
			existing_auto, aok := s.agent_automations[existing_auto_id]
			same_agent := aok && existing_auto.agent_actor_id == cfg.agent_actor_id
			sync.mutex_unlock(&s.mu)

			if same_agent {
				need_create = false
				updated_auto, uerr := store_update_automation(
					s,
					caller,
					existing_auto_id,
					true, cfg.cron_expr,
					true, cfg.timezone,
					true, anchor_ch_id,
					true, DEFAULT_NIGHTLY_SUMMARY_PROMPT,
					true, cfg.enabled,
				)
				if uerr != "" {
					return {}, uerr
				}
				cfg.automation_id = updated_auto.id
			} else if aok {
				_ = store_delete_automation(s, caller, existing_auto_id)
				cfg.automation_id = ""
			}
		}
		if need_create {
			created_auto, cerr := store_create_automation(
				s,
				caller,
				workspace_id,
				cfg.agent_actor_id,
				cfg.cron_expr,
				cfg.timezone,
				anchor_ch_id,
				DEFAULT_NIGHTLY_SUMMARY_PROMPT,
				cfg.enabled,
			)
			if cerr != "" {
				return {}, cerr
			}
			cfg.automation_id = created_auto.id
		}
	} else if existing_auto_id != "" {
		_ = store_delete_automation(s, caller, existing_auto_id)
		cfg.automation_id = ""
	}

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	cfg.updated_at = protocol.now_unix()
	s.nightly_summary_configs[strings.clone(workspace_id)] = cfg
	_ = pg_upsert_nightly_config_locked(s, cfg)
	_ = record_audit_log_locked(
		s,
		workspace_id,
		caller.id,
		"nightly_summary.updated",
		workspace_id,
		fmt.tprintf("Updated nightly summary config (enabled=%v, cron=%s %s)", cfg.enabled, cfg.cron_expr, cfg.timezone),
	)
	return cfg, ""
}

// Strictly returns public, non-archived channel activity after `since_unix` (NEVER private channels or DMs).
store_list_public_channel_activity :: proc(
	s: ^Store,
	workspace_id: string,
	agent_actor_id: string,
	since_unix: i64,
	per_channel_limit := 200,
	allocator := context.temp_allocator,
) -> (
	resp: Public_Activity_Response,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if _, wok := s.workspaces[workspace_id]; !wok {
		return {}, "workspace not found"
	}

	cap_per_ch := clamp(per_channel_limit, 1, 500)
	now := protocol.now_unix()

	pub_channels := make([dynamic]protocol.Channel, 0, 8, context.temp_allocator)
	for cid, ch in s.channels {
		if ch.workspace_id != workspace_id || ch.kind != "public" || ch.archived_at != 0 {
			continue
		}
		if agent_actor_id != "" {
			if _, is_mem := s.members[member_key(cid, agent_actor_id)]; !is_mem {
				continue
			}
		}
		append(&pub_channels, ch)
	}
	slice.sort_by(pub_channels[:], proc(a, b: protocol.Channel) -> bool {
		return a.name < b.name
	})

	entries := make([dynamic]Public_Channel_Activity_Entry, 0, len(pub_channels), allocator)
	for ch in pub_channels {
		msgs := make([dynamic]protocol.Message, 0, 16, allocator)
		for mid in s.message_order {
			m, ok := s.messages[mid]
			if !ok || m.channel_id != ch.id || m.deleted_at != 0 {
				continue
			}
			if m.created_at <= since_unix {
				continue
			}
			append(&msgs, m)
		}
		if len(msgs) > cap_per_ch {
			trimmed := make([]protocol.Message, cap_per_ch, allocator)
			copy(trimmed, msgs[len(msgs) - cap_per_ch:])
			append(&entries, Public_Channel_Activity_Entry{channel = ch, messages = trimmed})
		} else {
			append(&entries, Public_Channel_Activity_Entry{channel = ch, messages = msgs[:]})
		}
	}

	actors := make([dynamic]protocol.Actor, 0, 16, allocator)
	for _, a in s.actors {
		if a.workspace_id == workspace_id && a.status == "active" {
			append(&actors, a)
		}
	}
	slice.sort_by(actors[:], proc(a, b: protocol.Actor) -> bool {
		return a.id < b.id
	})

	return Public_Activity_Response{
		workspace_id = workspace_id,
		since        = since_unix,
		until        = now,
		channels     = entries[:],
		actors       = actors[:],
	}, ""
}

store_create_nightly_summary_run :: proc(
	s: ^Store,
	workspace_id: string,
	agent_actor_id: string,
	trigger_id: string,
	cutoff_from: i64,
	cutoff_to: i64,
) -> (
	run: protocol.Nightly_Summary_Run,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if _, wok := s.workspaces[workspace_id]; !wok {
		return {}, "workspace not found"
	}
	now := protocol.now_unix()
	run = protocol.Nightly_Summary_Run{
		id             = protocol.new_id("nsr", context.allocator),
		workspace_id   = strings.clone(workspace_id),
		agent_actor_id = strings.clone(agent_actor_id),
		trigger_id     = strings.clone(trigger_id),
		status         = strings.clone("running"),
		started_at     = now,
		cutoff_from    = cutoff_from,
		cutoff_to      = cutoff_to,
	}
	append(&s.nightly_summary_runs, run)
	_ = pg_upsert_nightly_run_locked(s, run)
	return run, ""
}

Nightly_Summary_Run_Update :: struct {
	status:           string                           `json:"status"`,
	finished_at:      i64                              `json:"finished_at"`,
	cutoff_to:        i64                              `json:"cutoff_to"`,
	channels_scanned: i32                              `json:"channels_scanned"`,
	channels_skipped: i32                              `json:"channels_skipped"`,
	tokens_used:      i32                              `json:"tokens_used"`,
	changes:          []protocol.Nightly_Summary_Change `json:"changes"`,
	errors:           []string                         `json:"errors"`,
}

store_update_nightly_summary_run :: proc(
	s: ^Store,
	workspace_id: string,
	run_id: string,
	upd: Nightly_Summary_Run_Update,
) -> (
	run: protocol.Nightly_Summary_Run,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	idx := -1
	for r, i in s.nightly_summary_runs {
		if r.id == run_id && r.workspace_id == workspace_id {
			idx = i
			break
		}
	}
	if idx < 0 {
		return {}, "nightly summary run not found"
	}

	r := s.nightly_summary_runs[idx]
	if upd.status != "" {
		r.status = strings.clone(upd.status)
	}
	r.finished_at = upd.finished_at if upd.finished_at > 0 else protocol.now_unix()
	if upd.cutoff_to > 0 {
		r.cutoff_to = upd.cutoff_to
	}
	r.channels_scanned = upd.channels_scanned
	r.channels_skipped = upd.channels_skipped
	r.tokens_used = upd.tokens_used

	if len(r.changes) > 0 {
		delete(r.changes)
	}
	if len(upd.changes) > 0 {
		cloned_c := make([]protocol.Nightly_Summary_Change, len(upd.changes))
		for c, i in upd.changes {
			cloned_c[i] = protocol.Nightly_Summary_Change{
				document_id = strings.clone(c.document_id),
				title       = strings.clone(c.title),
				url         = strings.clone(c.url),
				kind        = strings.clone(c.kind),
				status      = strings.clone(c.status),
			}
		}
		r.changes = cloned_c
	} else {
		r.changes = nil
	}

	if len(r.errors) > 0 {
		delete(r.errors)
	}
	if len(upd.errors) > 0 {
		cloned_e := make([]string, len(upd.errors))
		for e, i in upd.errors {
			cloned_e[i] = strings.clone(e)
		}
		r.errors = cloned_e
	} else {
		r.errors = nil
	}

	s.nightly_summary_runs[idx] = r
	_ = pg_upsert_nightly_run_locked(s, r)

	// Advance workspace last_run_at and last_message_cutoff_at on completed/partial runs.
	if r.status == "completed" || r.status == "partial" {
		cfg, has_cfg := s.nightly_summary_configs[workspace_id]
		if !has_cfg {
			cfg = default_nightly_summary_config(workspace_id)
		}
		cfg.last_run_at = r.finished_at
		if r.cutoff_to > cfg.last_message_cutoff_at {
			cfg.last_message_cutoff_at = r.cutoff_to
		}
		cfg.updated_at = r.finished_at
		s.nightly_summary_configs[strings.clone(workspace_id)] = cfg
		_ = pg_upsert_nightly_config_locked(s, cfg)
	}

	return r, ""
}

// Handles workspace admin nightly-summary routes:
//   GET   /v1/workspaces/:ws/nightly-summary
//   PATCH /v1/workspaces/:ws/nightly-summary
//   POST  /v1/workspaces/:ws/nightly-summary/run-now
@(private)
handle_workspace_nightly_summary_route :: proc(
	srv: ^Server,
	req: Http_Request,
	actor: protocol.Actor,
	ws_id: string,
	segs: []string,
) -> Http_Response {
	if actor.workspace_id != ws_id || actor.kind != "human" || actor.status != "active" {
		return json_error(403, "forbidden: workspace admin required")
	}
	{
		sync.mutex_lock(&srv.store.mu)
		is_admin := actor_is_workspace_admin_locked(&srv.store, actor)
		sync.mutex_unlock(&srv.store.mu)
		if !is_admin {
			return json_error(403, "forbidden: workspace admin required")
		}
	}

	if len(segs) == 4 && req.method == "GET" {
		Resp :: struct {
			config:    protocol.Nightly_Summary_Config `json:"config"`,
			runs:      []protocol.Nightly_Summary_Run  `json:"runs"`,
			write_url: string                          `json:"write_url,omitempty"`,
		}
		return json_response(200, Resp{
			config    = store_get_nightly_summary_config(&srv.store, ws_id),
			runs      = store_list_nightly_summary_runs(&srv.store, ws_id, 20),
			write_url = strings.trim_right(strings.trim_space(srv.cfg.write_url), "/"),
		})
	}

	if len(segs) == 4 && req.method == "PATCH" {
		val, perr := json.parse(transmute([]byte)req.body, allocator = context.temp_allocator)
		if perr != .None {
			return json_error(400, "invalid JSON body")
		}
		obj, is_obj := val.(json.Object)
		if !is_obj {
			return json_error(400, "JSON object expected")
		}
		patch: Nightly_Summary_Config_Patch
		if v, ok := obj["enabled"]; ok {
			b, bok := v.(json.Boolean)
			if !bok {
				return json_error(400, "enabled must be a boolean")
			}
			patch.has_enabled = true
			patch.enabled = b
		}
		if v, ok := obj["agent_actor_id"]; ok {
			patch.has_agent_actor_id = true
			switch x in v {
			case json.Null:
				patch.agent_actor_id = ""
			case json.String:
				patch.agent_actor_id = x
			case json.Integer, json.Float, json.Boolean, json.Array, json.Object:
				return json_error(400, "agent_actor_id must be a string or null")
			}
		}
		if v, ok := obj["cron_expr"]; ok {
			s, sok := v.(json.String)
			if !sok {
				return json_error(400, "cron_expr must be a string")
			}
			patch.has_cron_expr = true
			patch.cron_expr = s
		}
		if v, ok := obj["timezone"]; ok {
			s, sok := v.(json.String)
			if !sok {
				return json_error(400, "timezone must be a string")
			}
			patch.has_timezone = true
			patch.timezone = s
		}
		if v, ok := obj["max_tokens_per_run"]; ok {
			patch.has_max_tokens_per_run = true
			switch x in v {
			case json.Integer:
				patch.max_tokens_per_run = i32(x)
			case json.Float:
				patch.max_tokens_per_run = i32(x)
			case json.Null, json.String, json.Boolean, json.Array, json.Object:
				return json_error(400, "max_tokens_per_run must be an integer")
			}
		}
		if v, ok := obj["max_tokens_per_channel"]; ok {
			patch.has_max_tokens_per_channel = true
			switch x in v {
			case json.Integer:
				patch.max_tokens_per_channel = i32(x)
			case json.Float:
				patch.max_tokens_per_channel = i32(x)
			case json.Null, json.String, json.Boolean, json.Array, json.Object:
				return json_error(400, "max_tokens_per_channel must be an integer")
			}
		}
		cfg, serr := store_upsert_nightly_summary_config(&srv.store, actor, ws_id, patch)
		if serr != "" {
			return json_error(automation_error_status(serr), serr)
		}
		return json_response(200, cfg)
	}

	if len(segs) == 5 && segs[4] == "run-now" && req.method == "POST" {
		cfg := store_get_nightly_summary_config(&srv.store, ws_id)
		if cfg.automation_id == "" || cfg.agent_actor_id == "" {
			return json_error(400, "configure a nightly summary agent before running")
		}
		updated_auto, evt, serr := store_run_automation_now(&srv.store, actor, cfg.automation_id)
		if serr != "" {
			return json_error(automation_error_status(serr), serr)
		}
		hub_broadcast_event_to_actor(&srv.hub, evt, updated_auto.agent_actor_id)
		server_notify_triggers_for_seq(srv, evt.seq)
		Resp :: struct {
			dispatched:    bool   `json:"dispatched"`,
			automation_id: string `json:"automation_id"`,
			event_seq:     i64    `json:"event_seq"`,
		}
		return json_response(202, Resp{
			dispatched    = true,
			automation_id = updated_auto.id,
			event_seq     = evt.seq,
		})
	}

	return json_error(404, "not found")
}

// Handles runtime-secret endpoints for nightly summary:
//   GET   /v1/runtime/workspaces/:ws/public-activity?since=<unix>&limit=<n>&agent_id=<id>
//   GET   /v1/runtime/workspaces/:ws/nightly-summary
//   POST  /v1/runtime/workspaces/:ws/nightly-summary/runs
//   PATCH /v1/runtime/workspaces/:ws/nightly-summary/runs/:run_id
@(private)
handle_runtime_workspaces_route :: proc(srv: ^Server, req: Http_Request, segs: []string) -> Http_Response {
	if len(segs) < 5 {
		return json_error(404, "not found")
	}
	ws_id := segs[3]
	sub := segs[4]

	if sub == "public-activity" && len(segs) == 5 && req.method == "GET" {
		since: i64 = 0
		if sv := query_param(req.query, "since"); sv != "" {
			if parsed, ok := strconv.parse_i64(sv); ok && parsed >= 0 {
				since = parsed
			}
		}
		limit := 200
		if lv := query_param(req.query, "limit"); lv != "" {
			if parsed, ok := strconv.parse_int(lv); ok && parsed > 0 {
				limit = parsed
			}
		}
		agent_id := strings.trim_space(query_param(req.query, "agent_id"))
		resp, serr := store_list_public_channel_activity(&srv.store, ws_id, agent_id, since, limit)
		if serr != "" {
			return json_error(404, serr)
		}
		return json_response(200, resp)
	}

	if sub == "nightly-summary" {
		if len(segs) == 5 && req.method == "GET" {
			return json_response(200, store_get_nightly_summary_config(&srv.store, ws_id))
		}
		if len(segs) == 6 && segs[5] == "runs" && req.method == "POST" {
			Body :: struct {
				agent_actor_id: string `json:"agent_actor_id"`,
				trigger_id:     string `json:"trigger_id"`,
				cutoff_from:    i64    `json:"cutoff_from"`,
				cutoff_to:      i64    `json:"cutoff_to"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			run, serr := store_create_nightly_summary_run(&srv.store, ws_id, b.agent_actor_id, b.trigger_id, b.cutoff_from, b.cutoff_to)
			if serr != "" {
				return json_error(404, serr)
			}
			return json_response(201, run)
		}
		if len(segs) == 7 && segs[5] == "runs" && req.method == "PATCH" {
			upd: Nightly_Summary_Run_Update
			if err := json.unmarshal(transmute([]byte)req.body, &upd, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			run, serr := store_update_nightly_summary_run(&srv.store, ws_id, segs[6], upd)
			if serr != "" {
				return json_error(404, serr)
			}
			return json_response(200, run)
		}
	}

	return json_error(404, "not found")
}

// Proxies VisiWrite page search for the Agent Settings index/playbook page picker (#77):
//   GET /v1/agents/:id/write-pages/search?q=<query>&limit=<n>
@(private)
handle_agent_write_pages_route :: proc(
	srv: ^Server,
	req: Http_Request,
	caller: protocol.Actor,
	segs: []string,
) -> Http_Response {
	if len(segs) != 5 || segs[4] != "search" || req.method != "GET" {
		return json_error(404, "not found")
	}
	agent_id := segs[2]
	write_base := strings.trim_right(strings.trim_space(srv.cfg.write_url), "/")

	derived: Write_Token_Derived
	can_proxy := false
	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)

		ag, aok := srv.store.actors[agent_id]
		if !aok || ag.workspace_id != caller.workspace_id || ag.kind != "agent" {
			return json_error(404, "agent not found")
		}
		if caller.kind != "human" || caller.status != "active" {
			return json_error(403, "forbidden")
		}
		if ag.owner_actor_id != caller.id && !actor_is_workspace_admin_locked(&srv.store, caller) {
			return json_error(403, "forbidden: owner or workspace admin required")
		}

		if write_base != "" {
			prof, pok := agent_profile_get_locked(&srv.store, ag.id, context.temp_allocator)
			ws, wok := srv.store.workspaces[ag.workspace_id]
			aid, has_aid := prof.accounts_agent_id.?
			caller_sub := ""
			if caller.user_id != "" {
				if u, uok := srv.store.users[caller.user_id]; uok {
					caller_sub = strings.trim_space(u.subject)
				}
			}
			if pok && wok && has_aid && strings.trim_space(aid) != "" && strings.trim_space(ws.external_org_id) != "" && caller_sub != "" {
				shared := make([dynamic]string, 0, 8, context.temp_allocator)
				for cid, ch in srv.store.channels {
					if ch.workspace_id != ag.workspace_id || ch.archived_at != 0 || (ch.kind != "public" && ch.kind != "private") {
						continue
					}
					_, ag_in := srv.store.members[member_key(cid, ag.id)]
					_, ca_in := srv.store.members[member_key(cid, caller.id)]
					if ag_in && (ca_in || ch.kind == "public") {
						append(&shared, strings.clone(cid, context.temp_allocator))
					}
				}
				slice.sort(shared[:])
				derived = Write_Token_Derived{
					workspace_id      = strings.clone(ag.workspace_id, context.temp_allocator),
					organisation_id   = strings.clone(ws.external_org_id, context.temp_allocator),
					agent_actor_id    = strings.clone(ag.id, context.temp_allocator),
					accounts_agent_id = strings.clone(aid, context.temp_allocator),
					sub               = strings.clone(caller_sub, context.temp_allocator),
					ctx               = Write_Token_Context{
						channels = shared[:],
						personal = false,
						mode     = "asked",
					},
				}
				can_proxy = true
			}
		}
	}

	Empty_Resp :: struct {
		results:    []json.Value `json:"results"`,
		write_url:  string       `json:"write_url,omitempty"`,
		configured: bool         `json:"configured"`,
	}
	if !can_proxy {
		return json_response(200, Empty_Resp{results = nil, write_url = write_base, configured = false})
	}

	tok_res, werr := server_request_write_token(srv, derived, "wiki:read")
	if werr.http_status != 0 || tok_res.token == "" {
		return json_response(200, Empty_Resp{results = nil, write_url = write_base, configured = false})
	}

	q := strings.trim_space(query_param(req.query, "q"))
	enc_q := url_encode_query_component(q, context.temp_allocator)
	url := fmt.tprintf("%s/api/wiki/search?q=%s&limit=15", write_base, enc_q)
	auth_hdr := fmt.tprintf("Authorization: Bearer %s", tok_res.token)
	http_res := httpclient.get(url, {auth_hdr, "Accept: application/json"}, 8, context.temp_allocator)
	if http_res.err != "" || http_res.status < 200 || http_res.status >= 300 {
		return json_response(200, Empty_Resp{results = nil, write_url = write_base, configured = true})
	}

	val, perr := json.parse(transmute([]byte)http_res.body, allocator = context.temp_allocator)
	if perr != .None {
		return json_response(200, Empty_Resp{results = nil, write_url = write_base, configured = true})
	}
	results_arr: []json.Value
	if arr, is_arr := val.(json.Array); is_arr {
		results_arr = arr[:]
	} else if obj, is_obj := val.(json.Object); is_obj {
		if rv, ok := obj["results"].(json.Array); ok {
			results_arr = rv[:]
		} else if pv, ok2 := obj["pages"].(json.Array); ok2 {
			results_arr = pv[:]
		}
	}
	return json_response(200, Empty_Resp{results = results_arr, write_url = write_base, configured = true})
}

@(private)
url_encode_query_component :: proc(s: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, len(s) * 2, allocator)
	hex_digits := "0123456789ABCDEF"
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		is_unreserved :=
			(c >= 'a' && c <= 'z') ||
			(c >= 'A' && c <= 'Z') ||
			(c >= '0' && c <= '9') ||
			c == '-' || c == '_' || c == '.' || c == '~'
		if is_unreserved {
			strings.write_byte(&b, c)
		} else {
			strings.write_byte(&b, '%')
			strings.write_byte(&b, hex_digits[(c >> 4) & 0xF])
			strings.write_byte(&b, hex_digits[c & 0xF])
		}
	}
	return strings.to_string(b)
}
