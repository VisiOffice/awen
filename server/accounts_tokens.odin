package server

import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:httpclient"
import "awen:protocol"

// Accounts agent identity & Write token exchange (#81, VisiGrid/VisiGrid-api#201, VisiOffice/visiwrite-web#105).
//
// Awen exchanges its OIDC client credentials (HTTP Basic) at Accounts `POST /api/apps/agent-token`
// for a short-lived RS256 `at+jwt` (<= 300s) scoped to VisiWrite. All `sub` and `ctx` claims are
// computed strictly server-side from the agent's currently claimed trigger; workers cannot pass or
// widen context. Token values are NEVER logged.

DEFAULT_ACCOUNTS_AGENT_TOKEN_PATH :: "/api/apps/agent-token"
DEFAULT_ACCOUNTS_WRITE_AUDIENCE :: "write"
WRITE_TOKEN_REFRESH_MARGIN_SECS :: i64(30)
MAX_ACCOUNTS_CONTEXT_BYTES :: 2048
MAX_WRITE_TOKEN_TTL_SECS :: i64(300)

Write_Token_Context :: struct {
	channels: []string, // sorted, deduplicated Awen channel IDs
	personal: bool,     // true ONLY for a 1:1 DM between asker and agent (never in scheduled mode)
	mode:     string,   // "asked" | "scheduled"
}

Write_Token_Derived :: struct {
	workspace_id:      string,
	organisation_id:   string, // ws.external_org_id (VisiOffice Accounts organisation ID)
	agent_actor_id:    string,
	accounts_agent_id: string,
	sub:               string, // asking member's Accounts subject; empty (omitted) in scheduled mode
	ctx:               Write_Token_Context,
}

Write_Token_Result :: struct {
	token:      string `json:"token"`,
	expires_at: i64    `json:"expires_at"`,
}

Write_Token_Error :: struct {
	http_status:    int,
	code:           string,
	message:        string,
	accounts_error: string,
	admin_notice:   bool,
}

@(private)
Cached_Write_Token :: struct {
	key:            string, // heap-allocated map key freed via write_token_cache_delete_entry_locked
	agent_actor_id: string,
	token:          string,
	expires_at:     i64,
	cached_at:      i64,
}

Write_Token_Cache :: struct {
	mu:        sync.Mutex,
	allocator: mem.Allocator,
	entries:   map[string]Cached_Write_Token,
}

write_token_cache_init :: proc(c: ^Write_Token_Cache, allocator := context.allocator) {
	c.allocator = allocator
	c.entries = make(map[string]Cached_Write_Token, allocator)
}

@(private)
write_token_cache_delete_entry_locked :: proc(c: ^Write_Token_Cache, key: string) {
	entry, ok := c.entries[key]
	if !ok {
		return
	}
	delete_key(&c.entries, key)
	delete(entry.key, c.allocator)
	delete(entry.agent_actor_id, c.allocator)
	delete(entry.token, c.allocator)
}

write_token_cache_destroy :: proc(c: ^Write_Token_Cache) {
	sync.mutex_lock(&c.mu)
	defer sync.mutex_unlock(&c.mu)
	for _, entry in c.entries {
		delete(entry.key, c.allocator)
		delete(entry.agent_actor_id, c.allocator)
		delete(entry.token, c.allocator)
	}
	delete(c.entries)
}

write_token_cache_invalidate_agent :: proc(c: ^Write_Token_Cache, agent_actor_id: string) {
	if agent_actor_id == "" {
		return
	}
	sync.mutex_lock(&c.mu)
	defer sync.mutex_unlock(&c.mu)
	to_remove := make([dynamic]string, 0, 4, context.temp_allocator)
	for k, v in c.entries {
		if v.agent_actor_id == agent_actor_id {
			append(&to_remove, k)
		}
	}
	for k in to_remove {
		write_token_cache_delete_entry_locked(c, k)
	}
}

write_token_cache_invalidate_actors :: proc(c: ^Write_Token_Cache, actor_ids: []string) {
	for id in actor_ids {
		write_token_cache_invalidate_agent(c, id)
	}
}

// Builds a collision-free SHA-256 cache key over all identity fields and the exact
// post-truncation `ctx_json` sent to Accounts. Length-prefixed `\x00`-separated framing
// prevents collisions with delimiters (such as `|` in OIDC `sub` values).
@(private)
write_token_cache_key :: proc(
	agent_actor_id: string,
	accounts_agent_id: string,
	organisation_id: string,
	audience: string,
	scope: string,
	eff_sub: string,
	ctx_json: string,
	allocator := context.temp_allocator,
) -> string {
	b := strings.builder_make(0, 256 + len(ctx_json), context.temp_allocator)
	parts := [7]string{
		agent_actor_id,
		accounts_agent_id,
		organisation_id,
		audience,
		scope,
		eff_sub,
		ctx_json,
	}
	for part in parts {
		fmt.sbprintf(&b, "%d:", len(part))
		strings.write_string(&b, part)
		strings.write_byte(&b, 0)
	}
	digest: [32]byte
	hash.hash_string_to_buffer(.SHA256, strings.to_string(b), digest[:])
	enc := hex.encode(digest[:], context.temp_allocator)
	return strings.to_lower(string(enc), allocator)
}

@(private)
write_token_cache_get :: proc(
	c: ^Write_Token_Cache,
	key: string,
	now: i64,
	allocator := context.temp_allocator,
) -> (
	res: Write_Token_Result,
	hit: bool,
) {
	sync.mutex_lock(&c.mu)
	defer sync.mutex_unlock(&c.mu)

	entry, ok := c.entries[key]
	if !ok {
		return {}, false
	}
	if entry.expires_at - WRITE_TOKEN_REFRESH_MARGIN_SECS <= now {
		write_token_cache_delete_entry_locked(c, key)
		return {}, false
	}
	return Write_Token_Result{
		token      = strings.clone(entry.token, allocator),
		expires_at = entry.expires_at,
	}, true
}

@(private)
write_token_cache_put :: proc(
	c: ^Write_Token_Cache,
	key: string,
	agent_actor_id: string,
	token: string,
	expires_at: i64,
	now: i64,
) {
	sync.mutex_lock(&c.mu)
	defer sync.mutex_unlock(&c.mu)

	// Opportunistically prune entries within the refresh margin.
	expired_keys := make([dynamic]string, 0, 8, context.temp_allocator)
	for k, existing in c.entries {
		if existing.expires_at - WRITE_TOKEN_REFRESH_MARGIN_SECS <= now {
			append(&expired_keys, k)
		}
	}
	for k in expired_keys {
		write_token_cache_delete_entry_locked(c, k)
	}

	// Free any existing entry for `key` before overwriting or discarding short-lived tokens.
	write_token_cache_delete_entry_locked(c, key)

	// Only cache tokens that still have useful lifetime beyond the refresh margin.
	if expires_at - WRITE_TOKEN_REFRESH_MARGIN_SECS <= now {
		return
	}

	owned_key := strings.clone(key, c.allocator)
	c.entries[owned_key] = Cached_Write_Token{
		key            = owned_key,
		agent_actor_id = strings.clone(agent_actor_id, c.allocator),
		token          = strings.clone(token, c.allocator),
		expires_at     = expires_at,
		cached_at      = now,
	}
}

// --- Configuration helpers ---

accounts_effective_base_url :: proc(cfg: Config) -> string {
	base := strings.trim_space(cfg.accounts_base_url)
	if base == "" {
		base = strings.trim_space(cfg.oidc_issuer)
	}
	return strings.trim_right(base, "/")
}

accounts_effective_agent_token_path :: proc(cfg: Config, allocator := context.temp_allocator) -> string {
	p := strings.trim_space(cfg.accounts_agent_token_path)
	if p == "" {
		return DEFAULT_ACCOUNTS_AGENT_TOKEN_PATH
	}
	if !strings.has_prefix(p, "/") {
		return fmt.aprintf("/%s", p, allocator = allocator)
	}
	return p
}

accounts_effective_write_audience :: proc(cfg: Config) -> string {
	aud := strings.trim_space(cfg.accounts_write_audience)
	if aud == "" {
		return DEFAULT_ACCOUNTS_WRITE_AUDIENCE
	}
	return aud
}

is_valid_write_token_scope :: proc(scope: string) -> bool {
	return scope == "wiki:read" || scope == "wiki:write"
}

// Checks whether the agent profile's `allowed_tools` authorizes at least one VisiWrite tool
// corresponding to `scope`. Uses `agent_tool_allowed` so `nil` resolves to DEFAULT_AGENT_ALLOWED_TOOLS
// (which includes read-only `search_pages` and `read_page`, NOT write tools) and `[]` denies all.
@(private)
agent_profile_allows_write_scope :: proc(prof: protocol.Agent_Profile, scope: string) -> bool {
	switch scope {
	case "wiki:read":
		return agent_tool_allowed(prof, "search_pages") ||
			agent_tool_allowed(prof, "read_page") ||
			agent_tool_allowed(prof, "page_history") ||
			agent_tool_allowed(prof, "search_glossary")
	case "wiki:write":
		return agent_tool_allowed(prof, "edit_page") ||
			agent_tool_allowed(prof, "create_page") ||
			agent_tool_allowed(prof, "undo_page_change") ||
			agent_tool_allowed(prof, "save_glossary_term") ||
			agent_tool_allowed(prof, "delete_glossary_term")
	}
	return false
}

// --- Centralized Accounts refusal-code mapping (VisiGrid/VisiGrid-api#201) ---
//
// Keep ALL upstream refusal codes mapped in this single procedure so adjustments
// when Accounts #201 ships only touch one place.
map_accounts_refusal_code :: proc(raw_code: string, http_status: int, allocator := context.temp_allocator) -> Write_Token_Error {
	code := strings.to_lower(strings.trim_space(raw_code), context.temp_allocator)

	switch code {
	case "agent_disabled", "disabled":
		return Write_Token_Error{
			http_status    = 403,
			code           = "accounts_agent_disabled",
			message        = "This agent is disabled in VisiOffice Accounts. Re-enable it in Accounts admin to restore VisiWrite access.",
			accounts_error = strings.clone(raw_code, allocator),
			admin_notice   = true,
		}
	case "unknown_agent", "agent_not_found", "not_found":
		return Write_Token_Error{
			http_status    = 404,
			code           = "accounts_agent_not_found",
			message        = "The linked agent was not found in VisiOffice Accounts. Check accounts_agent_id in agent settings.",
			accounts_error = strings.clone(raw_code, allocator),
			admin_notice   = true,
		}
	case "agent_wrong_org", "org_mismatch", "agent_not_in_org":
		return Write_Token_Error{
			http_status    = 403,
			code           = "accounts_agent_wrong_org",
			message        = "The linked Accounts agent does not belong to this workspace's organisation.",
			accounts_error = strings.clone(raw_code, allocator),
			admin_notice   = true,
		}
	case "agent_not_enabled_for_app", "agent_not_enabled_for_calling_app", "calling_app_not_enabled", "source_app_not_enabled", "not_enabled_for_calling_app", "not_enabled_for_awen":
		return Write_Token_Error{
			http_status    = 403,
			code           = "accounts_agent_not_enabled_for_awen",
			message        = "This agent is not enabled for Awen in VisiOffice Accounts. Enable Awen for this agent in Accounts admin.",
			accounts_error = strings.clone(raw_code, allocator),
			admin_notice   = true,
		}
	case "agent_not_enabled_for_audience", "audience_app_not_enabled", "target_app_not_enabled", "not_enabled_for_audience", "not_enabled_for_write":
		return Write_Token_Error{
			http_status    = 403,
			code           = "accounts_agent_not_enabled_for_write",
			message        = "This agent is not enabled for VisiWrite in VisiOffice Accounts. Enable VisiWrite for this agent in Accounts admin.",
			accounts_error = strings.clone(raw_code, allocator),
			admin_notice   = true,
		}
	case "scope_not_allowed", "invalid_scope", "multiple_scopes", "multiple_scopes_not_allowed":
		return Write_Token_Error{
			http_status    = 403,
			code           = "accounts_scope_not_allowed",
			message        = "This agent is not permitted the requested VisiWrite scope in VisiOffice Accounts. Grant the scope in Accounts admin.",
			accounts_error = strings.clone(raw_code, allocator),
			admin_notice   = true,
		}
	case "sub_not_member", "sub_not_a_member", "not_a_member", "member_not_found":
		return Write_Token_Error{
			http_status    = 403,
			code           = "accounts_sub_not_member",
			message        = "The asking member is not an active member of this organisation in VisiOffice Accounts.",
			accounts_error = strings.clone(raw_code, allocator),
			admin_notice   = false,
		}
	case "member_app_not_allowed":
		return Write_Token_Error{
			http_status    = 403,
			code           = "accounts_member_app_not_allowed",
			message        = "The asking member does not have access to VisiWrite in VisiOffice Accounts.",
			accounts_error = strings.clone(raw_code, allocator),
			admin_notice   = false,
		}
	case "app_not_permitted":
		return Write_Token_Error{
			http_status    = 403,
			code           = "accounts_app_not_permitted",
			message        = "Awen is not permitted to request agent tokens from VisiOffice Accounts (agent_tokens disabled on trusted app).",
			accounts_error = strings.clone(raw_code, allocator),
			admin_notice   = true,
		}
	case "unknown_audience":
		return Write_Token_Error{
			http_status    = 502,
			code           = "accounts_unknown_audience",
			message        = "VisiOffice Accounts does not accept agent tokens for this audience. Check AWEN_ACCOUNTS_WRITE_AUDIENCE (default \"write\") against Accounts' agent_audiences.",
			accounts_error = strings.clone(raw_code, allocator),
			admin_notice   = true,
		}
	case "invalid_context":
		return Write_Token_Error{
			http_status    = 400,
			code           = "accounts_invalid_context",
			message        = "VisiOffice Accounts rejected the agent token context as invalid.",
			accounts_error = strings.clone(raw_code, allocator),
			admin_notice   = false,
		}
	case "invalid_client", "unauthorized":
		return Write_Token_Error{
			http_status    = 502,
			code           = "accounts_auth_failed",
			message        = "Awen failed to authenticate with VisiOffice Accounts using its OIDC client credentials.",
			accounts_error = strings.clone(raw_code, allocator),
			admin_notice   = true,
		}
	}

	if http_status == 401 {
		return Write_Token_Error{
			http_status    = 502,
			code           = "accounts_auth_failed",
			message        = "Awen failed to authenticate with VisiOffice Accounts using its OIDC client credentials.",
			accounts_error = strings.clone(raw_code, allocator),
			admin_notice   = true,
		}
	}

	mapped_status := 502
	if http_status == 400 || http_status == 403 || http_status == 404 {
		mapped_status = http_status
	}
	msg := fmt.aprintf("VisiOffice Accounts refused the agent token request (status=%d)", http_status, allocator = allocator)
	if code != "" {
		msg = fmt.aprintf("VisiOffice Accounts refused the agent token request (%s)", raw_code, allocator = allocator)
	}
	return Write_Token_Error{
		http_status    = mapped_status,
		code           = "accounts_token_refused",
		message        = msg,
		accounts_error = strings.clone(raw_code, allocator),
		admin_notice   = mapped_status == 403,
	}
}

// --- Server-side trigger -> (sub, ctx) derivation ---

// True strictly when `ch` is a 1:1 DM whose exact member set is `{agent_id, asker_id}` (size 2).
@(private)
is_direct_1to1_dm_locked :: proc(s: ^Store, ch: protocol.Channel, agent_id, asker_id: string) -> bool {
	if ch.kind != "dm" || agent_id == "" || asker_id == "" || agent_id == asker_id {
		return false
	}
	count := 0
	has_agent := false
	has_asker := false
	for _, cm in s.members {
		if cm.channel_id != ch.id {
			continue
		}
		count += 1
		if cm.actor_id == agent_id {
			has_agent = true
		} else if cm.actor_id == asker_id {
			has_asker = true
		} else {
			return false
		}
	}
	return count == 2 && has_agent && has_asker
}

// Derives the Accounts agent ID, organisation ID, member subject (`sub`), and narrowed `ctx`
// strictly from a trigger that belongs to `agent_actor_id` and is currently `claimed`
// (and not claim-expired). When `scope` is non-empty, also enforces `profile.allowed_tools`.
store_derive_write_token_context :: proc(
	s: ^Store,
	agent_actor_id: string,
	trigger_id: string,
	scope: string = "",
	claim_timeout_secs: i64 = DEFAULT_TRIGGER_CLAIM_TIMEOUT_SECS,
	now_override: i64 = 0,
	allocator := context.temp_allocator,
) -> (
	derived: Write_Token_Derived,
	err: Write_Token_Error,
) {
	clean_tid := strings.trim_space(trigger_id)
	if clean_tid == "" {
		return {}, Write_Token_Error{
			http_status = 400,
			code        = "trigger_id_required",
			message     = "trigger_id is required",
		}
	}

	now := now_override if now_override > 0 else protocol.now_unix()
	eff_timeout := claim_timeout_secs if claim_timeout_secs > 0 else DEFAULT_TRIGGER_CLAIM_TIMEOUT_SECS

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	agent, aok := s.actors[agent_actor_id]
	if !aok || agent.kind != "agent" || agent.status != "active" {
		return {}, Write_Token_Error{
			http_status = 403,
			code        = "agent_not_active",
			message     = "forbidden: active agent actor required",
		}
	}

	prof, pok := agent_profile_get_locked(s, agent.id, context.temp_allocator)
	if !pok || !prof.enabled {
		return {}, Write_Token_Error{
			http_status = 403,
			code        = "agent_paused",
			message     = "forbidden: target agent is paused",
		}
	}

	ws, ws_ok := s.workspaces[agent.workspace_id]
	org_id := strings.trim_space(ws.external_org_id) if ws_ok else ""
	if !ws_ok || org_id == "" {
		return {}, Write_Token_Error{
			http_status  = 422,
			code         = "workspace_not_linked_to_accounts",
			message      = "This workspace is not linked to a VisiOffice organisation in Accounts.",
			admin_notice = true,
		}
	}

	accounts_agent_id, has_link := prof.accounts_agent_id.?
	if !has_link || strings.trim_space(accounts_agent_id) == "" {
		return {}, Write_Token_Error{
			http_status  = 422,
			code         = "agent_not_linked",
			message      = "This agent is not linked to a VisiOffice Accounts agent. Set accounts_agent_id on the agent profile.",
			admin_notice = true,
		}
	}

	tr, tok := s.agent_triggers[clean_tid]
	if !tok || tr.workspace_id != agent.workspace_id {
		return {}, Write_Token_Error{
			http_status = 404,
			code        = "trigger_not_found",
			message     = "trigger not found",
		}
	}
	if tr.agent_actor_id != agent.id {
		return {}, Write_Token_Error{
			http_status = 403,
			code        = "trigger_wrong_agent",
			message     = "forbidden: trigger belongs to another agent",
		}
	}
	if tr.state != "claimed" {
		return {}, Write_Token_Error{
			http_status = 409,
			code        = "trigger_not_claimed",
			message     = "conflict: trigger is not currently claimed by this agent",
		}
	}
	if tr.claimed_at > 0 && tr.claimed_at + eff_timeout <= now {
		return {}, Write_Token_Error{
			http_status = 409,
			code        = "trigger_claim_expired",
			message     = "conflict: trigger claim has expired",
		}
	}

	trigger_ch, chok := s.channels[tr.channel_id]
	if !chok || trigger_ch.workspace_id != agent.workspace_id {
		return {}, Write_Token_Error{
			http_status = 404,
			code        = "trigger_channel_not_found",
			message     = "trigger channel not found",
		}
	}
	if _, agent_in_trigger_ch := s.members[member_key(trigger_ch.id, agent.id)]; !agent_in_trigger_ch {
		return {}, Write_Token_Error{
			http_status = 403,
			code        = "agent_not_in_channel",
			message     = "forbidden: agent is no longer a member of the trigger channel",
		}
	}

	clean_scope := strings.trim_space(scope)
	if clean_scope != "" && !agent_profile_allows_write_scope(prof, clean_scope) {
		detail := fmt.tprintf("Refused VisiWrite token: profile allowed_tools does not permit scope=%s", clean_scope)
		_ = record_audit_log_locked(s, agent.workspace_id, agent.id, "agent.write_token_refused", accounts_agent_id, detail)
		return {}, Write_Token_Error{
			http_status  = 403,
			code         = "tool_not_allowed",
			message      = fmt.aprintf("forbidden: agent profile allowed_tools does not permit scope '%s'", clean_scope, allocator = allocator),
			admin_notice = false,
		}
	}

	// Scheduled variant: automation_run, channel_activity, and sync_ended (no single asking human).
	// Sends NO sub and NO personal; channels is scoped strictly to the trigger's non-DM, non-archived channel.
	if tr.kind == "automation_run" || tr.kind == "channel_activity" || tr.kind == "sync_ended" {
		if clean_scope == "wiki:write" && (tr.kind == "sync_ended" || tr.kind == "channel_activity") {
			eff_autonomy := agent_effective_autonomy_locked(s, agent.id, trigger_ch.id)
			if eff_autonomy == "suggest" {
				detail := fmt.tprintf(
					"Refused VisiWrite token: channel autonomy is suggest for %s trigger (scope=%s)",
					tr.kind,
					clean_scope,
				)
				_ = record_audit_log_locked(s, agent.workspace_id, agent.id, "agent.write_token_refused", accounts_agent_id, detail)
				return {}, Write_Token_Error{
					http_status  = 403,
					code         = "autonomy_suggest_read_only",
					message      = "forbidden: agent autonomy is suggest for this channel; wiki:write is not permitted",
					admin_notice = false,
				}
			}
			if eff_autonomy != "act" {
				detail := fmt.tprintf(
					"Refused VisiWrite token: channel autonomy is %s for %s trigger (scope=%s)",
					eff_autonomy,
					tr.kind,
					clean_scope,
				)
				_ = record_audit_log_locked(s, agent.workspace_id, agent.id, "agent.write_token_refused", accounts_agent_id, detail)
				return {}, Write_Token_Error{
					http_status  = 403,
					code         = "tool_not_allowed",
					message      = fmt.aprintf("forbidden: agent autonomy is %s for this channel; wiki:write is not permitted", eff_autonomy, allocator = allocator),
					admin_notice = false,
				}
			}
		}
		ch_list := make([dynamic]string, 0, 8, allocator)
		is_nightly_summary := tr.kind == "automation_run" && strings.has_prefix(strings.trim_space(tr.prompt), NIGHTLY_SUMMARY_PROMPT_PREFIX)
		if is_nightly_summary {
			// Nightly summary (#79): strictly public, non-archived channels only (never private channels or DMs).
			for cid, ch in s.channels {
				if ch.workspace_id != agent.workspace_id || ch.kind != "public" || ch.archived_at != 0 {
					continue
				}
				if _, mem_ok := s.members[member_key(cid, agent.id)]; !mem_ok {
					continue
				}
				append(&ch_list, strings.clone(cid, allocator))
			}
			slice.sort(ch_list[:])
		} else if trigger_ch.archived_at == 0 && (trigger_ch.kind == "public" || trigger_ch.kind == "private") {
			append(&ch_list, strings.clone(trigger_ch.id, allocator))
		}
		return Write_Token_Derived{
			workspace_id      = strings.clone(agent.workspace_id, allocator),
			organisation_id   = strings.clone(org_id, allocator),
			agent_actor_id    = strings.clone(agent.id, allocator),
			accounts_agent_id = strings.clone(accounts_agent_id, allocator),
			sub               = "",
			ctx               = Write_Token_Context{
				channels = ch_list[:],
				personal = false,
				mode     = "scheduled",
			},
		}, {}
	}

	// Asked variant: resolve asking human actor from trigger's message or accepted suggestion.
	asker_actor_id := ""
	switch tr.kind {
	case "mention", "dm", "thread_reply":
		if tr.message_id == "" {
			return {}, Write_Token_Error{
				http_status = 400,
				code        = "trigger_missing_message",
				message     = "trigger has no source message",
			}
		}
		msg, mok := s.messages[tr.message_id]
		if !mok || msg.deleted_at != 0 {
			return {}, Write_Token_Error{
				http_status = 404,
				code        = "trigger_message_not_found",
				message     = "trigger source message not found",
			}
		}
		asker_actor_id = msg.author_id
	case "suggestion_accepted":
		if tr.suggestion_id == "" {
			return {}, Write_Token_Error{
				http_status = 400,
				code        = "trigger_missing_suggestion",
				message     = "trigger has no source suggestion",
			}
		}
		sug, sok := s.agent_suggestions[tr.suggestion_id]
		if !sok || sug.resolved_by == "" {
			return {}, Write_Token_Error{
				http_status = 404,
				code        = "trigger_suggestion_not_found",
				message     = "trigger source suggestion not found",
			}
		}
		asker_actor_id = sug.resolved_by
	case "sync_mention":
		if tr.transcript_id == "" {
			return {}, Write_Token_Error{
				http_status = 400,
				code        = "trigger_missing_transcript",
				message     = "trigger has no source transcript segment",
			}
		}
		seg, seg_ok := find_sync_transcript_by_id_locked(s, tr.transcript_id)
		if !seg_ok || seg.speaker_actor_id == "" ||
		   seg.workspace_id != agent.workspace_id ||
		   seg.channel_id != trigger_ch.id ||
		   (tr.jam_id != "" && seg.jam_id != tr.jam_id) {
			return {}, Write_Token_Error{
				http_status = 404,
				code        = "trigger_transcript_not_found",
				message     = "trigger source transcript segment not found",
			}
		}
		asker_actor_id = seg.speaker_actor_id
	case:
		return {}, Write_Token_Error{
			http_status = 400,
			code        = "unsupported_trigger_kind",
			message     = "unsupported trigger kind for Write token",
		}
	}

	asker, ask_ok := s.actors[asker_actor_id]
	if !ask_ok || asker.workspace_id != agent.workspace_id || asker.kind != "human" || asker.status != "active" {
		return {}, Write_Token_Error{
			http_status = 403,
			code        = "trigger_asker_not_human",
			message     = "forbidden: trigger must be initiated by an active human member",
		}
	}

	// Verify asker still has access to the trigger channel (e.g. wasn't removed from a private channel before claim).
	if !can_access_channel_locked(s, asker, trigger_ch) {
		return {}, Write_Token_Error{
			http_status = 403,
			code        = "asker_not_in_channel",
			message     = "forbidden: asking member no longer has access to the trigger channel",
		}
	}

	asker_sub := ""
	if asker.user_id != "" {
		if u, uok := s.users[asker.user_id]; uok {
			asker_sub = strings.trim_space(u.subject)
		}
	}
	if asker_sub == "" {
		return {}, Write_Token_Error{
			http_status = 422,
			code        = "asker_not_linked_to_accounts",
			message     = "Asking member does not have a VisiOffice Accounts identity (subject) linked.",
		}
	}

	// Compute `personal`: true ONLY when the trigger channel is a 1:1 DM between asker and agent.
	personal := is_direct_1to1_dm_locked(s, trigger_ch, agent.id, asker.id)

	// Scope private channels strictly to what EVERY reader of `trigger_ch` is authorized to see:
	//   - 1:1 DM (`personal == true`, exact members `{agent, asker}`): all non-archived public &
	//     private channels shared by (agent, asker) + `personal: true`.
	//   - Private channel (`trigger_ch.kind == "private"`): ONLY `trigger_ch.id` itself (if
	//     non-archived and both agent & asker are members) + non-archived public channels where
	//     the agent is an explicit member. NEVER include any other private channel.
	//   - Public channel or Group DM: NEVER include any private channel — ONLY non-archived
	//     public channels where the agent is an explicit member (`personal: false`).
	shared := make([dynamic]string, 0, 8, allocator)
	for _, ch in s.channels {
		if ch.workspace_id != agent.workspace_id || ch.archived_at != 0 {
			continue
		}
		if ch.kind != "public" && ch.kind != "private" {
			continue
		}
		if _, agent_mem := s.members[member_key(ch.id, agent.id)]; !agent_mem {
			continue
		}
		if ch.kind == "private" {
			if personal {
				if !can_access_channel_locked(s, asker, ch) {
					continue
				}
			} else if trigger_ch.kind == "private" {
				if ch.id != trigger_ch.id || !can_access_channel_locked(s, asker, ch) {
					continue
				}
			} else {
				continue
			}
		} else {
			if !can_access_channel_locked(s, asker, ch) {
				continue
			}
		}
		append(&shared, strings.clone(ch.id, allocator))
	}
	slice.sort(shared[:])

	return Write_Token_Derived{
		workspace_id      = strings.clone(agent.workspace_id, allocator),
		organisation_id   = strings.clone(org_id, allocator),
		agent_actor_id    = strings.clone(agent.id, allocator),
		accounts_agent_id = strings.clone(accounts_agent_id, allocator),
		sub               = strings.clone(asker_sub, allocator),
		ctx               = Write_Token_Context{
			channels = shared[:],
			personal = personal,
			mode     = "asked",
		},
	}, {}
}

// --- Accounts HTTP request encoding & response parsing ---

@(private)
marshal_json_string :: proc(b: ^strings.Builder, s: string) {
	raw, err := json.marshal(s, allocator = context.temp_allocator)
	if err == nil {
		strings.write_bytes(b, raw)
	} else {
		strings.write_string(b, `""`)
	}
}

// Encodes the `context` object strictly per Accounts #201:
//   - only known keys: `channels` (array of strings), `personal` (bool, omitted unless asked && true), `mode` (`asked` | `scheduled`)
//   - total encoded size <= 2048 bytes (trimming trailing channels if needed, keeping `priority_channel_id` first if present)
@(private)
encode_accounts_context_json :: proc(
	ctx: Write_Token_Context,
	priority_channel_id := "",
	allocator := context.temp_allocator,
) -> string {
	build_ctx :: proc(channels: []string, personal: bool, mode: string, alloc := context.temp_allocator) -> string {
		b := strings.builder_make(0, 128, alloc)
		strings.write_string(&b, `{"channels":[`)
		for ch_id, i in channels {
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			marshal_json_string(&b, ch_id)
		}
		strings.write_byte(&b, ']')
		if mode == "asked" && personal {
			strings.write_string(&b, `,"personal":true`)
		}
		strings.write_string(&b, `,"mode":`)
		marshal_json_string(&b, mode)
		strings.write_byte(&b, '}')
		return strings.to_string(b)
	}

	encoded := build_ctx(ctx.channels, ctx.personal, ctx.mode, allocator)
	if len(encoded) <= MAX_ACCOUNTS_CONTEXT_BYTES {
		return encoded
	}

	// Enforce 2 KiB limit while guaranteeing the trigger's own channel stays included if present.
	trimmed := make([dynamic]string, 0, len(ctx.channels), context.temp_allocator)
	has_priority := false
	if priority_channel_id != "" {
		for ch_id in ctx.channels {
			if ch_id == priority_channel_id {
				has_priority = true
				break
			}
		}
	}
	if has_priority {
		append(&trimmed, priority_channel_id)
	}
	for ch_id in ctx.channels {
		if has_priority && ch_id == priority_channel_id {
			continue
		}
		append(&trimmed, ch_id)
		candidate := build_ctx(trimmed[:], ctx.personal, ctx.mode, context.temp_allocator)
		if len(candidate) > MAX_ACCOUNTS_CONTEXT_BYTES {
			pop(&trimmed)
			break
		}
	}
	slice.sort(trimmed[:])
	return build_ctx(trimmed[:], ctx.personal, ctx.mode, allocator)
}

@(private)
encode_accounts_token_request_body :: proc(
	accounts_agent_id: string,
	audience: string,
	scope: string,
	sub: string,
	mode: string,
	ctx_json: string,
	allocator := context.temp_allocator,
) -> string {
	// Accounts answers 422 to any field it doesn't know, so send exactly
	// agent_id, audience, scope, sub (asked only) and context. The organisation
	// is implied by the agent (VisiGrid-api docs/agent-tokens.md).
	b := strings.builder_make(0, 256 + len(ctx_json), allocator)
	strings.write_string(&b, `{"agent_id":`)
	marshal_json_string(&b, accounts_agent_id)
	strings.write_string(&b, `,"audience":`)
	marshal_json_string(&b, audience)
	strings.write_string(&b, `,"scope":`)
	marshal_json_string(&b, scope)
	if mode == "asked" && sub != "" {
		strings.write_string(&b, `,"sub":`)
		marshal_json_string(&b, sub)
	}
	strings.write_string(&b, `,"context":`)
	strings.write_string(&b, ctx_json)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(private)
parse_jwt_exp_unverified :: proc(raw_jwt: string) -> (exp: i64, ok: bool) {
	parts := strings.split(raw_jwt, ".", context.temp_allocator)
	if len(parts) != 3 {
		return 0, false
	}
	payload_bytes, derr := base64.decode(parts[1], base64.DEC_URL_TABLE, context.temp_allocator)
	if derr != nil {
		return 0, false
	}
	val, perr := json.parse(payload_bytes, allocator = context.temp_allocator)
	if perr != .None {
		return 0, false
	}
	obj, is_obj := val.(json.Object)
	if !is_obj {
		return 0, false
	}
	return claim_i64(obj, "exp")
}

@(private)
parse_accounts_error_code :: proc(body: string, allocator := context.temp_allocator) -> string {
	Err_Resp :: struct {
		error: string `json:"error"`,
		code:  string `json:"code"`,
	}
	parsed: Err_Resp
	if uerr := json.unmarshal(transmute([]byte)body, &parsed, allocator = context.temp_allocator); uerr != nil {
		return ""
	}
	if strings.trim_space(parsed.error) != "" {
		return strings.clone(strings.trim_space(parsed.error), allocator)
	}
	if strings.trim_space(parsed.code) != "" {
		return strings.clone(strings.trim_space(parsed.code), allocator)
	}
	return ""
}

// --- Core server-side Write token service ---

// Requests (or returns from cache) a VisiWrite agent token from Accounts for the derived context.
// Never logs token values, Basic Auth credentials, or context contents.
server_request_write_token :: proc(
	srv: ^Server,
	derived: Write_Token_Derived,
	scope: string,
	priority_channel_id := "",
	now_override: i64 = 0,
	allocator := context.temp_allocator,
) -> (
	res: Write_Token_Result,
	err: Write_Token_Error,
) {
	clean_scope := strings.trim_space(scope)
	if !is_valid_write_token_scope(clean_scope) {
		return {}, Write_Token_Error{
			http_status = 400,
			code        = "invalid_scope",
			message     = "scope must be 'wiki:read' or 'wiki:write'",
		}
	}
	if strings.trim_space(derived.organisation_id) == "" {
		return {}, Write_Token_Error{
			http_status  = 422,
			code         = "workspace_not_linked_to_accounts",
			message      = "This workspace is not linked to a VisiOffice organisation in Accounts.",
			admin_notice = true,
		}
	}
	if strings.trim_space(derived.accounts_agent_id) == "" {
		return {}, Write_Token_Error{
			http_status  = 422,
			code         = "agent_not_linked",
			message      = "This agent is not linked to a VisiOffice Accounts agent. Set accounts_agent_id on the agent profile.",
			admin_notice = true,
		}
	}
	if derived.ctx.mode != "asked" && derived.ctx.mode != "scheduled" {
		return {}, Write_Token_Error{
			http_status = 400,
			code        = "invalid_mode",
			message     = "context mode must be 'asked' or 'scheduled'",
		}
	}
	if derived.ctx.mode == "scheduled" && (derived.sub != "" || derived.ctx.personal) {
		return {}, Write_Token_Error{
			http_status = 400,
			code        = "invalid_scheduled_context",
			message     = "scheduled mode must not include sub or personal",
		}
	}

	base_url := accounts_effective_base_url(srv.cfg)
	if base_url == "" || srv.cfg.oidc_client_id == "" || srv.cfg.oidc_client_secret == "" {
		return {}, Write_Token_Error{
			http_status  = 503,
			code         = "accounts_not_configured",
			message      = "VisiOffice Accounts client credentials are not configured on this server.",
			admin_notice = true,
		}
	}

	audience := accounts_effective_write_audience(srv.cfg)
	token_path := accounts_effective_agent_token_path(srv.cfg, context.temp_allocator)
	now := now_override if now_override > 0 else protocol.now_unix()

	// Compute the post-truncation context JSON BEFORE cache keying so triggers with different
	// priority_channel_id under the 2 KiB cap never collide on a stale truncated cache entry.
	ctx_json := encode_accounts_context_json(derived.ctx, priority_channel_id, context.temp_allocator)
	eff_sub := derived.sub if derived.ctx.mode == "asked" else ""

	cache_key := write_token_cache_key(
		derived.agent_actor_id,
		derived.accounts_agent_id,
		derived.organisation_id,
		audience,
		clean_scope,
		eff_sub,
		ctx_json,
		context.temp_allocator,
	)
	if cached, hit := write_token_cache_get(&srv.write_tokens, cache_key, now, allocator); hit {
		return cached, {}
	}

	req_body := encode_accounts_token_request_body(
		derived.accounts_agent_id,
		audience,
		clean_scope,
		eff_sub,
		derived.ctx.mode,
		ctx_json,
		context.temp_allocator,
	)

	url := fmt.tprintf("%s%s", base_url, token_path)
	basic_hdr := httpclient.basic_auth_header(srv.cfg.oidc_client_id, srv.cfg.oidc_client_secret, context.temp_allocator)
	http_resp := httpclient.post(
		url,
		req_body,
		{basic_hdr, "Content-Type: application/json", "Accept: application/json"},
		10,
		context.temp_allocator,
	)
	if http_resp.err != "" {
		return {}, Write_Token_Error{
			http_status = 503,
			code        = "accounts_unreachable",
			message     = "Could not reach VisiOffice Accounts to obtain a VisiWrite token.",
		}
	}

	if http_resp.status != 200 {
		raw_code := parse_accounts_error_code(http_resp.body, context.temp_allocator)
		mapped := map_accounts_refusal_code(raw_code, http_resp.status, allocator)
		if derived.workspace_id != "" && derived.agent_actor_id != "" {
			detail := fmt.tprintf(
				"Accounts refused VisiWrite token (code=%s, upstream=%s, audience=%s, scope=%s): %s",
				mapped.code,
				raw_code if raw_code != "" else "unknown",
				audience,
				clean_scope,
				mapped.message,
			)
			sync.mutex_lock(&srv.store.mu)
			_ = record_audit_log_locked(&srv.store, derived.workspace_id, derived.agent_actor_id, "agent.write_token_refused", derived.accounts_agent_id, detail)
			sync.mutex_unlock(&srv.store.mu)
		}
		return {}, mapped
	}

	Accounts_Token_Resp :: struct {
		access_token: string `json:"access_token"`,
		token:        string `json:"token"`,
		expires_in:   i64    `json:"expires_in"`,
		expires_at:   i64    `json:"expires_at"`,
	}
	parsed: Accounts_Token_Resp
	if uerr := json.unmarshal(transmute([]byte)http_resp.body, &parsed, allocator = context.temp_allocator); uerr != nil {
		return {}, Write_Token_Error{
			http_status = 502,
			code        = "accounts_invalid_response",
			message     = "VisiOffice Accounts returned an unreadable token response.",
		}
	}

	raw_token := parsed.access_token if parsed.access_token != "" else parsed.token
	if raw_token == "" {
		return {}, Write_Token_Error{
			http_status = 502,
			code        = "accounts_invalid_response",
			message     = "VisiOffice Accounts token response did not include a token.",
		}
	}

	expires_at := parsed.expires_at
	if expires_at <= 0 && parsed.expires_in > 0 {
		expires_at = now + parsed.expires_in
	}
	if expires_at <= 0 {
		if jwt_exp, has_exp := parse_jwt_exp_unverified(raw_token); has_exp && jwt_exp > 0 {
			expires_at = jwt_exp
		}
	}
	if expires_at <= 0 {
		expires_at = now + MAX_WRITE_TOKEN_TTL_SECS
	}

	write_token_cache_put(&srv.write_tokens, cache_key, derived.agent_actor_id, raw_token, expires_at, now)

	// Audit metadata ONLY (never log token values, Basic credentials, or context values).
	if derived.workspace_id != "" && derived.agent_actor_id != "" {
		detail := fmt.tprintf(
			"Issued VisiWrite token via Accounts (audience=%s, scope=%s, mode=%s)",
			audience,
			clean_scope,
			derived.ctx.mode,
		)
		sync.mutex_lock(&srv.store.mu)
		_ = record_audit_log_locked(&srv.store, derived.workspace_id, derived.agent_actor_id, "agent.write_token_issued", derived.accounts_agent_id, detail)
		sync.mutex_unlock(&srv.store.mu)
	}

	return Write_Token_Result{
		token      = strings.clone(raw_token, allocator),
		expires_at = expires_at,
	}, {}
}

// End-to-end helper: derives context from a claimed trigger and fetches/caches a Write token.
server_request_write_token_for_trigger :: proc(
	srv: ^Server,
	agent_actor_id: string,
	trigger_id: string,
	scope: string,
	now_override: i64 = 0,
	allocator := context.temp_allocator,
) -> (
	res: Write_Token_Result,
	err: Write_Token_Error,
) {
	clean_scope := strings.trim_space(scope)
	if !is_valid_write_token_scope(clean_scope) {
		return {}, Write_Token_Error{
			http_status = 400,
			code        = "invalid_scope",
			message     = "scope must be 'wiki:read' or 'wiki:write'",
		}
	}

	claim_timeout := srv.cfg.trigger_claim_timeout_secs
	if claim_timeout <= 0 {
		claim_timeout = DEFAULT_TRIGGER_CLAIM_TIMEOUT_SECS
	}

	derived, derr := store_derive_write_token_context(
		&srv.store,
		agent_actor_id,
		trigger_id,
		clean_scope,
		claim_timeout,
		now_override,
		context.temp_allocator,
	)
	if derr.http_status != 0 {
		return {}, derr
	}

	priority_ch := ""
	{
		sync.mutex_lock(&srv.store.mu)
		if tr, ok := srv.store.agent_triggers[strings.trim_space(trigger_id)]; ok {
			priority_ch = strings.clone(tr.channel_id, context.temp_allocator)
		}
		sync.mutex_unlock(&srv.store.mu)
	}

	return server_request_write_token(srv, derived, clean_scope, priority_ch, now_override, allocator)
}

// --- HTTP handler for POST /v1/runtime/write-token ---

@(private)
write_token_error_response :: proc(err: Write_Token_Error) -> Http_Response {
	Err_Payload :: struct {
		error:          string `json:"error"`,
		code:           string `json:"code"`,
		accounts_error: string `json:"accounts_error,omitempty"`,
		admin_notice:   bool   `json:"admin_notice,omitempty"`,
	}
	status := err.http_status if err.http_status > 0 else 500
	resp := json_response(
		status,
		Err_Payload{
			error          = err.message,
			code           = err.code,
			accounts_error = err.accounts_error,
			admin_notice   = err.admin_notice,
		},
	)
	hdrs := make([][2]string, 1, context.temp_allocator)
	hdrs[0] = {"Cache-Control", "no-store"}
	resp.headers = hdrs
	return resp
}

// POST /v1/runtime/write-token
// Caller has already been verified for `Authorization: Bearer <AWEN_RUNTIME_SECRET>` in `handle_runtime_route`.
// Requires `X-Awen-Act-As: <agent_actor_id>` and JSON body `{"trigger_id": "...", "scope": "wiki:read" | "wiki:write"}`.
// Workers cannot pass `ctx`, `context`, `sub`, `channels`, `personal`, `mode`, `agent_id`, or `audience`.
handle_runtime_write_token :: proc(srv: ^Server, req: Http_Request) -> Http_Response {
	raw_act_as, has_act_as := get_header_ci(req, "x-awen-act-as")
	if !has_act_as || strings.trim_space(raw_act_as) == "" {
		return write_token_error_response(Write_Token_Error{
			http_status = 403,
			code        = "act_as_required",
			message     = "forbidden: X-Awen-Act-As header required for runtime write-token",
		})
	}
	explicit_ws := ""
	if ws_hdr, has_ws := get_header_ci(req, "x-awen-workspace"); has_ws {
		explicit_ws = strings.trim_space(ws_hdr)
	}
	agent, imp_err := store_resolve_runtime_impersonation(&srv.store, raw_act_as, explicit_ws)
	if imp_err != "" {
		return write_token_error_response(Write_Token_Error{
			http_status = 403,
			code        = "impersonation_forbidden",
			message     = imp_err,
		})
	}

	val, perr := json.parse(transmute([]byte)req.body, allocator = context.temp_allocator)
	if perr != .None {
		return write_token_error_response(Write_Token_Error{
			http_status = 400,
			code        = "invalid_json",
			message     = "invalid JSON body",
		})
	}
	obj, is_obj := val.(json.Object)
	if !is_obj {
		return write_token_error_response(Write_Token_Error{
			http_status = 400,
			code        = "invalid_json",
			message     = "JSON object expected",
		})
	}

	// Reject any attempt by the worker to supply server-derived identity or context fields.
	forbidden_fields := [9]string{"ctx", "context", "sub", "channels", "personal", "mode", "agent_id", "organisation_id", "audience"}
	for f in forbidden_fields {
		if _, present := obj[f]; present {
			return write_token_error_response(Write_Token_Error{
				http_status = 400,
				code        = "client_context_forbidden",
				message     = "sub, ctx, context, channels, personal, mode, agent_id, organisation_id, and audience are server-derived and cannot be supplied by the worker",
			})
		}
	}

	trigger_id := ""
	if tv, ok := obj["trigger_id"]; ok {
		ts, tsok := tv.(json.String)
		if !tsok {
			return write_token_error_response(Write_Token_Error{
				http_status = 400,
				code        = "invalid_trigger_id",
				message     = "trigger_id must be a string",
			})
		}
		trigger_id = strings.trim_space(ts)
	}
	if trigger_id == "" {
		return write_token_error_response(Write_Token_Error{
			http_status = 400,
			code        = "trigger_id_required",
			message     = "trigger_id is required",
		})
	}

	scope := ""
	if sv, ok := obj["scope"]; ok {
		ss, ssok := sv.(json.String)
		if !ssok {
			return write_token_error_response(Write_Token_Error{
				http_status = 400,
				code        = "invalid_scope",
				message     = "scope must be a string",
			})
		}
		scope = strings.trim_space(ss)
	}
	if !is_valid_write_token_scope(scope) {
		return write_token_error_response(Write_Token_Error{
			http_status = 400,
			code        = "invalid_scope",
			message     = "scope must be 'wiki:read' or 'wiki:write'",
		})
	}

	res, werr := server_request_write_token_for_trigger(srv, agent.id, trigger_id, scope)
	if werr.http_status != 0 {
		return write_token_error_response(werr)
	}

	resp := json_response(200, res)
	hdrs := make([][2]string, 1, context.temp_allocator)
	hdrs[0] = {"Cache-Control", "no-store"}
	resp.headers = hdrs
	return resp
}
