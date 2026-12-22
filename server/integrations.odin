package server

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:pq"
import "awen:protocol"

// Suite-app bridge provisioning via VisiOffice Accounts (VisiOffice/awen#116).
//
// Authenticates short-lived RS256 bearer JWTs minted by VisiOffice Accounts
// against Awen's cached Accounts JWKS on `/v1/integrations/*`:
//   - GET    /v1/integrations/channels
//   - POST   /v1/integrations/bridge
//   - DELETE /v1/integrations/bridge/:agent_actor_id
//
// Strictly scoped to the verified `organisation_id` workspace and an active
// workspace owner/admin matching `sub`. Self-hosted/unlinked workspaces
// (`external_org_id == ""`) are never reachable via these endpoints.

INTEGRATION_BRIDGE_AUDIENCE :: "awen"
INTEGRATION_BRIDGE_SCOPE :: "bridge:manage"
INTEGRATION_TOKEN_SKEW_SECS :: i64(30)
MAX_INTEGRATION_TOKEN_LIFETIME_SECS :: i64(600)
INTEGRATION_ORG_SYNC_COOLDOWN_SECS :: i64(30)
MAX_BRIDGE_HANDLE_BYTES :: 64
MAX_BRIDGE_DISPLAY_NAME_BYTES :: 128

// Per-workspace cooldown for on-miss org-member syncs so repeated requests with unknown `sub`
// claims cannot trigger an outbound Accounts fetch on every request.
Integration_Org_Sync_Throttle :: struct {
	mu:              sync.Mutex,
	last_sync_by_ws: map[string]i64,
}

integration_org_sync_throttle_init :: proc(t: ^Integration_Org_Sync_Throttle) {
	t.last_sync_by_ws = make(map[string]i64)
}

integration_org_sync_throttle_destroy :: proc(t: ^Integration_Org_Sync_Throttle) {
	sync.mutex_lock(&t.mu)
	defer sync.mutex_unlock(&t.mu)
	for k in t.last_sync_by_ws {
		delete(k)
	}
	delete(t.last_sync_by_ws)
	t.last_sync_by_ws = nil
}

// Atomically checks whether `ws_id` is past the cooldown and claims the sync slot.
@(private)
integration_org_sync_try_claim :: proc(t: ^Integration_Org_Sync_Throttle, ws_id: string, now: i64) -> bool {
	sync.mutex_lock(&t.mu)
	defer sync.mutex_unlock(&t.mu)
	if t.last_sync_by_ws == nil {
		t.last_sync_by_ws = make(map[string]i64)
	}
	if last, ok := t.last_sync_by_ws[ws_id]; ok {
		if now - last < INTEGRATION_ORG_SYNC_COOLDOWN_SECS {
			return false
		}
		t.last_sync_by_ws[ws_id] = now
		return true
	}
	t.last_sync_by_ws[strings.clone(ws_id)] = now
	return true
}

Integration_Auth_Context :: struct {
	workspace:       protocol.Workspace,
	actor:           protocol.Actor,
	organisation_id: string,
	subject:         string,
	ok:              bool,
	err_status:      int,
	err_msg:         string,
}

Bridge_Provision_Request :: struct {
	handle:       string   `json:"handle"`,
	display_name: string   `json:"display_name"`,
	channel_id:   string   `json:"channel_id"`,
	channel_ids:  []string `json:"channel_ids"`,
	rotate_token: bool     `json:"rotate_token"`,
}

Bridge_Provision_Response :: struct {
	workspace_id:   string                 `json:"workspace_id"`,
	agent_actor_id: string                 `json:"agent_actor_id"`,
	actor:          protocol.Actor         `json:"actor"`,
	profile:        protocol.Agent_Profile `json:"profile"`,
	channel_id:     string                 `json:"channel_id"`,
	channel_ids:    []string               `json:"channel_ids"`,
	token:          string                 `json:"token"`,
	token_rotated:  bool                   `json:"token_rotated"`,
	created:        bool                   `json:"created"`,
}

Bridge_Revoke_Response :: struct {
	ok:                bool     `json:"ok"`,
	workspace_id:      string   `json:"workspace_id"`,
	agent_actor_id:    string   `json:"agent_actor_id"`,
	revoked_actor_ids: []string `json:"revoked_actor_ids"`,
}

@(private)
integrations_no_store_headers :: proc() -> [][2]string {
	hdrs := make([][2]string, 1, context.temp_allocator)
	hdrs[0] = {"Cache-Control", "no-store"}
	return hdrs
}

@(private)
integrations_expected_issuers :: proc(cfg: Config) -> (primary: string, secondary: string) {
	p := strings.trim_right(strings.trim_space(cfg.oidc_issuer), "/")
	s := strings.trim_right(strings.trim_space(cfg.accounts_base_url), "/")
	if p == "" {
		return s, ""
	}
	if s == p {
		return p, ""
	}
	return p, s
}

@(private)
integrations_issuer_matches :: proc(cfg: Config, iss: string) -> bool {
	clean_iss := strings.trim_right(strings.trim_space(iss), "/")
	if clean_iss == "" {
		return false
	}
	primary, secondary := integrations_expected_issuers(cfg)
	if primary != "" && clean_iss == primary {
		return true
	}
	if secondary != "" && clean_iss == secondary {
		return true
	}
	return false
}

@(private)
claim_scope_contains :: proc(obj: json.Object, target: string) -> bool {
	v, ok := obj["scope"]
	if !ok {
		return false
	}
	#partial switch x in v {
	case json.String:
		for tok in strings.fields(x, context.temp_allocator) {
			if tok == target {
				return true
			}
		}
	case json.Array:
		for item in x {
			if s, sok := item.(json.String); sok {
				for tok in strings.fields(s, context.temp_allocator) {
					if tok == target {
						return true
					}
				}
			}
		}
	}
	return false
}

@(private)
ensure_integrations_jwks_ready :: proc(srv: ^Server) -> bool {
	primary, secondary := integrations_expected_issuers(srv.cfg)
	if primary == "" && secondary == "" {
		return false
	}

	sync.mutex_lock(&srv.oidc.mu)
	has_keys := len(srv.oidc.jwks_keys) > 0
	has_uri := srv.oidc.discovery.jwks_uri != ""
	sync.mutex_unlock(&srv.oidc.mu)
	if has_keys || has_uri {
		return true
	}

	base := accounts_effective_base_url(srv.cfg)
	if base == "" {
		return false
	}
	if err := oidc_load_discovery(&srv.oidc, base); err != "" {
		sync.mutex_lock(&srv.oidc.mu)
		if srv.oidc.discovery.jwks_uri == "" {
			srv.oidc.discovery.jwks_uri = fmt.aprintf("%s/oidc/jwks", base)
		}
		sync.mutex_unlock(&srv.oidc.mu)
	}
	_ = oidc_refresh_jwks(&srv.oidc)
	return true
}

@(private)
store_find_workspace_by_external_org :: proc(
	s: ^Store,
	organisation_id: string,
) -> (
	ws: protocol.Workspace,
	ok: bool,
) {
	if organisation_id == "" {
		return {}, false
	}
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	for _, w in s.workspaces {
		if w.external_org_id != "" && w.external_org_id == organisation_id {
			return w, true
		}
	}
	return {}, false
}

@(private)
store_resolve_org_admin_by_sub :: proc(
	s: ^Store,
	cfg: Config,
	ws_id: string,
	iss: string,
	sub: string,
) -> (
	actor: protocol.Actor,
	member_found: bool,
	is_admin: bool,
) {
	clean_iss := strings.trim_right(strings.trim_space(iss), "/")
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	for _, wm in s.workspace_members {
		if wm.workspace_id != ws_id || wm.revoked_at != 0 {
			continue
		}
		u, uok := s.users[wm.user_id]
		if !uok || u.subject != sub {
			continue
		}
		u_iss := strings.trim_right(strings.trim_space(u.issuer), "/")
		if u_iss != clean_iss && !integrations_issuer_matches(cfg, u_iss) {
			continue
		}
		act, aok := s.actors[wm.actor_id]
		if !aok || act.workspace_id != ws_id || act.kind != "human" || act.status != "active" {
			return {}, true, false
		}
		return act, true, actor_is_workspace_admin_locked(s, act)
	}
	return {}, false, false
}

// Verifies an RS256 VisiOffice Accounts suite bearer JWT and resolves the
// verified org workspace + acting workspace owner/admin.
authenticate_integration_request :: proc(srv: ^Server, req: Http_Request) -> Integration_Auth_Context {
	raw_jwt := extract_authorization_bearer(req)
	if raw_jwt == "" {
		return Integration_Auth_Context{ok = false, err_status = 401, err_msg = "missing bearer token"}
	}

	if !ensure_integrations_jwks_ready(srv) {
		return Integration_Auth_Context{
			ok         = false,
			err_status = 503,
			err_msg    = "VisiOffice Accounts issuer is not configured",
		}
	}

	hdr, pay_bytes, sig_ok := oidc_verify_rs256(&srv.oidc, raw_jwt, context.temp_allocator)
	if !sig_ok {
		return Integration_Auth_Context{ok = false, err_status = 401, err_msg = "invalid bearer token"}
	}

	// Strictly require RFC 9068 access token header type (`at+jwt` / `application/at+jwt`)
	// so OIDC ID tokens (`JWT`), logout tokens (`logout+jwt`), or untyped JWTs cannot be replayed.
	typ_lower := strings.to_lower(strings.trim_space(hdr.typ), context.temp_allocator)
	if typ_lower != "at+jwt" && typ_lower != "application/at+jwt" {
		return Integration_Auth_Context{ok = false, err_status = 401, err_msg = "invalid token type"}
	}

	val, perr := json.parse(pay_bytes, allocator = context.temp_allocator)
	if perr != .None {
		return Integration_Auth_Context{ok = false, err_status = 401, err_msg = "invalid token payload"}
	}
	claims, is_obj := val.(json.Object)
	if !is_obj {
		return Integration_Auth_Context{ok = false, err_status = 401, err_msg = "invalid token payload"}
	}

	iss := strings.trim_space(claim_string(claims, "iss"))
	if !integrations_issuer_matches(srv.cfg, iss) {
		return Integration_Auth_Context{ok = false, err_status = 401, err_msg = "invalid token issuer"}
	}

	now := protocol.now_unix()
	exp, exp_ok := claim_i64(claims, "exp")
	if !exp_ok || now >= exp {
		return Integration_Auth_Context{ok = false, err_status = 401, err_msg = "token expired"}
	}

	iat, iat_ok := claim_i64(claims, "iat")
	if !iat_ok {
		return Integration_Auth_Context{ok = false, err_status = 401, err_msg = "token iat claim is required"}
	}
	if iat > now + INTEGRATION_TOKEN_SKEW_SECS {
		return Integration_Auth_Context{ok = false, err_status = 401, err_msg = "token issued in the future"}
	}
	if exp <= iat ||
	   exp - iat > MAX_INTEGRATION_TOKEN_LIFETIME_SECS ||
	   exp - now > MAX_INTEGRATION_TOKEN_LIFETIME_SECS + INTEGRATION_TOKEN_SKEW_SECS {
		return Integration_Auth_Context{ok = false, err_status = 401, err_msg = "token lifetime exceeds maximum"}
	}

	if _, has_nbf := claims["nbf"]; has_nbf {
		nbf, nbf_ok := claim_i64(claims, "nbf")
		if !nbf_ok || nbf > now + INTEGRATION_TOKEN_SKEW_SECS {
			return Integration_Auth_Context{ok = false, err_status = 401, err_msg = "token not yet valid"}
		}
	}

	if !claim_aud_contains(claims, INTEGRATION_BRIDGE_AUDIENCE) {
		return Integration_Auth_Context{ok = false, err_status = 401, err_msg = "invalid token audience"}
	}

	if !claim_scope_contains(claims, INTEGRATION_BRIDGE_SCOPE) {
		return Integration_Auth_Context{
			ok         = false,
			err_status = 403,
			err_msg    = "forbidden: missing required scope bridge:manage",
		}
	}

	org_id := strings.trim_space(claim_string(claims, "organisation_id"))
	if org_id == "" {
		return Integration_Auth_Context{
			ok         = false,
			err_status = 403,
			err_msg    = "forbidden: organisation_id claim is required",
		}
	}

	sub := strings.trim_space(claim_string(claims, "sub"))
	if sub == "" {
		return Integration_Auth_Context{ok = false, err_status = 401, err_msg = "sub claim is required"}
	}

	ws, ws_ok := store_find_workspace_by_external_org(&srv.store, org_id)
	if !ws_ok {
		return Integration_Auth_Context{
			ok         = false,
			err_status = 403,
			err_msg    = "forbidden: organisation workspace not found",
		}
	}

	actor, member_found, is_admin := store_resolve_org_admin_by_sub(&srv.store, srv.cfg, ws.id, iss, sub)
	// Pre-sync fallback: if the org admin has not yet been synced into workspace_members
	// (e.g. clicked Connect Awen before the 5-minute org_members sync ran), run a throttled
	// one-shot org member sync (at most once per INTEGRATION_ORG_SYNC_COOLDOWN_SECS per workspace)
	// when OIDC client credentials are configured before failing with 403.
	if !member_found &&
		srv.cfg.oidc_issuer != "" &&
		srv.cfg.oidc_client_id != "" &&
		srv.cfg.oidc_client_secret != "" &&
		integration_org_sync_try_claim(&srv.integration_org_sync, ws.id, now) {
		_ = sync_org_members(srv, ws)
		actor, member_found, is_admin = store_resolve_org_admin_by_sub(&srv.store, srv.cfg, ws.id, iss, sub)
	}
	if !member_found || !is_admin {
		return Integration_Auth_Context{
			ok         = false,
			err_status = 403,
			err_msg    = "forbidden: workspace owner or admin required",
		}
	}

	return Integration_Auth_Context{
		workspace       = ws,
		actor           = actor,
		organisation_id = org_id,
		subject         = sub,
		ok              = true,
	}
}

@(private)
store_list_integration_channels :: proc(
	s: ^Store,
	admin: protocol.Actor,
	ws_id: string,
	allocator := context.temp_allocator,
) -> []protocol.Channel {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	out := make([dynamic]protocol.Channel, 0, 16, allocator)
	if admin.workspace_id != ws_id {
		return out[:]
	}
	for _, ch in s.channels {
		if ch.workspace_id != ws_id || ch.archived_at != 0 {
			continue
		}
		if ch.kind != "public" && ch.kind != "private" {
			continue
		}
		if !can_access_channel_locked(s, admin, ch) {
			continue
		}
		append(&out, ch)
	}
	slice.sort_by(out[:], proc(a, b: protocol.Channel) -> bool {
		if a.name != b.name {
			return a.name < b.name
		}
		return a.id < b.id
	})
	return out[:]
}

@(private)
validate_bridge_handle :: proc(raw: string) -> (clean: string, err_msg: string) {
	clean = strings.trim_space(raw)
	if clean == "" {
		return "", "handle is required"
	}
	if len(clean) > MAX_BRIDGE_HANDLE_BYTES {
		return "", "handle must be 64 characters or fewer"
	}
	for i := 0; i < len(clean); i += 1 {
		c := clean[i]
		ok :=
			(c >= 'a' && c <= 'z') ||
			(c >= 'A' && c <= 'Z') ||
			(c >= '0' && c <= '9') ||
			c == '-' ||
			c == '_' ||
			c == '.'
		if !ok {
			return "", "handle contains invalid characters"
		}
	}
	return clean, ""
}

@(private)
collect_requested_channel_ids :: proc(
	channel_ids: []string,
	single_channel_id: string,
	allocator := context.temp_allocator,
) -> []string {
	out := make([dynamic]string, 0, len(channel_ids) + 1, allocator)
	seen := make(map[string]bool, len(channel_ids) + 1, context.temp_allocator)
	for raw in channel_ids {
		cid := strings.trim_space(raw)
		if cid == "" || (cid in seen) {
			continue
		}
		seen[cid] = true
		append(&out, cid)
	}
	single := strings.trim_space(single_channel_id)
	if single != "" && !(single in seen) {
		seen[single] = true
		append(&out, single)
	}
	return out[:]
}

@(private)
store_provision_bridge_agent :: proc(
	s: ^Store,
	admin: protocol.Actor,
	ws_id: string,
	raw_handle: string,
	raw_display_name: string,
	req_channel_ids: []string,
	rotate_token: bool,
	allocator := context.temp_allocator,
) -> (
	res: Bridge_Provision_Response,
	events: []protocol.Event,
	disconnect_existing: bool,
	status: int,
	err_msg: string,
) {
	clean_handle, herr := validate_bridge_handle(raw_handle)
	if herr != "" {
		return {}, nil, false, 400, herr
	}
	clean_display := strings.trim_space(raw_display_name)
	if len(clean_display) > MAX_BRIDGE_DISPLAY_NAME_BYTES {
		return {}, nil, false, 400, "display_name must be 128 characters or fewer"
	}

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if admin.workspace_id != ws_id || !actor_is_workspace_admin_locked(s, admin) {
		return {}, nil, false, 403, "forbidden: workspace owner or admin required"
	}

	// Validate all requested channels before mutating state.
	for cid in req_channel_ids {
		ch, cok := s.channels[cid]
		if !cok {
			return {}, nil, false, 404, fmt.tprintf("channel not found: %s", cid)
		}
		if ch.workspace_id != ws_id {
			return {}, nil, false, 403, "forbidden: channel does not belong to organisation workspace"
		}
		if ch.archived_at != 0 {
			return {}, nil, false, 400, fmt.tprintf("cannot attach bridge to archived channel: %s", cid)
		}
		if ch.kind != "public" && ch.kind != "private" {
			return {}, nil, false, 400, "cannot attach bridge to direct message channel"
		}
		if !can_access_channel_locked(s, admin, ch) {
			return {}, nil, false, 403, "forbidden: acting admin does not have access to channel"
		}
	}

	// Locate existing actor with this handle in the workspace, if any.
	found_existing := false
	existing_actor: protocol.Actor
	for _, a in s.actors {
		if a.workspace_id == ws_id && a.handle == clean_handle {
			found_existing = true
			existing_actor = a
			break
		}
	}

	if found_existing {
		if existing_actor.kind != "agent" {
			return {}, nil, false, 409, "handle is already in use by a human actor"
		}
		if existing_prof, pok := agent_profile_get_locked(s, existing_actor.id, context.temp_allocator); pok {
			if existing_prof.runtime != "external" {
				return {}, nil, false, 409, "handle is already in use by a hosted agent"
			}
		}
		// Only adopt agents this endpoint created. Anything else belongs to someone, and
		// adopting it would hand its channels and a fresh token to the caller.
		if !actor_is_integration_bridge_locked(s, existing_actor.id) {
			return {}, nil, false, 409, "handle is already in use by another agent"
		}
	}

	now := protocol.now_unix()
	evts := make([dynamic]protocol.Event, 0, len(req_channel_ids) + 2, allocator)
	agent: protocol.Actor
	profile: protocol.Agent_Profile
	created := false
	reactivated := false
	token := ""
	token_rotated := false

	if !found_existing {
		created = true
		dname := clean_display if clean_display != "" else clean_handle
		agent = protocol.Actor{
			id             = protocol.new_id("agt"),
			workspace_id   = strings.clone(ws_id),
			kind           = "agent",
			handle         = strings.clone(clean_handle),
			display_name   = strings.clone(dname),
			avatar_url     = "",
			owner_actor_id = strings.clone(admin.id),
			status         = "active",
			created_at     = now,
		}
		profile = agent_profile_default(agent.id, ws_id, now, context.allocator)
		profile.runtime = strings.clone("external")
		profile.enabled = true
		profile.daily_turn_budget = nil
		profile.send_mode = strings.clone("direct")

		if s.pg != nil {
			if perr := pg_exec_checked(
				s.pg,
				"INSERT INTO actors (id, workspace_id, kind, handle, display_name, owner_actor_id, status, created_at) VALUES ($1, $2, 'agent', $3, $4, $5, 'active', $6)",
				{agent.id, agent.workspace_id, agent.handle, agent.display_name, agent.owner_actor_id, fmt.tprintf("%d", now)},
			); perr != "" {
				return {}, nil, false, 500, perr
			}
			if perr := pg_upsert_agent_profile_locked(s, profile); perr != "" {
				return {}, nil, false, 500, perr
			}
		}

		s.actors[agent.id] = agent
		s.agent_profiles[agent.id] = profile
		token = issue_token_locked(s, ws_id, agent.id, INTEGRATION_BRIDGE_TOKEN_LABEL)
		token_rotated = true
		append(&evts, append_event_locked(s, ws_id, "", admin.id, "actor.updated", agent))
		append(&evts, append_event_locked(s, ws_id, "", admin.id, "agent.profile_updated", agent_profile_clone(profile, context.temp_allocator)))
	} else {
		agent = existing_actor
		was_revoked := agent.status != "active"
		actor_changed := false
		if was_revoked {
			reactivated = true
			agent.status = "active"
			actor_changed = true
		}
		if clean_display != "" && agent.display_name != clean_display {
			agent.display_name = strings.clone(clean_display)
			actor_changed = true
		}
		if agent.owner_actor_id != admin.id {
			agent.owner_actor_id = strings.clone(admin.id)
			actor_changed = true
		}

		cur_prof, _ := agent_profile_get_locked(s, agent.id, context.temp_allocator)
		prof_changed := false
		if cur_prof.runtime != "external" {
			cur_prof.runtime = "external"
			prof_changed = true
		}
		if !cur_prof.enabled {
			cur_prof.enabled = true
			prof_changed = true
		}
		if _, has_budget := cur_prof.daily_turn_budget.?; has_budget {
			cur_prof.daily_turn_budget = nil
			prof_changed = true
		}
		if cur_prof.send_mode != "direct" {
			cur_prof.send_mode = "direct"
			prof_changed = true
		}
		if prof_changed {
			cur_prof.updated_at = now
		}
		needs_store_prof := prof_changed || !(agent.id in s.agent_profiles)
		profile = agent_profile_clone(cur_prof, context.allocator) if needs_store_prof else cur_prof

		if s.pg != nil {
			if actor_changed {
				if perr := pg_exec_checked(
					s.pg,
					"UPDATE actors SET status = 'active', display_name = $2, owner_actor_id = $3 WHERE id = $1",
					{agent.id, agent.display_name, agent.owner_actor_id},
				); perr != "" {
					return {}, nil, false, 500, perr
				}
			}
			if needs_store_prof {
				if perr := pg_upsert_agent_profile_locked(s, profile); perr != "" {
					return {}, nil, false, 500, perr
				}
			}
		}

		if actor_changed {
			s.actors[agent.id] = agent
			append(&evts, append_event_locked(s, ws_id, "", admin.id, "actor.updated", agent))
		}
		if needs_store_prof {
			s.agent_profiles[agent.id] = profile
			append(&evts, append_event_locked(s, ws_id, "", admin.id, "agent.profile_updated", agent_profile_clone(profile, context.temp_allocator)))
		}

		if was_revoked || rotate_token {
			revoke_actor_tokens_locked(s, agent.id)
			token = issue_token_locked(s, ws_id, agent.id, INTEGRATION_BRIDGE_TOKEN_LABEL)
			token_rotated = true
			if !was_revoked {
				disconnect_existing = true
			}
		}
	}

	// Add channel memberships for any newly requested channels.
	Member_Joined_Payload :: struct {
		channel_id: string `json:"channel_id"`,
		actor_id:   string `json:"actor_id"`,
		role:       string `json:"role"`,
	}
	added_channels := 0
	for cid in req_channel_ids {
		mk_tmp := member_key(cid, agent.id, context.temp_allocator)
		if _, already := s.members[mk_tmp]; already {
			continue
		}
		mk_owned := member_key(cid, agent.id, context.allocator)
		s.members[mk_owned] = Channel_Member{
			workspace_id = strings.clone(ws_id),
			channel_id   = strings.clone(cid),
			actor_id     = strings.clone(agent.id),
			role         = strings.clone("member"),
			joined_at    = now,
		}
		if s.pg != nil {
			if r, _ := pq.exec_params(
				s.pg,
				"INSERT INTO channel_members (workspace_id, channel_id, actor_id, role, joined_at) VALUES ($1, $2, $3, 'member', $4) ON CONFLICT (channel_id, actor_id) DO NOTHING",
				{ws_id, cid, agent.id, fmt.tprintf("%d", now)},
			); r != nil {
				pq.PQclear(r)
			}
		}
		append(
			&evts,
			append_event_locked(
				s,
				ws_id,
				cid,
				admin.id,
				"member.joined",
				Member_Joined_Payload{channel_id = cid, actor_id = agent.id, role = "member"},
			),
		)
		added_channels += 1
	}

	// Build complete list of non-archived public/private channels the bridge agent belongs to,
	// preserving requested order first so single-channel callers see their channel as channel_id.
	all_channels := make([dynamic]string, 0, len(req_channel_ids) + 4, allocator)
	seen_channels := make(map[string]bool, len(req_channel_ids) + 4, context.temp_allocator)
	for cid in req_channel_ids {
		if !(cid in seen_channels) {
			seen_channels[cid] = true
			append(&all_channels, strings.clone(cid, allocator))
		}
	}
	extra_channels := make([dynamic]string, 0, 4, context.temp_allocator)
	for _, cm in s.members {
		if cm.workspace_id != ws_id || cm.actor_id != agent.id {
			continue
		}
		if cm.channel_id in seen_channels {
			continue
		}
		ch, cok := s.channels[cm.channel_id]
		if !cok || ch.archived_at != 0 || (ch.kind != "public" && ch.kind != "private") {
			continue
		}
		seen_channels[cm.channel_id] = true
		append(&extra_channels, cm.channel_id)
	}
	slice.sort(extra_channels[:])
	for cid in extra_channels {
		append(&all_channels, strings.clone(cid, allocator))
	}

	first_channel := all_channels[0] if len(all_channels) > 0 else ""

	detail := fmt.tprintf(
		"Provisioned bridge agent @%s (%s): created=%v reactivated=%v token_rotated=%v channels=%d added=%d",
		agent.handle,
		agent.display_name,
		created,
		reactivated,
		token_rotated,
		len(all_channels),
		added_channels,
	)
	_ = record_audit_log_locked(s, ws_id, admin.id, "integration.bridge_provisioned", agent.id, detail)

	res = Bridge_Provision_Response{
		workspace_id   = ws_id,
		agent_actor_id = agent.id,
		actor          = agent,
		profile        = agent_profile_clone(profile, allocator),
		channel_id     = first_channel,
		channel_ids    = all_channels[:],
		token          = token,
		token_rotated  = token_rotated,
		created        = created,
	}
	return res, evts[:], disconnect_existing, 201 if created else 200, ""
}

@(private)
store_validate_bridge_revoke_target :: proc(
	s: ^Store,
	ws_id: string,
	target_id: string,
) -> (
	target: protocol.Actor,
	status: int,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	act, ok := s.actors[target_id]
	if !ok {
		return {}, 404, "bridge agent not found"
	}
	if act.workspace_id != ws_id {
		return {}, 403, "forbidden: actor does not belong to organisation workspace"
	}
	if act.kind != "agent" {
		return {}, 403, "forbidden: cannot revoke non-agent actor via bridge endpoint"
	}
	prof, pok := agent_profile_get_locked(s, act.id, context.temp_allocator)
	if !pok || prof.runtime != "external" || !actor_is_integration_bridge_locked(s, act.id) {
		return {}, 403, "forbidden: target agent is not an external bridge agent"
	}
	return act, 200, ""
}

// Dispatches `/v1/integrations/*` endpoints authenticated via Accounts RS256 JWKS.
handle_integrations_route :: proc(srv: ^Server, req: Http_Request, segs: []string) -> Http_Response {
	no_store := integrations_no_store_headers()

	auth := authenticate_integration_request(srv, req)
	if !auth.ok {
		resp := json_error(auth.err_status, auth.err_msg)
		resp.headers = no_store
		return resp
	}

	if len(segs) == 3 && segs[2] == "channels" && req.method == "GET" {
		Channels_Resp :: struct {
			workspace_id: string             `json:"workspace_id"`,
			channels:     []protocol.Channel `json:"channels"`,
		}
		channels := store_list_integration_channels(&srv.store, auth.actor, auth.workspace.id)
		resp := json_response(200, Channels_Resp{workspace_id = auth.workspace.id, channels = channels})
		resp.headers = no_store
		return resp
	}

	if len(segs) == 3 && segs[2] == "bridge" && req.method == "POST" {
		b: Bridge_Provision_Request
		if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
			resp := json_error(400, "invalid JSON body")
			resp.headers = no_store
			return resp
		}
		req_channels := collect_requested_channel_ids(b.channel_ids, b.channel_id)
		res, events, disconnect_existing, status, serr := store_provision_bridge_agent(
			&srv.store,
			auth.actor,
			auth.workspace.id,
			b.handle,
			b.display_name,
			req_channels,
			b.rotate_token,
		)
		if serr != "" {
			resp := json_error(status, serr)
			resp.headers = no_store
			return resp
		}
		for evt in events {
			hub_broadcast_event(&srv.hub, evt)
		}
		if disconnect_existing {
			hub_disconnect_actors(&srv.hub, {res.agent_actor_id})
			write_token_cache_invalidate_agent(&srv.write_tokens, res.agent_actor_id)
		}
		resp := json_response(status, res)
		resp.headers = no_store
		return resp
	}

	if len(segs) == 4 && segs[2] == "bridge" && req.method == "DELETE" {
		target_id := segs[3]
		target, vstatus, verr := store_validate_bridge_revoke_target(&srv.store, auth.workspace.id, target_id)
		if verr != "" {
			resp := json_error(vstatus, verr)
			resp.headers = no_store
			return resp
		}

		revoked_ids, rerr := store_revoke_actor(&srv.store, auth.actor, auth.workspace.id, target_id)
		if rerr != "" {
			resp := json_error(403 if strings.has_prefix(rerr, "forbidden") else 404, rerr)
			resp.headers = no_store
			return resp
		}

		{
			sync.mutex_lock(&srv.store.mu)
			_ = record_audit_log_locked(
				&srv.store,
				auth.workspace.id,
				auth.actor.id,
				"integration.bridge_revoked",
				target.id,
				fmt.tprintf("Revoked bridge agent @%s (%s)", target.handle, target.display_name),
			)
			sync.mutex_unlock(&srv.store.mu)
		}

		hub_disconnect_actors(&srv.hub, revoked_ids)
		agent_client_clear_actors(&srv.agent_clients, revoked_ids)
		write_token_cache_invalidate_actors(&srv.write_tokens, revoked_ids)

		resp := json_response(
			200,
			Bridge_Revoke_Response{
				ok                = true,
				workspace_id      = auth.workspace.id,
				agent_actor_id    = target.id,
				revoked_actor_ids = revoked_ids,
			},
		)
		resp.headers = no_store
		return resp
	}

	resp := json_error(404, "not found")
	resp.headers = no_store
	return resp
}

INTEGRATION_BRIDGE_TOKEN_LABEL :: "integration-bridge"

// Reports whether the agent was created by the bridge endpoint: it holds (or held) a token
// with the bridge label. Revoked tokens are kept, so this survives a revoke.
actor_is_integration_bridge_locked :: proc(s: ^Store, actor_id: string) -> bool {
	for _, rec in s.tokens_by_hash {
		if rec.actor_id == actor_id && rec.label == INTEGRATION_BRIDGE_TOKEN_LABEL {
			return true
		}
	}
	return false
}
