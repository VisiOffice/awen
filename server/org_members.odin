package server

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import "awen:httpclient"
import "awen:protocol"

// Regular sync of each VisiOffice organisation's people into its workspace, so
// they can be found and messaged before they first sign in to Awen, and lose
// access after they leave the organisation.
//
// Accounts must grant Awen's client `organisation_members`. Without it the
// endpoint answers 403 and the sync changes nothing.

DEFAULT_ORG_MEMBERS_SYNC_SECS :: 300

@(private = "file")
ORG_MEMBERS_PAGE_LIMIT :: 500

@(private = "file")
ORG_MEMBERS_MAX_PAGES :: 200

Visi_Org_Member :: struct {
	sub:   string `json:"sub"`,
	name:  string `json:"name"`,
	email: string `json:"email"`,
	role:  string `json:"role"`,
}

Visi_Org_Members_Page :: struct {
	members:     []Visi_Org_Member `json:"members"`,
	next_cursor: string `json:"next_cursor"`,
}

// Reads every page of an organisation's members. ok is false unless the whole
// list was read, so a partial list can never look like people leaving.
fetch_visioffice_org_members :: proc(srv: ^Server, organisation_id: string) -> (members: []Visi_Org_Member, status: int, ok: bool) {
	out := make([dynamic]Visi_Org_Member, context.temp_allocator)
	basic_hdr := httpclient.basic_auth_header(srv.cfg.oidc_client_id, srv.cfg.oidc_client_secret)
	cursor := ""
	for _ in 0 ..< ORG_MEMBERS_MAX_PAGES {
		url := fmt.tprintf(
			"%s/api/apps/organisations/%s/members?limit=%d",
			strings.trim_right(srv.cfg.oidc_issuer, "/"),
			protocol.form_url_encode(organisation_id),
			ORG_MEMBERS_PAGE_LIMIT,
		)
		if cursor != "" {
			url = fmt.tprintf("%s&cursor=%s", url, protocol.form_url_encode(cursor))
		}
		resp := httpclient.get(url, {basic_hdr, "Accept: application/json"}, 10, context.temp_allocator)
		if resp.err != "" || resp.status != 200 {
			return nil, resp.status, false
		}
		page: Visi_Org_Members_Page
		if json.unmarshal(transmute([]byte)resp.body, &page, allocator = context.temp_allocator) != nil {
			return nil, resp.status, false
		}
		append(&out, ..page.members)
		if page.next_cursor == "" {
			return out[:], 200, true
		}
		cursor = page.next_cursor
	}
	return nil, 200, false
}

// Applies a complete member list to a workspace: adds and updates the people on
// it, and returns the users to remove. started_at is when the list was asked
// for; anyone verified since then may have joined too late to be on it.
store_apply_org_members :: proc(
	s: ^Store,
	issuer: string,
	ws_id: string,
	members: []Visi_Org_Member,
	started_at: i64,
	events: ^[dynamic]protocol.Event,
	allocator := context.temp_allocator,
) -> (
	left_user_ids: []string,
) {
	left := make([dynamic]string, allocator)
	// An organisation always has an owner, so an empty list is not believable.
	if len(members) == 0 {
		return left[:]
	}

	listed := make(map[string]bool, len(members), context.temp_allocator)
	for m in members {
		if m.sub == "" {
			continue
		}
		listed[m.sub] = true
		user, uok := upsert_org_member_user(s, issuer, m)
		if !uok {
			continue
		}

		sync.mutex_lock(&s.mu)
		wm, has_wm := s.workspace_members[fmt.tprintf("%s:%s", ws_id, user.id)]
		act := s.actors[wm.actor_id] if has_wm else protocol.Actor{}
		current := has_wm && wm.revoked_at == 0
		switch {
		case current && act.status == "revoked":
			// Removed by a workspace admin in Awen: leave them removed.
		case current && act.display_name == user.display_name && wm.role == m.role:
			// Nothing changed.
		case:
			_ = ensure_org_member_locked(s, ws_id, user, m.role, protocol.now_unix(), events)
		}
		sync.mutex_unlock(&s.mu)
	}

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	for _, wm in s.workspace_members {
		if wm.workspace_id != ws_id || wm.revoked_at != 0 || wm.last_verified_at >= started_at {
			continue
		}
		user, uok := s.users[wm.user_id]
		if uok && user.issuer == issuer && !(user.subject in listed) {
			append(&left, strings.clone(wm.user_id, allocator))
		}
	}
	return left[:]
}

// Creates or updates the listed person's user, keeping what only sign-in knows.
@(private = "file")
upsert_org_member_user :: proc(s: ^Store, issuer: string, m: Visi_Org_Member) -> (user: protocol.User, ok: bool) {
	sync.mutex_lock(&s.mu)
	id, found := s.user_by_identity[fmt.tprintf("%s|%s", issuer, m.sub)]
	existing := s.users[id] if found else protocol.User{}
	sync.mutex_unlock(&s.mu)

	name := m.name if m.name != "" else existing.display_name
	email := m.email if m.email != "" else existing.email
	if found && existing.display_name == name && existing.email == email {
		return existing, true
	}
	u, err := store_upsert_user(s, issuer, m.sub, email, name, existing.entitlement_json)
	return u, err == ""
}

// Syncs one organisation. Returns the HTTP status of the member list.
sync_org_members :: proc(srv: ^Server, ws: protocol.Workspace) -> (status: int) {
	started_at := protocol.now_unix()
	members, st, ok := fetch_visioffice_org_members(srv, ws.external_org_id)
	if !ok {
		return st
	}
	events := make([dynamic]protocol.Event, context.temp_allocator)
	left := store_apply_org_members(&srv.store, srv.cfg.oidc_issuer, ws.id, members, started_at, &events)
	for evt in events {
		hub_broadcast_event(&srv.hub, evt)
	}
	for user_id in left {
		revoked := store_revoke_user_workspace_member(&srv.store, user_id, ws.id)
		hub_disconnect_actors(&srv.hub, revoked)
		agent_client_clear_actors(&srv.agent_clients, revoked)
		write_token_cache_invalidate_actors(&srv.write_tokens, revoked)
	}
	return st
}

// Syncs every organisation workspace. Stops early when Accounts refuses
// Awen's credentials or rate limits it.
sync_all_org_members :: proc(srv: ^Server) -> (last_status: int) {
	workspaces := make([dynamic]protocol.Workspace, context.temp_allocator)
	sync.mutex_lock(&srv.store.mu)
	for _, w in srv.store.workspaces {
		if w.external_org_id != "" {
			append(&workspaces, w)
		}
	}
	sync.mutex_unlock(&srv.store.mu)

	for ws in workspaces {
		if !sync.atomic_load(&srv.running) {
			break
		}
		last_status = sync_org_members(srv, ws)
		if last_status == 401 || last_status == 429 {
			break
		}
	}
	return last_status
}

org_members_sync_loop :: proc(srv: ^Server) {
	wait_secs: i64 = min(srv.cfg.org_members_sync_secs, 15)
	logged_status := 200
	for sync.atomic_load(&srv.running) {
		for waited: i64 = 0; waited < wait_secs && sync.atomic_load(&srv.running); waited += 1 {
			time.sleep(1 * time.Second)
		}
		if !sync.atomic_load(&srv.running) {
			break
		}
		status := sync_all_org_members(srv)
		// Log a problem once, not on every pass.
		if status != logged_status && status != 0 {
			fmt.printf("visioffice organisation members sync: HTTP %d\n", status)
			logged_status = status
		}
		free_all(context.temp_allocator)
		wait_secs = srv.cfg.org_members_sync_secs
	}
}
