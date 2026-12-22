package server

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"

import "awen:pq"
import "awen:protocol"

// Safe default tool set used when an agent profile's `allowed_tools` is nil (NULL in Postgres).
// Opt-in capabilities (e.g. post_message, start_jam, create_automation) are intentionally excluded.
// Keep in sync with the hosted runtime's DEFAULT_ALLOWED_TOOLS
// (workers/agent-runtime/agent_runtime/tools.py) and the web/iOS copies.
DEFAULT_AGENT_ALLOWED_TOOLS :: [11]string{
	"read_messages",
	"read_sync_transcript",
	"search",
	"reply_in_thread",
	"react",
	"set_status",
	"create_draft",
	"create_suggestion",
	"search_pages",
	"read_page",
	"search_glossary",
}

MAX_AGENT_INSTRUCTIONS_BYTES :: 32 * 1024
MAX_AGENT_MODEL_BYTES :: 256
MAX_AGENT_ALLOWED_TOOLS :: 128
MAX_AGENT_TOOL_NAME_BYTES :: 64
MAX_ACCOUNTS_AGENT_ID_BYTES :: 128
MAX_AGENT_MEMORY_PAGES :: 32
MAX_WRITE_PAGE_ID_BYTES :: 128

Agent_Profile_Patch :: struct {
	has_instructions:      bool,
	instructions:          string,
	has_model:             bool,
	model:                 string, // "" clears to workspace default
	has_autonomy:          bool,
	autonomy:              string,
	has_send_mode:         bool,
	send_mode:             string,
	has_runtime:           bool,
	runtime:               string,
	has_enabled:           bool,
	enabled:               bool,
	has_daily_turn_budget: bool,
	daily_turn_budget:     Maybe(i32), // nil clears to unlimited / workspace default
	has_allowed_tools:     bool,
	allowed_tools:         Maybe([]string), // nil resets to safe default set
	has_accounts_agent_id: bool,
	accounts_agent_id:     Maybe(string), // nil unlinks from Accounts agent
	has_index_page_ids:    bool,
	index_page_ids:        []string,
	has_playbook_page_ids: bool,
	playbook_page_ids:     []string,
	has_daily_log_enabled: bool,
	daily_log_enabled:     bool,
}

// Returns the default profile for an agent actor.
agent_profile_default :: proc(
	actor_id: string,
	workspace_id: string,
	now: i64 = 0,
	allocator := context.allocator,
) -> protocol.Agent_Profile {
	ts := now if now > 0 else protocol.now_unix()
	return protocol.Agent_Profile{
		actor_id          = strings.clone(actor_id, allocator),
		workspace_id      = strings.clone(workspace_id, allocator),
		instructions      = "",
		model             = "",
		autonomy          = "on_request",
		send_mode         = "draft",
		runtime           = "hosted",
		enabled           = true,
		daily_turn_budget = nil,
		allowed_tools     = nil,
		accounts_agent_id = nil,
		created_at        = ts,
		updated_at        = ts,
	}
}

agent_profile_clone :: proc(
	p: protocol.Agent_Profile,
	allocator := context.allocator,
) -> protocol.Agent_Profile {
	out := protocol.Agent_Profile{
		actor_id          = strings.clone(p.actor_id, allocator),
		workspace_id      = strings.clone(p.workspace_id, allocator),
		instructions      = strings.clone(p.instructions, allocator),
		model             = strings.clone(p.model, allocator),
		autonomy          = strings.clone(p.autonomy, allocator),
		send_mode         = strings.clone(p.send_mode, allocator),
		runtime           = strings.clone(p.runtime, allocator),
		enabled           = p.enabled,
		daily_turn_budget = p.daily_turn_budget,
		allowed_tools     = nil,
		accounts_agent_id = nil,
		created_at        = p.created_at,
		updated_at        = p.updated_at,
	}
	if tools, has := p.allowed_tools.?; has {
		cloned := make([]string, len(tools), allocator)
		for t, i in tools {
			cloned[i] = strings.clone(t, allocator)
		}
		out.allowed_tools = cloned
	}
	if aid, has_aid := p.accounts_agent_id.?; has_aid {
		out.accounts_agent_id = strings.clone(aid, allocator)
	}
	if len(p.index_page_ids) > 0 {
		cloned := make([]string, len(p.index_page_ids), allocator)
		for id, i in p.index_page_ids {
			cloned[i] = strings.clone(id, allocator)
		}
		out.index_page_ids = cloned
	}
	if len(p.playbook_page_ids) > 0 {
		cloned := make([]string, len(p.playbook_page_ids), allocator)
		for id, i in p.playbook_page_ids {
			cloned[i] = strings.clone(id, allocator)
		}
		out.playbook_page_ids = cloned
	}
	out.daily_log_enabled = p.daily_log_enabled
	return out
}

destroy_agent_profiles :: proc(s: ^Store) {
	delete(s.agent_profiles)
}

// Server-side helper for #62 / #53 when caller already holds `s.mu`.
// Returns the agent's profile (synthesizing defaults for legacy agents without a row).
agent_profile_get_locked :: proc(
	s: ^Store,
	actor_id: string,
	allocator := context.temp_allocator,
) -> (
	profile: protocol.Agent_Profile,
	ok: bool,
) {
	act, aok := s.actors[actor_id]
	if !aok || act.kind != "agent" {
		return {}, false
	}
	if existing, pok := s.agent_profiles[actor_id]; pok {
		return agent_profile_clone(existing, allocator), true
	}
	return agent_profile_default(act.id, act.workspace_id, act.created_at, allocator), true
}

// Server-side helper for #62 / #53: retrieves an agent actor's profile by actor_id.
agent_profile_get :: proc(
	s: ^Store,
	actor_id: string,
	allocator := context.temp_allocator,
) -> (
	profile: protocol.Agent_Profile,
	ok: bool,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	return agent_profile_get_locked(s, actor_id, allocator)
}

// True when the actor is an agent whose profile is not paused. Caller holds `s.mu`.
agent_is_enabled_locked :: proc(s: ^Store, actor_id: string) -> bool {
	prof, ok := agent_profile_get_locked(s, actor_id)
	return ok && prof.enabled
}

// Returns the effective allowed tool list for a profile (resolving nil to DEFAULT_AGENT_ALLOWED_TOOLS).
agent_profile_effective_allowed_tools :: proc(
	profile: protocol.Agent_Profile,
	allocator := context.temp_allocator,
) -> []string {
	if tools, has := profile.allowed_tools.?; has {
		out := make([]string, len(tools), allocator)
		for t, i in tools {
			out[i] = strings.clone(t, allocator)
		}
		return out
	}
	defaults := DEFAULT_AGENT_ALLOWED_TOOLS
	out := make([]string, len(defaults), allocator)
	for t, i in defaults {
		out[i] = t
	}
	return out
}

// Server-side helper for #62 / #53: checks whether `tool_name` is permitted by `profile`.
// When `profile.allowed_tools` is nil, checks against DEFAULT_AGENT_ALLOWED_TOOLS.
// When `profile.allowed_tools` is an explicit empty slice `[]`, all tools are denied.
agent_tool_allowed :: proc(profile: protocol.Agent_Profile, tool_name: string) -> bool {
	if tool_name == "" {
		return false
	}
	if tools, has := profile.allowed_tools.?; has {
		for t in tools {
			if t == tool_name {
				return true
			}
		}
		return false
	}
	defaults := DEFAULT_AGENT_ALLOWED_TOOLS
	for t in defaults {
		if t == tool_name {
			return true
		}
	}
	return false
}

@(private)
validate_agent_model :: proc(raw: string) -> (clean: string, err_msg: string) {
	clean = strings.trim_space(raw)
	if clean == "" {
		return "", ""
	}
	if len(clean) > MAX_AGENT_MODEL_BYTES {
		return "", "model identifier is too long"
	}
	slash := strings.index_byte(clean, '/')
	if slash <= 0 || slash >= len(clean) - 1 {
		return "", "model must be a provider-prefixed identifier (e.g. anthropic/claude-opus-5-5)"
	}
	provider := clean[:slash]
	model_name := clean[slash + 1:]

	for i := 0; i < len(provider); i += 1 {
		ch := provider[i]
		is_alnum := (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')
		is_sep := ch == '-' || ch == '_'
		if i == 0 && !is_alnum {
			return "", "model provider prefix must start with a lowercase letter or digit"
		}
		if !is_alnum && !is_sep {
			return "", "model provider prefix must contain only lowercase letters, digits, '-' or '_'"
		}
	}
	for i := 0; i < len(model_name); i += 1 {
		ch := model_name[i]
		if ch <= 0x20 || ch >= 0x7f {
			return "", "model identifier must not contain whitespace or control characters"
		}
	}
	return clean, ""
}

@(private)
validate_agent_tool_name :: proc(raw: string) -> (clean: string, ok: bool) {
	clean = strings.trim_space(raw)
	if len(clean) == 0 || len(clean) > MAX_AGENT_TOOL_NAME_BYTES {
		return "", false
	}
	for i := 0; i < len(clean); i += 1 {
		ch := clean[i]
		valid :=
			(ch >= 'a' && ch <= 'z') ||
			(ch >= 'A' && ch <= 'Z') ||
			(ch >= '0' && ch <= '9') ||
			ch == '_' ||
			ch == '-' ||
			ch == ':' ||
			ch == '.'
		if !valid {
			return "", false
		}
	}
	return clean, true
}

@(private)
validate_accounts_agent_id :: proc(raw: string) -> (clean: Maybe(string), err_msg: string) {
	trimmed := strings.trim_space(raw)
	if trimmed == "" {
		return nil, ""
	}
	if len(trimmed) > MAX_ACCOUNTS_AGENT_ID_BYTES {
		return nil, "accounts_agent_id exceeds maximum length (128 bytes)"
	}
	for i := 0; i < len(trimmed); i += 1 {
		ch := trimmed[i]
		valid :=
			(ch >= 'a' && ch <= 'z') ||
			(ch >= 'A' && ch <= 'Z') ||
			(ch >= '0' && ch <= '9') ||
			ch == '_' ||
			ch == '-' ||
			ch == ':' ||
			ch == '.'
		if !valid {
			return nil, "accounts_agent_id contains invalid characters"
		}
	}
	return trimmed, ""
}

@(private)
validate_write_page_id :: proc(raw: string) -> (clean: string, ok: bool) {
	clean = strings.trim_space(raw)
	if len(clean) == 0 || len(clean) > MAX_WRITE_PAGE_ID_BYTES || clean == "." || clean == ".." {
		return "", false
	}
	for i := 0; i < len(clean); i += 1 {
		ch := clean[i]
		if ch <= 0x20 || ch >= 0x7f || ch == '/' || ch == '\\' || ch == '?' || ch == '#' || ch == '%' {
			return "", false
		}
	}
	return clean, true
}

@(private)
validate_write_page_id_list :: proc(raw: []string, field_name: string, allocator := context.temp_allocator) -> ([]string, string) {
	if len(raw) > MAX_AGENT_MEMORY_PAGES {
		return nil, fmt.tprintf("%s exceeds maximum count (%d)", field_name, MAX_AGENT_MEMORY_PAGES)
	}
	if len(raw) == 0 {
		return nil, ""
	}
	dedup := make([dynamic]string, 0, len(raw), allocator)
	seen := make(map[string]bool, len(raw), context.temp_allocator)
	for item in raw {
		clean, ok := validate_write_page_id(item)
		if !ok {
			return nil, fmt.tprintf("%s contains an invalid page id", field_name)
		}
		if !(clean in seen) {
			seen[clean] = true
			append(&dedup, strings.clone(clean, allocator))
		}
	}
	return dedup[:], ""
}

@(private)
validate_agent_profile_patch :: proc(
	patch: Agent_Profile_Patch,
	allocator := context.temp_allocator,
) -> (
	clean: Agent_Profile_Patch,
	err_msg: string,
) {
	clean = patch
	if patch.has_instructions {
		if len(patch.instructions) > MAX_AGENT_INSTRUCTIONS_BYTES {
			return {}, "instructions exceed maximum length (32 KiB)"
		}
	}
	if patch.has_model {
		m, merr := validate_agent_model(patch.model)
		if merr != "" {
			return {}, merr
		}
		clean.model = m
	}
	if patch.has_autonomy {
		if patch.autonomy != "on_request" && patch.autonomy != "suggest" && patch.autonomy != "act" {
			return {}, "autonomy must be 'on_request', 'suggest', or 'act'"
		}
	}
	if patch.has_send_mode {
		if patch.send_mode != "draft" && patch.send_mode != "direct" {
			return {}, "send_mode must be 'draft' or 'direct'"
		}
	}
	if patch.has_runtime {
		if patch.runtime != "hosted" && patch.runtime != "external" {
			return {}, "runtime must be 'hosted' or 'external'"
		}
	}
	if patch.has_daily_turn_budget {
		if budget, has := patch.daily_turn_budget.?; has {
			if budget < 0 {
				return {}, "daily_turn_budget must be >= 0"
			}
		}
	}
	if patch.has_allowed_tools {
		if tools, has := patch.allowed_tools.?; has {
			if len(tools) > MAX_AGENT_ALLOWED_TOOLS {
				return {}, "allowed_tools exceeds maximum count"
			}
			dedup := make([dynamic]string, 0, len(tools), allocator)
			seen := make(map[string]bool, len(tools), context.temp_allocator)
			for raw_t in tools {
				t, tok := validate_agent_tool_name(raw_t)
				if !tok {
					return {}, "allowed_tools contains an invalid tool name"
				}
				if !(t in seen) {
					seen[t] = true
					append(&dedup, strings.clone(t, allocator))
				}
			}
			clean.allowed_tools = dedup[:]
		}
	}
	if patch.has_accounts_agent_id {
		if aid, has_aid := patch.accounts_agent_id.?; has_aid {
			validated, aerr := validate_accounts_agent_id(aid)
			if aerr != "" {
				return {}, aerr
			}
			if s, ok := validated.?; ok {
				clean.accounts_agent_id = strings.clone(s, allocator)
			} else {
				clean.accounts_agent_id = nil
			}
		} else {
			clean.accounts_agent_id = nil
		}
	}
	if patch.has_index_page_ids {
		list, lerr := validate_write_page_id_list(patch.index_page_ids, "index_page_ids", allocator)
		if lerr != "" {
			return {}, lerr
		}
		clean.index_page_ids = list
	}
	if patch.has_playbook_page_ids {
		list, lerr := validate_write_page_id_list(patch.playbook_page_ids, "playbook_page_ids", allocator)
		if lerr != "" {
			return {}, lerr
		}
		clean.playbook_page_ids = list
	}
	return clean, ""
}

@(private)
parse_agent_profile_patch :: proc(
	obj: json.Object,
	allocator := context.temp_allocator,
) -> (
	patch: Agent_Profile_Patch,
	has_any: bool,
	err_msg: string,
) {
	if v, ok := obj["instructions"]; ok {
		has_any = true
		patch.has_instructions = true
		switch x in v {
		case json.String:
			patch.instructions = x
		case json.Null:
			patch.instructions = ""
		case json.Integer, json.Float, json.Boolean, json.Array, json.Object:
			return {}, false, "instructions must be a string"
		}
	}

	if v, ok := obj["model"]; ok {
		has_any = true
		patch.has_model = true
		switch x in v {
		case json.String:
			patch.model = x
		case json.Null:
			patch.model = ""
		case json.Integer, json.Float, json.Boolean, json.Array, json.Object:
			return {}, false, "model must be a string or null"
		}
	}

	if v, ok := obj["autonomy"]; ok {
		has_any = true
		patch.has_autonomy = true
		s, sok := v.(json.String)
		if !sok {
			return {}, false, "autonomy must be a string"
		}
		patch.autonomy = s
	}

	if v, ok := obj["send_mode"]; ok {
		has_any = true
		patch.has_send_mode = true
		s, sok := v.(json.String)
		if !sok {
			return {}, false, "send_mode must be a string"
		}
		patch.send_mode = s
	}

	if v, ok := obj["runtime"]; ok {
		has_any = true
		patch.has_runtime = true
		s, sok := v.(json.String)
		if !sok {
			return {}, false, "runtime must be a string"
		}
		patch.runtime = s
	}

	if v, ok := obj["enabled"]; ok {
		has_any = true
		patch.has_enabled = true
		b, bok := v.(json.Boolean)
		if !bok {
			return {}, false, "enabled must be a boolean"
		}
		patch.enabled = b
	}

	if v, ok := obj["daily_turn_budget"]; ok {
		has_any = true
		patch.has_daily_turn_budget = true
		switch x in v {
		case json.Null:
			patch.daily_turn_budget = nil
		case json.Integer:
			if x < i64(min(i32)) || x > i64(max(i32)) {
				return {}, false, "daily_turn_budget is out of range"
			}
			patch.daily_turn_budget = i32(x)
		case json.Float:
			if math.trunc(x) != x || x < f64(min(i32)) || x > f64(max(i32)) {
				return {}, false, "daily_turn_budget must be an integer or null"
			}
			patch.daily_turn_budget = i32(x)
		case json.String, json.Boolean, json.Array, json.Object:
			return {}, false, "daily_turn_budget must be an integer or null"
		}
	}

	if v, ok := obj["allowed_tools"]; ok {
		has_any = true
		patch.has_allowed_tools = true
		switch x in v {
		case json.Null:
			patch.allowed_tools = nil
		case json.Array:
			items := make([]string, len(x), allocator)
			for elem, i in x {
				es, esok := elem.(json.String)
				if !esok {
					return {}, false, "allowed_tools must be an array of strings or null"
				}
				items[i] = es
			}
			patch.allowed_tools = items
		case json.Integer, json.Float, json.Boolean, json.String, json.Object:
			return {}, false, "allowed_tools must be an array of strings or null"
		}
	}

	if v, ok := obj["accounts_agent_id"]; ok {
		has_any = true
		patch.has_accounts_agent_id = true
		switch x in v {
		case json.Null:
			patch.accounts_agent_id = nil
		case json.String:
			patch.accounts_agent_id = x
		case json.Integer, json.Float, json.Boolean, json.Array, json.Object:
			return {}, false, "accounts_agent_id must be a string or null"
		}
	}

	if v, ok := obj["index_page_ids"]; ok {
		has_any = true
		patch.has_index_page_ids = true
		switch x in v {
		case json.Null:
			patch.index_page_ids = nil
		case json.Array:
			items := make([]string, len(x), allocator)
			for elem, i in x {
				es, esok := elem.(json.String)
				if !esok {
					return {}, false, "index_page_ids must be an array of strings"
				}
				items[i] = es
			}
			patch.index_page_ids = items
		case json.Integer, json.Float, json.Boolean, json.String, json.Object:
			return {}, false, "index_page_ids must be an array of strings"
		}
	}

	if v, ok := obj["playbook_page_ids"]; ok {
		has_any = true
		patch.has_playbook_page_ids = true
		switch x in v {
		case json.Null:
			patch.playbook_page_ids = nil
		case json.Array:
			items := make([]string, len(x), allocator)
			for elem, i in x {
				es, esok := elem.(json.String)
				if !esok {
					return {}, false, "playbook_page_ids must be an array of strings"
				}
				items[i] = es
			}
			patch.playbook_page_ids = items
		case json.Integer, json.Float, json.Boolean, json.String, json.Object:
			return {}, false, "playbook_page_ids must be an array of strings"
		}
	}

	if v, ok := obj["daily_log_enabled"]; ok {
		has_any = true
		patch.has_daily_log_enabled = true
		b, bok := v.(json.Boolean)
		if !bok {
			return {}, false, "daily_log_enabled must be a boolean"
		}
		patch.daily_log_enabled = b
	}

	return patch, has_any, ""
}

@(private)
merge_agent_profile_patch :: proc(base, override: Agent_Profile_Patch) -> Agent_Profile_Patch {
	out := base
	if override.has_instructions {
		out.has_instructions = true
		out.instructions = override.instructions
	}
	if override.has_model {
		out.has_model = true
		out.model = override.model
	}
	if override.has_autonomy {
		out.has_autonomy = true
		out.autonomy = override.autonomy
	}
	if override.has_send_mode {
		out.has_send_mode = true
		out.send_mode = override.send_mode
	}
	if override.has_runtime {
		out.has_runtime = true
		out.runtime = override.runtime
	}
	if override.has_enabled {
		out.has_enabled = true
		out.enabled = override.enabled
	}
	if override.has_daily_turn_budget {
		out.has_daily_turn_budget = true
		out.daily_turn_budget = override.daily_turn_budget
	}
	if override.has_allowed_tools {
		out.has_allowed_tools = true
		out.allowed_tools = override.allowed_tools
	}
	if override.has_accounts_agent_id {
		out.has_accounts_agent_id = true
		out.accounts_agent_id = override.accounts_agent_id
	}
	if override.has_index_page_ids {
		out.has_index_page_ids = true
		out.index_page_ids = override.index_page_ids
	}
	if override.has_playbook_page_ids {
		out.has_playbook_page_ids = true
		out.playbook_page_ids = override.playbook_page_ids
	}
	if override.has_daily_log_enabled {
		out.has_daily_log_enabled = true
		out.daily_log_enabled = override.daily_log_enabled
	}
	return out
}

@(private)
apply_agent_profile_patch :: proc(
	base: protocol.Agent_Profile,
	patch: Agent_Profile_Patch,
	now: i64,
	allocator := context.allocator,
) -> protocol.Agent_Profile {
	updated := agent_profile_clone(base, allocator)
	if patch.has_instructions {
		updated.instructions = strings.clone(patch.instructions, allocator)
	}
	if patch.has_model {
		updated.model = strings.clone(patch.model, allocator)
	}
	if patch.has_autonomy {
		updated.autonomy = strings.clone(patch.autonomy, allocator)
	}
	if patch.has_send_mode {
		updated.send_mode = strings.clone(patch.send_mode, allocator)
	}
	if patch.has_runtime {
		updated.runtime = strings.clone(patch.runtime, allocator)
	}
	if patch.has_enabled {
		updated.enabled = patch.enabled
	}
	if patch.has_daily_turn_budget {
		updated.daily_turn_budget = patch.daily_turn_budget
	}
	if patch.has_allowed_tools {
		if tools, has := patch.allowed_tools.?; has {
			cloned := make([]string, len(tools), allocator)
			for t, i in tools {
				cloned[i] = strings.clone(t, allocator)
			}
			updated.allowed_tools = cloned
		} else {
			updated.allowed_tools = nil
		}
	}
	if patch.has_accounts_agent_id {
		if aid, has_aid := patch.accounts_agent_id.?; has_aid && aid != "" {
			updated.accounts_agent_id = strings.clone(aid, allocator)
		} else {
			updated.accounts_agent_id = nil
		}
	}
	if patch.has_index_page_ids {
		if len(patch.index_page_ids) > 0 {
			cloned := make([]string, len(patch.index_page_ids), allocator)
			for id, i in patch.index_page_ids {
				cloned[i] = strings.clone(id, allocator)
			}
			updated.index_page_ids = cloned
		} else {
			updated.index_page_ids = nil
		}
	}
	if patch.has_playbook_page_ids {
		if len(patch.playbook_page_ids) > 0 {
			cloned := make([]string, len(patch.playbook_page_ids), allocator)
			for id, i in patch.playbook_page_ids {
				cloned[i] = strings.clone(id, allocator)
			}
			updated.playbook_page_ids = cloned
		} else {
			updated.playbook_page_ids = nil
		}
	}
	if patch.has_daily_log_enabled {
		updated.daily_log_enabled = patch.daily_log_enabled
	}
	updated.updated_at = now
	return updated
}

@(private)
pg_upsert_agent_profile_locked :: proc(s: ^Store, p: protocol.Agent_Profile) -> string {
	if s.pg == nil {
		return ""
	}
	budget_param: pq.Param = nil
	if b, has := p.daily_turn_budget.?; has {
		budget_param = fmt.tprintf("%d", b)
	}
	tools_param: pq.Param = nil
	if tools, has := p.allowed_tools.?; has {
		tb, merr := json.marshal(tools, allocator = context.temp_allocator)
		if merr != nil {
			return "failed to marshal allowed_tools"
		}
		tools_param = string(tb)
	}
	accounts_agent_param: pq.Param = nil
	if aid, has_aid := p.accounts_agent_id.?; has_aid && aid != "" {
		accounts_agent_param = aid
	}
	idx_json := "[]"
	if len(p.index_page_ids) > 0 {
		if b, merr := json.marshal(p.index_page_ids, allocator = context.temp_allocator); merr == nil {
			idx_json = string(b)
		}
	}
	pb_json := "[]"
	if len(p.playbook_page_ids) > 0 {
		if b, merr := json.marshal(p.playbook_page_ids, allocator = context.temp_allocator); merr == nil {
			pb_json = string(b)
		}
	}
	return pg_exec_checked(
		s.pg,
		`INSERT INTO agent_profiles (
			actor_id, workspace_id, instructions, model, autonomy, send_mode, runtime,
			enabled, daily_turn_budget, allowed_tools, accounts_agent_id,
			index_page_ids, playbook_page_ids, daily_log_enabled, created_at, updated_at
		) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10::jsonb, $11, $12::jsonb, $13::jsonb, $14, $15, $16)
		ON CONFLICT (actor_id) DO UPDATE SET
			instructions      = EXCLUDED.instructions,
			model             = EXCLUDED.model,
			autonomy          = EXCLUDED.autonomy,
			send_mode         = EXCLUDED.send_mode,
			runtime           = EXCLUDED.runtime,
			enabled           = EXCLUDED.enabled,
			daily_turn_budget = EXCLUDED.daily_turn_budget,
			allowed_tools     = EXCLUDED.allowed_tools,
			accounts_agent_id = EXCLUDED.accounts_agent_id,
			index_page_ids    = EXCLUDED.index_page_ids,
			playbook_page_ids = EXCLUDED.playbook_page_ids,
			daily_log_enabled = EXCLUDED.daily_log_enabled,
			updated_at        = EXCLUDED.updated_at`,
		{
			p.actor_id,
			p.workspace_id,
			p.instructions,
			pq.opt_str(p.model),
			p.autonomy,
			p.send_mode,
			p.runtime,
			"true" if p.enabled else "false",
			budget_param,
			tools_param,
			accounts_agent_param,
			idx_json,
			pb_json,
			"true" if p.daily_log_enabled else "false",
			fmt.tprintf("%d", p.created_at),
			fmt.tprintf("%d", p.updated_at),
		},
	)
}

hydrate_agent_profiles_from_pg :: proc(s: ^Store) -> string {
	if s.pg == nil {
		return ""
	}
	res, ok := pq.exec_params(
		s.pg,
		"SELECT actor_id, workspace_id, instructions, model, autonomy, send_mode, runtime, enabled, daily_turn_budget, allowed_tools::text, accounts_agent_id, index_page_ids::text, playbook_page_ids::text, daily_log_enabled, created_at, updated_at FROM agent_profiles",
		nil,
	)
	if res == nil || !ok {
		defer if res != nil { pq.PQclear(res) }
		return fmt.tprintf("hydrate agent_profiles failed: %s", pq.result_error(res))
	}
	defer pq.PQclear(res)

	for i := 0; i < pq.row_count(res); i += 1 {
		p := protocol.Agent_Profile{
			actor_id          = pq.cell_string(res, i, 0),
			workspace_id      = pq.cell_string(res, i, 1),
			instructions      = pq.cell_string(res, i, 2),
			model             = pq.cell_string(res, i, 3),
			autonomy          = pq.cell_string(res, i, 4),
			send_mode         = pq.cell_string(res, i, 5),
			runtime           = pq.cell_string(res, i, 6),
			enabled           = pq.cell_bool(res, i, 7),
			daily_log_enabled = pq.cell_bool(res, i, 13),
			created_at        = pq.cell_i64(res, i, 14),
			updated_at        = pq.cell_i64(res, i, 15),
		}
		if pq.PQgetisnull(res, c.int(i), 8) == 0 {
			p.daily_turn_budget = pq.cell_i32(res, i, 8)
		}
		if pq.PQgetisnull(res, c.int(i), 9) == 0 {
			raw_tools := pq.cell_string(res, i, 9, context.temp_allocator)
			parsed_tools: []string
			if uerr := json.unmarshal(transmute([]byte)raw_tools, &parsed_tools, allocator = context.allocator); uerr == nil {
				p.allowed_tools = parsed_tools
			}
		}
		if pq.PQgetisnull(res, c.int(i), 10) == 0 {
			aid := pq.cell_string(res, i, 10)
			if aid != "" {
				p.accounts_agent_id = aid
			}
		}
		if pq.PQgetisnull(res, c.int(i), 11) == 0 {
			raw_idx := pq.cell_string(res, i, 11, context.temp_allocator)
			parsed_idx: []string
			if uerr := json.unmarshal(transmute([]byte)raw_idx, &parsed_idx, allocator = context.allocator); uerr == nil {
				p.index_page_ids = parsed_idx
			}
		}
		if pq.PQgetisnull(res, c.int(i), 12) == 0 {
			raw_pb := pq.cell_string(res, i, 12, context.temp_allocator)
			parsed_pb: []string
			if uerr := json.unmarshal(transmute([]byte)raw_pb, &parsed_pb, allocator = context.allocator); uerr == nil {
				p.playbook_page_ids = parsed_pb
			}
		}
		s.agent_profiles[p.actor_id] = p
	}
	return ""
}

// Spawns an agent actor and creates its 1:1 agent_profiles record (with optional overrides).
EXTERNAL_THREADS_TOOL_NAME :: "external_threads"

@(private)
patch_explicitly_grants_tool :: proc(patch: Agent_Profile_Patch, tool_name: string) -> bool {
	if !patch.has_allowed_tools {
		return false
	}
	tools, has_tools := patch.allowed_tools.?
	if !has_tools {
		return false
	}
	for t in tools {
		if t == tool_name {
			return true
		}
	}
	return false
}

// Reports whether `actor` is allowed to attach or update `external_thread` metadata on a root
// message. Strictly restricted to external-runtime bridge agents: either provisioned via the
// suite-app bridge endpoint (`integration-bridge` token) or explicitly granted the admin-only
// `external_threads` capability in `profile.allowed_tools`. Caller holds `s.mu`.
actor_can_manage_external_thread_locked :: proc(
	s: ^Store,
	actor: protocol.Actor,
	via_hosted_runtime := false,
) -> bool {
	if actor.kind != "agent" || via_hosted_runtime {
		return false
	}
	prof, pok := agent_profile_get_locked(s, actor.id, context.temp_allocator)
	if !pok || prof.runtime != "external" {
		return false
	}
	return actor_is_integration_bridge_locked(s, actor.id) || agent_tool_allowed(prof, EXTERNAL_THREADS_TOOL_NAME)
}

store_create_agent_with_profile :: proc(
	s: ^Store,
	owner: protocol.Actor,
	workspace_id: string,
	handle: string,
	display_name: string,
	patch := Agent_Profile_Patch{},
) -> (
	res: Agent_Result,
	evt: protocol.Event,
	err_msg: string,
) {
	clean_patch, verr := validate_agent_profile_patch(patch, context.temp_allocator)
	if verr != "" {
		return {}, {}, verr
	}

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if owner.workspace_id != workspace_id {
		return {}, {}, "forbidden: workspace mismatch"
	}
	if owner.kind != "human" {
		return {}, {}, "forbidden: only human actors can spawn agents"
	}
	if clean_patch.has_accounts_agent_id {
		if _, has_aid := clean_patch.accounts_agent_id.?; has_aid {
			if !actor_is_workspace_admin_locked(s, owner) {
				return {}, {}, "forbidden: workspace admin required to set accounts_agent_id"
			}
		}
	}
	if patch_explicitly_grants_tool(clean_patch, EXTERNAL_THREADS_TOOL_NAME) {
		if !actor_is_workspace_admin_locked(s, owner) {
			return {}, {}, "forbidden: workspace admin required to grant external_threads"
		}
	}
	if handle == "" {
		return {}, {}, "handle is required"
	}
	for _, existing in s.actors {
		if existing.workspace_id == workspace_id && existing.handle == handle {
			return {}, {}, "handle already exists in workspace"
		}
	}

	now := protocol.now_unix()
	agent := protocol.Actor{
		id             = protocol.new_id("agt"),
		workspace_id   = strings.clone(workspace_id),
		kind           = "agent",
		handle         = strings.clone(handle),
		display_name   = strings.clone(display_name if display_name != "" else handle),
		avatar_url     = "",
		owner_actor_id = strings.clone(owner.id),
		status         = "active",
		created_at     = now,
	}

	base_profile := agent_profile_default(agent.id, agent.workspace_id, now, context.temp_allocator)
	profile := apply_agent_profile_patch(base_profile, clean_patch, now, context.allocator)

	if s.pg != nil {
		if perr := pg_exec_checked(
			s.pg,
			"INSERT INTO actors (id, workspace_id, kind, handle, display_name, owner_actor_id, status, created_at) VALUES ($1, $2, 'agent', $3, $4, $5, 'active', $6)",
			{agent.id, agent.workspace_id, agent.handle, agent.display_name, agent.owner_actor_id, fmt.tprintf("%d", now)},
		); perr != "" {
			return {}, {}, perr
		}
		if perr := pg_upsert_agent_profile_locked(s, profile); perr != "" {
			return {}, {}, perr
		}
	}

	s.actors[agent.id] = agent
	s.agent_profiles[agent.id] = profile

	token := issue_token_locked(s, workspace_id, agent.id, "agent-primary")
	_ = record_audit_log_locked(
		s,
		workspace_id,
		owner.id,
		"agent.created",
		agent.id,
		fmt.tprintf("Spawned agent @%s (%s)", agent.handle, agent.display_name),
	)
	evt = append_event_locked(s, workspace_id, "", owner.id, "agent.profile_updated", profile)

	return Agent_Result{actor = agent, token = token, profile = agent_profile_clone(profile, context.temp_allocator)}, evt, ""
}

// Fetches an agent's profile. Never exposed to non-members of the agent's workspace.
// Workspace members (for transparency) and the agent itself can read it.
store_get_agent_profile :: proc(
	s: ^Store,
	requester: protocol.Actor,
	actor_id: string,
	allocator := context.temp_allocator,
) -> (
	profile: protocol.Agent_Profile,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	target_id := requester.id if actor_id == "me" else actor_id
	target, ok := s.actors[target_id]
	if !ok || target.kind != "agent" || target.workspace_id != requester.workspace_id {
		return {}, "agent not found"
	}

	prof, pok := agent_profile_get_locked(s, target.id, allocator)
	if !pok {
		return {}, "agent not found"
	}
	return prof, ""
}

// Updates an agent's profile. Strictly limited to the agent's owner or a workspace admin.
store_update_agent_profile :: proc(
	s: ^Store,
	requester: protocol.Actor,
	actor_id: string,
	patch: Agent_Profile_Patch,
	allocator := context.temp_allocator,
) -> (
	profile: protocol.Agent_Profile,
	evt: protocol.Event,
	err_msg: string,
) {
	clean_patch, verr := validate_agent_profile_patch(patch, context.temp_allocator)
	if verr != "" {
		return {}, {}, verr
	}

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	target, ok := s.actors[actor_id]
	if !ok || target.kind != "agent" || target.workspace_id != requester.workspace_id {
		return {}, {}, "agent not found"
	}

	is_owner := requester.kind == "human" && requester.status == "active" && target.owner_actor_id == requester.id
	is_admin := actor_is_workspace_admin_locked(s, requester)
	if !is_owner && !is_admin {
		return {}, {}, "forbidden: agent owner or workspace admin required"
	}
	if clean_patch.has_accounts_agent_id && !is_admin {
		return {}, {}, "forbidden: workspace admin required to modify accounts_agent_id"
	}

	now := protocol.now_unix()
	current, _ := agent_profile_get_locked(s, target.id, context.temp_allocator)
	if !is_admin &&
	   patch_explicitly_grants_tool(clean_patch, EXTERNAL_THREADS_TOOL_NAME) &&
	   !agent_tool_allowed(current, EXTERNAL_THREADS_TOOL_NAME) {
		return {}, {}, "forbidden: workspace admin required to grant external_threads"
	}
	updated := apply_agent_profile_patch(current, clean_patch, now, context.allocator)

	if s.pg != nil {
		if perr := pg_upsert_agent_profile_locked(s, updated); perr != "" {
			return {}, {}, perr
		}
	}

	s.agent_profiles[target.id] = updated

	_ = record_audit_log_locked(
		s,
		target.workspace_id,
		requester.id,
		"agent.profile_updated",
		target.id,
		fmt.tprintf(
			"Updated profile for @%s (autonomy=%s, send_mode=%s, runtime=%s, enabled=%v)",
			target.handle,
			updated.autonomy,
			updated.send_mode,
			updated.runtime,
			updated.enabled,
		),
	)

	resp := agent_profile_clone(updated, allocator)
	evt = append_event_locked(s, target.workspace_id, "", requester.id, "agent.profile_updated", resp)
	return resp, evt, ""
}

// HTTP handler for POST /v1/workspaces/:ws/agents (supports optional flat or nested profile fields).
handle_create_agent_request :: proc(
	srv: ^Server,
	req: Http_Request,
	actor: protocol.Actor,
	ws_id: string,
) -> Http_Response {
	val, perr := json.parse(transmute([]byte)req.body, allocator = context.temp_allocator)
	if perr != .None {
		return json_error(400, "invalid JSON body")
	}
	obj, is_obj := val.(json.Object)
	if !is_obj {
		return json_error(400, "JSON object expected")
	}

	handle := ""
	if hv, ok := obj["handle"]; ok {
		hs, hsok := hv.(json.String)
		if !hsok {
			return json_error(400, "handle must be a string")
		}
		handle = hs
	}
	display_name := ""
	if dv, ok := obj["display_name"]; ok {
		switch x in dv {
		case json.String:
			display_name = x
		case json.Null:
			display_name = ""
		case json.Integer, json.Float, json.Boolean, json.Array, json.Object:
			return json_error(400, "display_name must be a string")
		}
	}

	patch := Agent_Profile_Patch{}
	if pv, has_nested := obj["profile"]; has_nested {
		if _, is_null := pv.(json.Null); !is_null {
			pobj, pok := pv.(json.Object)
			if !pok {
				return json_error(400, "profile must be an object")
			}
			nested_patch, _, nerr := parse_agent_profile_patch(pobj, context.temp_allocator)
			if nerr != "" {
				return json_error(400, nerr)
			}
			patch = nested_patch
		}
	}
	flat_patch, _, ferr := parse_agent_profile_patch(obj, context.temp_allocator)
	if ferr != "" {
		return json_error(400, ferr)
	}
	patch = merge_agent_profile_patch(patch, flat_patch)

	res, evt, serr := store_create_agent_with_profile(&srv.store, actor, ws_id, handle, display_name, patch)
	if serr != "" {
		return json_error(403 if strings.has_prefix(serr, "forbidden") else 400, serr)
	}
	if evt.id != "" {
		hub_broadcast_event(&srv.hub, evt)
	}
	return json_response(201, res)
}

// HTTP handler for /v1/agents/:actor_id/profile (GET, PATCH).
handle_agent_profile_route :: proc(
	srv: ^Server,
	req: Http_Request,
	actor: protocol.Actor,
	segs: []string,
) -> Http_Response {
	if len(segs) == 4 && segs[3] == "profile" {
		target_id := segs[2]
		if req.method == "GET" {
			prof, serr := store_get_agent_profile(&srv.store, actor, target_id)
			if serr != "" {
				status := 404
				if strings.has_prefix(serr, "forbidden") {
					status = 403
				}
				return json_error(status, serr)
			}
			prof.client_name = agent_client_get(&srv.agent_clients, prof.actor_id, context.temp_allocator)
			return json_response(200, prof)
		}
		if req.method == "PATCH" {
			val, perr := json.parse(transmute([]byte)req.body, allocator = context.temp_allocator)
			if perr != .None {
				return json_error(400, "invalid JSON body")
			}
			obj, is_obj := val.(json.Object)
			if !is_obj {
				return json_error(400, "JSON object expected")
			}
			patch, _, ferr := parse_agent_profile_patch(obj, context.temp_allocator)
			if ferr != "" {
				return json_error(400, ferr)
			}
			prev_prof, prev_ok := agent_profile_get(&srv.store, target_id)
			prof, evt, serr := store_update_agent_profile(&srv.store, actor, target_id, patch)
			if serr != "" {
				status := 400
				if strings.has_prefix(serr, "forbidden") {
					status = 403
				} else if serr == "agent not found" {
					status = 404
				}
				return json_error(status, serr)
			}
			hub_broadcast_event(&srv.hub, evt)
			write_token_cache_invalidate_agent(&srv.write_tokens, prof.actor_id)
			if patch.has_enabled && (!prev_ok || prev_prof.enabled != prof.enabled) {
				server_broadcast_agent_sync_listening_updates(srv, prof.actor_id)
			}
			if prof.enabled {
				trigger_notifier_wake(&srv.trigger_notifier)
			}
			prof.client_name = agent_client_get(&srv.agent_clients, prof.actor_id, context.temp_allocator)
			return json_response(200, prof)
		}
	}
	return json_error(404, "not found")
}
