package server

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:pq"
import "awen:protocol"

@(private)
slugify_org_name :: proc(name: string, fallback_id: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, len(name) + 8, allocator)
	prev_dash := false
	for i := 0; i < len(name); i += 1 {
		c := name[i]
		if c >= 'A' && c <= 'Z' {
			c = c + ('a' - 'A')
		}
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') {
			strings.write_byte(&b, c)
			prev_dash = false
		} else if !prev_dash && strings.builder_len(b) > 0 {
			strings.write_byte(&b, '-')
			prev_dash = true
		}
	}
	out := strings.trim(strings.to_string(b), "-")
	if out == "" {
		short := fallback_id[:min(8, len(fallback_id))]
		return fmt.aprintf("org-%s", strings.to_lower(short, context.temp_allocator), allocator = allocator)
	}
	return out
}

@(private)
handle_from_email_or_name :: proc(email, display_name, subject: string, allocator := context.temp_allocator) -> string {
	base := display_name
	if at := strings.index_byte(email, '@'); at > 0 {
		base = email[:at]
	}
	if base == "" {
		base = subject[:min(8, len(subject))]
	}
	b := strings.builder_make(0, len(base), allocator)
	for i := 0; i < len(base); i += 1 {
		c := base[i]
		if c >= 'A' && c <= 'Z' {
			c = c + ('a' - 'A')
		}
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_' {
			strings.write_byte(&b, c)
		}
	}
	out := strings.to_string(b)
	return out if out != "" else "member"
}

// Upserts a global User strictly keyed by (issuer, subject) — never by email.
store_upsert_user :: proc(
	s: ^Store,
	issuer: string,
	subject: string,
	email: string,
	display_name: string,
	entitlement_json: string,
) -> (
	u: protocol.User,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if issuer == "" || subject == "" {
		return {}, "issuer and subject are required"
	}
	now := protocol.now_unix()
	ent := entitlement_json if entitlement_json != "" else "{}"
	dname := display_name if display_name != "" else email
	if dname == "" {
		dname = subject
	}

	ik := fmt.tprintf("%s|%s", issuer, subject)
	if existing_id, found := s.user_by_identity[ik]; found {
		u = s.users[existing_id]
		u.email = strings.clone(email)
		u.display_name = strings.clone(dname)
		u.entitlement_json = strings.clone(ent)
		u.updated_at = now
		s.users[existing_id] = u

		if s.pg != nil {
			if err := pg_exec_checked(
				s.pg,
				"UPDATE users SET email = $2, display_name = $3, entitlement_json = $4::jsonb, updated_at = $5 WHERE id = $1",
				{u.id, u.email, u.display_name, u.entitlement_json, fmt.tprintf("%d", now)},
			); err != "" {
				return {}, err
			}
		}
		return u, ""
	}

	u = protocol.User{
		id               = protocol.new_id("usr"),
		issuer           = strings.clone(issuer),
		subject          = strings.clone(subject),
		email            = strings.clone(email),
		display_name     = strings.clone(dname),
		entitlement_json = strings.clone(ent),
		created_at       = now,
		updated_at       = now,
	}
	s.users[u.id] = u
	s.user_by_identity[fmt.aprintf("%s|%s", issuer, subject)] = u.id

	if s.pg != nil {
		if err := pg_exec_checked(
			s.pg,
			"INSERT INTO users (id, issuer, subject, email, display_name, entitlement_json, created_at, updated_at) VALUES ($1, $2, $3, $4, $5, $6::jsonb, $7, $8)",
			{u.id, u.issuer, u.subject, u.email, u.display_name, u.entitlement_json, fmt.tprintf("%d", now), fmt.tprintf("%d", now)},
		); err != "" {
			return {}, err
		}
	}
	return u, ""
}

store_create_session :: proc(
	s: ^Store,
	user: protocol.User,
	sid: string,
	auth_time: i64,
	ttl_secs: i64,
) -> (
	sess: protocol.Browser_Session,
	raw_cookie: string,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	raw_cookie = protocol.random_hex(32)
	id_hash := protocol.hash_token(raw_cookie)
	now := protocol.now_unix()
	ttl := ttl_secs if ttl_secs > 0 else 12 * 3600

	sess = protocol.Browser_Session{
		id         = id_hash,
		user_id    = strings.clone(user.id),
		issuer     = strings.clone(user.issuer),
		subject    = strings.clone(user.subject),
		sid        = strings.clone(sid),
		auth_time  = auth_time,
		expires_at = now + ttl,
		revoked_at = 0,
		created_at = now,
	}
	s.sessions[sess.id] = sess

	if s.pg != nil {
		if err := pg_exec_checked(
			s.pg,
			"INSERT INTO browser_sessions (id, user_id, issuer, subject, sid, auth_time, expires_at, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7, $8)",
			{
				sess.id,
				sess.user_id,
				sess.issuer,
				sess.subject,
				sess.sid,
				fmt.tprintf("%d", sess.auth_time),
				fmt.tprintf("%d", sess.expires_at),
				fmt.tprintf("%d", now),
			},
		); err != "" {
			return {}, "", err
		}
	}
	return sess, raw_cookie, ""
}

store_get_session :: proc(s: ^Store, raw_cookie: string) -> (sess: protocol.Browser_Session, user: protocol.User, ok: bool) {
	if raw_cookie == "" {
		return {}, {}, false
	}
	id_hash := protocol.hash_token(raw_cookie, context.temp_allocator)
	now := protocol.now_unix()

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	found, sok := s.sessions[id_hash]
	if !sok || found.revoked_at != 0 || found.expires_at <= now {
		return {}, {}, false
	}
	u, uok := s.users[found.user_id]
	if !uok {
		return {}, {}, false
	}
	return found, u, true
}

store_revoke_session :: proc(s: ^Store, session_id: string) -> bool {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	sess, ok := s.sessions[session_id]
	if !ok || sess.revoked_at != 0 {
		return false
	}
	now := protocol.now_unix()
	sess.revoked_at = now
	s.sessions[session_id] = sess

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"UPDATE browser_sessions SET revoked_at = $2 WHERE id = $1",
			{session_id, fmt.tprintf("%d", now)},
		)
	}
	return true
}

// Revokes one native device token (used when a desktop or mobile client signs out).
store_revoke_device_token :: proc(s: ^Store, token_id: string) -> bool {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	now := protocol.now_unix()
	for h, dt in s.device_tokens_by_hash {
		if dt.id != token_id {
			continue
		}
		if dt.revoked_at != 0 {
			return false
		}
		updated := dt
		updated.revoked_at = now
		s.device_tokens_by_hash[h] = updated
		if s.pg != nil {
			_ = pg_exec_checked(s.pg, "UPDATE device_tokens SET revoked_at = $2 WHERE id = $1", {token_id, fmt.tprintf("%d", now)})
		}
		return true
	}
	return false
}

// Back-channel logout SessionEnder: ends sessions by (issuer, sid) when sid is present,
// or every session for (issuer, subject) when sid is empty.
store_end_sessions :: proc(
	s: ^Store,
	issuer: string,
	subject: string,
	sid: string,
	allocator := context.temp_allocator,
) -> (
	ended_ids: []string,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	now := protocol.now_unix()
	ids := make([dynamic]string, allocator)

	for id, sess in s.sessions {
		if sess.revoked_at != 0 || sess.issuer != issuer {
			continue
		}
		match := false
		if sid != "" {
			match = (sess.sid == sid) && (subject == "" || sess.subject == subject)
		} else if subject != "" {
			match = (sess.subject == subject)
		}
		if match {
			updated := sess
			updated.revoked_at = now
			s.sessions[id] = updated
			append(&ids, id)
		}
	}

	if s.pg != nil {
		err: string
		if sid != "" && subject != "" {
			err = pg_exec_checked(
				s.pg,
				"UPDATE browser_sessions SET revoked_at = $4 WHERE issuer = $1 AND subject = $2 AND sid = $3 AND revoked_at IS NULL",
				{issuer, subject, sid, fmt.tprintf("%d", now)},
			)
		} else if sid != "" {
			err = pg_exec_checked(
				s.pg,
				"UPDATE browser_sessions SET revoked_at = $3 WHERE issuer = $1 AND sid = $2 AND revoked_at IS NULL",
				{issuer, sid, fmt.tprintf("%d", now)},
			)
		} else if subject != "" {
			err = pg_exec_checked(
				s.pg,
				"UPDATE browser_sessions SET revoked_at = $3 WHERE issuer = $1 AND subject = $2 AND revoked_at IS NULL",
				{issuer, subject, fmt.tprintf("%d", now)},
			)
		}
		if err != "" {
			return nil, err
		}
	}

	// Native device tokens (desktop, iOS, Android) minted from the same Accounts sign-in.
	// By sid when the logout token names one; otherwise every token of that person.
	user_id := ""
	if subject != "" {
		user_id = s.user_by_identity[fmt.tprintf("%s|%s", issuer, subject)] or_else ""
	}
	dev_ids := make([dynamic]string, context.temp_allocator)
	for h, dt in s.device_tokens_by_hash {
		if dt.revoked_at != 0 {
			continue
		}
		if u, uok := s.users[dt.user_id]; !uok || u.issuer != issuer {
			continue
		}
		match := false
		if sid != "" {
			match = dt.sid == sid && (subject == "" || (user_id != "" && dt.user_id == user_id))
		} else if user_id != "" {
			match = dt.user_id == user_id
		}
		if match {
			updated := dt
			updated.revoked_at = now
			s.device_tokens_by_hash[h] = updated
			append(&ids, dt.id)
			append(&dev_ids, dt.id)
		}
	}
	if s.pg != nil {
		for id in dev_ids {
			if err := pg_exec_checked(
				s.pg,
				"UPDATE device_tokens SET revoked_at = $2 WHERE id = $1 AND revoked_at IS NULL",
				{id, fmt.tprintf("%d", now)},
			); err != "" {
				return nil, err
			}
		}
	}

	return ids[:], ""
}

// Native client handoff (desktop, iOS, Android): one-time code -> Awen device token.
store_create_native_code :: proc(
	s: ^Store,
	user_id: string,
	sid: string,
	redirect_uri: string,
) -> (
	raw_code: string,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	raw_code = protocol.random_hex(24)
	chash := protocol.hash_token(raw_code)
	now := protocol.now_unix()
	rec := Native_Auth_Code{
		code_hash    = chash,
		user_id      = strings.clone(user_id),
		sid          = strings.clone(sid),
		redirect_uri = strings.clone(redirect_uri),
		expires_at   = now + 60,
		used_at      = 0,
		created_at   = now,
	}
	s.native_auth_codes[chash] = rec

	if s.pg != nil {
		if err := pg_exec_checked(
			s.pg,
			"INSERT INTO native_auth_codes (code_hash, user_id, sid, redirect_uri, expires_at, created_at) VALUES ($1, $2, $3, $4, $5, $6)",
			{rec.code_hash, rec.user_id, rec.sid, rec.redirect_uri, fmt.tprintf("%d", rec.expires_at), fmt.tprintf("%d", now)},
		); err != "" {
			return "", err
		}
	}
	return raw_code, ""
}

store_exchange_native_code :: proc(
	s: ^Store,
	raw_code: string,
	platform: string,
	label: string,
) -> (
	raw_device_token: string,
	dt: Device_Token,
	user: protocol.User,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	chash := protocol.hash_token(raw_code, context.temp_allocator)
	now := protocol.now_unix()
	code_rec, ok := s.native_auth_codes[chash]
	if !ok || code_rec.used_at != 0 || code_rec.expires_at <= now {
		return "", {}, {}, "invalid or expired code"
	}
	code_rec.used_at = now
	s.native_auth_codes[chash] = code_rec

	u, uok := s.users[code_rec.user_id]
	if !uok {
		return "", {}, {}, "user not found"
	}

	raw_device_token = fmt.aprintf("awen_dev_%s", protocol.random_hex(24, context.temp_allocator))
	thash := protocol.hash_token(raw_device_token)
	plat := platform if platform != "" else "desktop"
	dt = Device_Token{
		id         = protocol.new_id("dtok"),
		user_id    = strings.clone(u.id),
		token_hash = thash,
		platform   = strings.clone(plat),
		label      = strings.clone(label),
		sid        = strings.clone(code_rec.sid),
		expires_at = now + 30 * 86400,
		revoked_at = 0,
		created_at = now,
	}
	s.device_tokens_by_hash[thash] = dt

	if s.pg != nil {
		_ = pg_exec_checked(s.pg, "UPDATE native_auth_codes SET used_at = $2 WHERE code_hash = $1", {chash, fmt.tprintf("%d", now)})
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO device_tokens (id, user_id, token_hash, platform, label, expires_at, created_at, sid) VALUES ($1, $2, $3, $4, $5, $6, $7, $8)",
			{dt.id, dt.user_id, dt.token_hash, dt.platform, dt.label, fmt.tprintf("%d", dt.expires_at), fmt.tprintf("%d", now), dt.sid},
		)
	}
	return raw_device_token, dt, u, ""
}

store_authenticate_device_token :: proc(s: ^Store, raw_token: string) -> (user: protocol.User, dt: Device_Token, ok: bool) {
	if !strings.has_prefix(raw_token, "awen_dev_") {
		return {}, {}, false
	}
	thash := protocol.hash_token(raw_token, context.temp_allocator)
	now := protocol.now_unix()
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	found, dok := s.device_tokens_by_hash[thash]
	if !dok || found.revoked_at != 0 || (found.expires_at > 0 && found.expires_at <= now) {
		return {}, {}, false
	}
	u, uok := s.users[found.user_id]
	if !uok {
		return {}, {}, false
	}
	return u, found, true
}

External_Org_Spec :: struct {
	organisation_id:     string,
	name:                string,
	role:                string,
	storage_limit_bytes: i64,
	session_max_age:     i64,
}

// Finds or creates the user's actor and membership in an organisation's workspace,
// and makes both active. Appends an "actor.updated" event when the actor changed.
@(private)
ensure_org_member_locked :: proc(
	s: ^Store,
	ws_id: string,
	user: protocol.User,
	org_role: string,
	now: i64,
	events: ^[dynamic]protocol.Event,
) -> (
	member_actor_id: string,
) {
	wk := fmt.tprintf("%s:%s", ws_id, user.id)
	actor_id := ""
	if existing_wm, has_wm := s.workspace_members[wk]; has_wm {
		actor_id = existing_wm.actor_id
		if act, aok := s.actors[actor_id]; aok {
			prev_status, prev_name := act.status, act.display_name
			act.status = "active"
			if user.display_name != "" {
				act.display_name = strings.clone(user.display_name)
			}
			s.actors[actor_id] = act
			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"UPDATE actors SET status = 'active', display_name = $2 WHERE id = $1",
					{actor_id, act.display_name},
				)
			}
			if act.status != prev_status || act.display_name != prev_name {
				evt := append_event_locked(s, ws_id, "", act.id, "actor.updated", hydrate_actor_locked(s, act))
				if events != nil {
					append(events, evt)
				}
			}
		}
	} else {
		base_handle := handle_from_email_or_name(user.email, user.display_name, user.subject)
		handle := base_handle
		suffix := 2
		for {
			collision := false
			for _, a in s.actors {
				if a.workspace_id == ws_id && a.handle == handle {
					collision = true
					break
				}
			}
			if !collision {
				break
			}
			handle = fmt.tprintf("%s%d", base_handle, suffix)
			suffix += 1
		}
		act := protocol.Actor{
			id           = protocol.new_id("act"),
			workspace_id = strings.clone(ws_id),
			user_id      = strings.clone(user.id),
			kind         = "human",
			handle       = strings.clone(handle),
			display_name = strings.clone(user.display_name if user.display_name != "" else handle),
			status       = "active",
			created_at   = now,
		}
		s.actors[act.id] = act
		actor_id = act.id
		if s.pg != nil {
			_ = pg_exec_checked(
				s.pg,
				"INSERT INTO actors (id, workspace_id, user_id, kind, handle, display_name, status, created_at) VALUES ($1, $2, $3, 'human', $4, $5, 'active', $6)",
				{act.id, act.workspace_id, act.user_id, act.handle, act.display_name, fmt.tprintf("%d", now)},
			)
		}
		evt := append_event_locked(s, ws_id, "", act.id, "actor.updated", hydrate_actor_locked(s, act))
		if events != nil {
			append(events, evt)
		}
	}

	role := org_role
	if role != "owner" && role != "admin" && role != "member" {
		role = "member"
	}
	wm := Workspace_Member{
		workspace_id     = strings.clone(ws_id),
		user_id          = strings.clone(user.id),
		actor_id         = strings.clone(actor_id),
		role             = strings.clone(role),
		last_verified_at = now,
		revoked_at       = 0,
	}
	s.workspace_members[fmt.aprintf("%s:%s", ws_id, user.id)] = wm
	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO workspace_members (workspace_id, user_id, actor_id, role, last_verified_at, revoked_at) VALUES ($1, $2, $3, $4, $5, NULL) ON CONFLICT (workspace_id, user_id) DO UPDATE SET role = EXCLUDED.role, last_verified_at = EXCLUDED.last_verified_at, revoked_at = NULL",
			{wm.workspace_id, wm.user_id, wm.actor_id, wm.role, fmt.tprintf("%d", now)},
		)
	}
	return actor_id
}

// Syncs a VisiOffice user's organisation memberships into Awen workspaces and actors.
// When events is given, it receives an "actor.updated" event for each actor that
// was added, reactivated or renamed, for the caller to broadcast.
store_sync_external_orgs :: proc(
	s: ^Store,
	user: protocol.User,
	orgs: []External_Org_Spec,
	allocator := context.temp_allocator,
	events: ^[dynamic]protocol.Event = nil,
) -> (
	revoked_actor_ids: []string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	now := protocol.now_unix()
	active_org_ids := make(map[string]bool, len(orgs), context.temp_allocator)

	for org in orgs {
		if org.organisation_id == "" {
			continue
		}
		active_org_ids[org.organisation_id] = true

		// Find or create workspace by external_org_id.
		ws_id := ""
		for id, w in s.workspaces {
			if w.external_org_id == org.organisation_id {
				ws_id = id
				updated := w
				if org.name != "" {
					updated.name = strings.clone(org.name)
				}
				updated.storage_limit_bytes = org.storage_limit_bytes
				updated.session_max_age = org.session_max_age
				s.workspaces[id] = updated
				if s.pg != nil {
					_ = pg_exec_checked(
						s.pg,
						"UPDATE workspaces SET name = $2, storage_limit_bytes = $3, session_max_age = $4 WHERE id = $1",
						{
							id,
							updated.name,
							fmt.tprintf("%d", updated.storage_limit_bytes),
							fmt.tprintf("%d", updated.session_max_age),
						},
					)
				}
				break
			}
		}

		is_new_ws := ws_id == ""
		if is_new_ws {
			base_slug := slugify_org_name(org.name, org.organisation_id)
			slug := base_slug
			suffix := 2
			for {
				collision := false
				for _, w in s.workspaces {
					if w.slug == slug {
						collision = true
						break
					}
				}
				if !collision {
					break
				}
				slug = fmt.tprintf("%s-%d", base_slug, suffix)
				suffix += 1
			}
			ws := protocol.Workspace{
				id                  = protocol.new_id("ws"),
				slug                = strings.clone(slug),
				name                = strings.clone(org.name if org.name != "" else slug),
				external_org_id     = strings.clone(org.organisation_id),
				storage_limit_bytes = org.storage_limit_bytes,
				session_max_age     = org.session_max_age,
				created_at          = now,
			}
			s.workspaces[ws.id] = ws
			ws_id = ws.id
			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"INSERT INTO workspaces (id, slug, name, external_org_id, storage_limit_bytes, session_max_age, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7)",
					{
						ws.id,
						ws.slug,
						ws.name,
						ws.external_org_id,
						fmt.tprintf("%d", ws.storage_limit_bytes),
						fmt.tprintf("%d", ws.session_max_age),
						fmt.tprintf("%d", now),
					},
				)
			}
		}

		actor_id := ensure_org_member_locked(s, ws_id, user, org.role, now, events)

		// Ensure default #general channel exists on brand new org workspace.
		if is_new_ws {
			ch := protocol.Channel{
				id           = protocol.new_id("ch"),
				workspace_id = strings.clone(ws_id),
				kind         = "public",
				name         = "general",
				topic        = "Workspace-wide announcements and collaboration",
				created_by   = strings.clone(actor_id),
				created_at   = now,
			}
			s.channels[ch.id] = ch
			mk := member_key(ch.id, actor_id, context.allocator)
			s.members[mk] = Channel_Member{
				workspace_id = strings.clone(ws_id),
				channel_id   = strings.clone(ch.id),
				actor_id     = strings.clone(actor_id),
				role         = "owner",
				joined_at    = now,
			}
			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"INSERT INTO channels (id, workspace_id, kind, name, topic, created_by, created_at) VALUES ($1, $2, 'public', 'general', $3, $4, $5)",
					{ch.id, ch.workspace_id, ch.topic, ch.created_by, fmt.tprintf("%d", now)},
				)
				_ = pg_exec_checked(
					s.pg,
					"INSERT INTO channel_members (workspace_id, channel_id, actor_id, role, joined_at) VALUES ($1, $2, $3, 'owner', $4)",
					{ch.workspace_id, ch.id, actor_id, fmt.tprintf("%d", now)},
				)
			}
		}
	}

	// Revoke any previously linked VisiOffice org memberships no longer present.
	revoked := make([dynamic]string, allocator)
	for wk, wm in s.workspace_members {
		if wm.user_id != user.id || wm.revoked_at != 0 {
			continue
		}
		ws, wok := s.workspaces[wm.workspace_id]
		if !wok || ws.external_org_id == "" {
			continue
		}
		if !(ws.external_org_id in active_org_ids) {
			updated_wm := wm
			updated_wm.revoked_at = now
			s.workspace_members[wk] = updated_wm
			if act, aok := s.actors[wm.actor_id]; aok {
				act.status = "revoked"
				s.actors[wm.actor_id] = act
				append(&revoked, wm.actor_id)
				// Cascade to owned agents in that workspace!
				for aid, a in s.actors {
					if a.workspace_id == wm.workspace_id && a.owner_actor_id == wm.actor_id && a.status != "revoked" {
						ua := a
						ua.status = "revoked"
						s.actors[aid] = ua
						append(&revoked, aid)
					}
				}
			}
			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"UPDATE workspace_members SET revoked_at = $3 WHERE workspace_id = $1 AND user_id = $2",
					{wm.workspace_id, wm.user_id, fmt.tprintf("%d", now)},
				)
				_ = pg_exec_checked(
					s.pg,
					"UPDATE actors SET status = 'revoked' WHERE id = $1 OR owner_actor_id = $1",
					{wm.actor_id},
				)
			}
		}
	}
	return revoked[:]
}

store_revoke_user_workspace_member :: proc(
	s: ^Store,
	user_id: string,
	workspace_id: string,
	allocator := context.temp_allocator,
) -> []string {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	now := protocol.now_unix()
	revoked := make([dynamic]string, allocator)
	wk := fmt.tprintf("%s:%s", workspace_id, user_id)
	if wm, ok := s.workspace_members[wk]; ok {
		wm.revoked_at = now
		s.workspace_members[wk] = wm
		if act, aok := s.actors[wm.actor_id]; aok {
			act.status = "revoked"
			s.actors[wm.actor_id] = act
			append(&revoked, wm.actor_id)
			for aid, a in s.actors {
				if a.workspace_id == workspace_id && a.owner_actor_id == wm.actor_id && a.status != "revoked" {
					ua := a
					ua.status = "revoked"
					s.actors[aid] = ua
					append(&revoked, aid)
				}
			}
		}
		if s.pg != nil {
			_ = pg_exec_checked(
				s.pg,
				"UPDATE workspace_members SET revoked_at = $3 WHERE workspace_id = $1 AND user_id = $2",
				{workspace_id, user_id, fmt.tprintf("%d", now)},
			)
			_ = pg_exec_checked(
				s.pg,
				"UPDATE actors SET status = 'revoked' WHERE id = $1 OR owner_actor_id = $1",
				{wm.actor_id},
			)
		}
	}
	return revoked[:]
}

store_get_workspace_member :: proc(s: ^Store, workspace_id, user_id: string) -> (wm: Workspace_Member, act: protocol.Actor, ws: protocol.Workspace, ok: bool) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	wk := fmt.tprintf("%s:%s", workspace_id, user_id)
	found, wok := s.workspace_members[wk]
	if !wok || found.revoked_at != 0 {
		return {}, {}, {}, false
	}
	a, aok := s.actors[found.actor_id]
	if !aok || a.status != "active" {
		return {}, {}, {}, false
	}
	w, wsok := s.workspaces[workspace_id]
	if !wsok {
		return {}, {}, {}, false
	}
	w.role = found.role
	return found, hydrate_actor_locked(s, a), w, true
}

store_touch_workspace_verified :: proc(s: ^Store, workspace_id, user_id, role: string) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	wk := fmt.tprintf("%s:%s", workspace_id, user_id)
	if wm, ok := s.workspace_members[wk]; ok {
		now := protocol.now_unix()
		wm.last_verified_at = now
		if role == "owner" || role == "admin" || role == "member" {
			wm.role = strings.clone(role)
		}
		s.workspace_members[wk] = wm
		if s.pg != nil {
			_ = pg_exec_checked(
				s.pg,
				"UPDATE workspace_members SET last_verified_at = $3, role = $4 WHERE workspace_id = $1 AND user_id = $2",
				{workspace_id, user_id, fmt.tprintf("%d", now), wm.role},
			)
		}
	}
}

store_list_user_workspaces :: proc(s: ^Store, user_id: string, allocator := context.temp_allocator) -> []protocol.Workspace {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	out := make([dynamic]protocol.Workspace, allocator)
	for _, wm in s.workspace_members {
		if wm.user_id != user_id || wm.revoked_at != 0 {
			continue
		}
		if w, ok := s.workspaces[wm.workspace_id]; ok {
			w.role = wm.role
			append(&out, w)
		}
	}
	return out[:]
}

store_get_workspace_by_slug :: proc(s: ^Store, slug: string) -> (protocol.Workspace, bool) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	for _, w in s.workspaces {
		if w.slug == slug {
			return w, true
		}
	}
	return {}, false
}

// 1:1 and group DMs deduplicated via canonical sorted participant actor IDs (dm_key).
store_create_or_get_dm :: proc(
	s: ^Store,
	actor: protocol.Actor,
	workspace_id: string,
	participant_ids: []string,
) -> (
	ch: protocol.Channel,
	created: bool,
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if actor.workspace_id != workspace_id {
		return {}, false, {}, "forbidden: workspace mismatch"
	}

	// Build deduplicated sorted participant list including caller.
	seen := make(map[string]bool, len(participant_ids) + 1, context.temp_allocator)
	ids := make([dynamic]string, 0, len(participant_ids) + 1, context.temp_allocator)
	seen[actor.id] = true
	append(&ids, actor.id)

	for pid in participant_ids {
		if pid == "" || (pid in seen) {
			continue
		}
		target, tok := s.actors[pid]
		if !tok || target.workspace_id != workspace_id || target.status != "active" {
			return {}, false, {}, "participant actor not found"
		}
		seen[pid] = true
		append(&ids, pid)
	}
	if len(ids) < 2 {
		return {}, false, {}, "at least one other participant is required"
	}

	slice.sort(ids[:])
	dm_key := fmt.tprintf("dm:%s", strings.join(ids[:], ",", context.temp_allocator))

	for _, existing in s.channels {
		if existing.workspace_id == workspace_id && existing.dm_key == dm_key {
			return existing, false, {}, ""
		}
	}

	// Human-friendly DM name from other participant names.
	names := make([dynamic]string, 0, len(ids), context.temp_allocator)
	for pid in ids {
		if pid == actor.id {
			continue
		}
		if a, aok := s.actors[pid]; aok {
			append(&names, a.display_name)
		}
	}
	dm_name := strings.join(names[:], ", ", context.temp_allocator)
	ckind := "dm" if len(ids) == 2 else "group_dm"
	now := protocol.now_unix()

	ch = protocol.Channel{
		id           = protocol.new_id("ch"),
		workspace_id = strings.clone(workspace_id),
		kind         = ckind,
		name         = strings.clone(dm_name),
		topic        = "",
		dm_key       = strings.clone(dm_key),
		created_by   = strings.clone(actor.id),
		created_at   = now,
	}
	s.channels[ch.id] = ch

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO channels (id, workspace_id, kind, name, topic, dm_key, created_by, created_at) VALUES ($1, $2, $3, $4, '', $5, $6, $7)",
			{ch.id, ch.workspace_id, ch.kind, ch.name, ch.dm_key, ch.created_by, fmt.tprintf("%d", now)},
		)
	}

	for pid in ids {
		mk := member_key(ch.id, pid, context.allocator)
		s.members[mk] = Channel_Member{
			workspace_id = strings.clone(workspace_id),
			channel_id   = strings.clone(ch.id),
			actor_id     = strings.clone(pid),
			role         = "member",
			joined_at    = now,
		}
		if s.pg != nil {
			_ = pg_exec_checked(
				s.pg,
				"INSERT INTO channel_members (workspace_id, channel_id, actor_id, role, joined_at) VALUES ($1, $2, $3, 'member', $4) ON CONFLICT DO NOTHING",
				{workspace_id, ch.id, pid, fmt.tprintf("%d", now)},
			)
		}
	}

	evt = append_event_locked(s, workspace_id, ch.id, actor.id, "channel.created", ch)
	return ch, true, evt, ""
}

// Blind-wake push device registration (APNs / FCM).
store_register_push_device :: proc(
	s: ^Store,
	actor: protocol.Actor,
	platform: string,
	device_token: string,
	device_token_id := "",
	blind_wake := true,
) -> (
	pd: protocol.Push_Device,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if platform != "apns" && platform != "fcm" {
		return {}, "platform must be 'apns' or 'fcm'"
	}
	if strings.trim_space(device_token) == "" {
		return {}, "device_token is required"
	}

	// Upsert by (platform, device_token).
	for id, existing in s.push_devices {
		if existing.platform == platform && existing.device_token == device_token {
			updated := existing
			updated.actor_id = strings.clone(actor.id)
			updated.workspace_id = strings.clone(actor.workspace_id)
			updated.device_token_id = strings.clone(device_token_id)
			updated.blind_wake = blind_wake
			s.push_devices[id] = updated
			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"UPDATE push_devices SET workspace_id = $2, actor_id = $3, device_token_id = $4, blind_wake = $5 WHERE id = $1",
					{id, updated.workspace_id, updated.actor_id, pq.opt_str(updated.device_token_id), "true" if blind_wake else "false"},
				)
			}
			return updated, ""
		}
	}

	now := protocol.now_unix()
	pd = protocol.Push_Device{
		id              = protocol.new_id("pd"),
		workspace_id    = strings.clone(actor.workspace_id),
		actor_id        = strings.clone(actor.id),
		device_token_id = strings.clone(device_token_id),
		platform        = strings.clone(platform),
		device_token    = strings.clone(device_token),
		blind_wake      = blind_wake,
		created_at      = now,
	}
	s.push_devices[pd.id] = pd

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO push_devices (id, workspace_id, actor_id, device_token_id, platform, device_token, blind_wake, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7, $8)",
			{
				pd.id,
				pd.workspace_id,
				pd.actor_id,
				pq.opt_str(pd.device_token_id),
				pd.platform,
				pd.device_token,
				"true" if pd.blind_wake else "false",
				fmt.tprintf("%d", now),
			},
		)
	}
	return pd, ""
}

store_delete_push_device :: proc(s: ^Store, actor: protocol.Actor, device_id: string) -> bool {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	pd, ok := s.push_devices[device_id]
	if !ok || pd.actor_id != actor.id {
		return false
	}
	delete_key(&s.push_devices, device_id)
	if s.pg != nil {
		_ = pg_exec_checked(s.pg, "DELETE FROM push_devices WHERE id = $1 AND actor_id = $2", {device_id, actor.id})
	}
	return true
}

store_list_push_devices :: proc(s: ^Store, actor: protocol.Actor, allocator := context.temp_allocator) -> []protocol.Push_Device {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	out := make([dynamic]protocol.Push_Device, allocator)
	for _, pd in s.push_devices {
		if pd.actor_id == actor.id {
			append(&out, pd)
		}
	}
	return out[:]
}

// Collects all registered push devices for actors who can access `channel_id`,
// excluding `exclude_actor_id` (the message author), while honoring DND and
// per-channel notification preferences ("all" | "mentions" | "muted").
store_collect_push_targets :: proc(
	s: ^Store,
	workspace_id: string,
	channel_id: string,
	exclude_actor_id: string,
	message_body := "",
	allocator := context.temp_allocator,
) -> []protocol.Push_Device {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	out := make([dynamic]protocol.Push_Device, 0, 8, allocator)
	ch, ch_ok := s.channels[channel_id]
	if !ch_ok || ch.workspace_id != workspace_id {
		return out[:]
	}
	now := protocol.now_unix()
	for _, pd in s.push_devices {
		if pd.actor_id == exclude_actor_id {
			continue
		}
		act, a_ok := s.actors[pd.actor_id]
		if !a_ok || act.status != "active" || act.workspace_id != workspace_id {
			continue
		}
		if !can_access_channel_locked(s, act, ch) {
			continue
		}
		if act.dnd_until > now {
			continue
		}
		level := channel_notif_level_locked(s, act.id, ch.id)
		if level == "muted" {
			continue
		}
		if level == "mentions" {
			if ch.kind != "dm" && !message_mentions_actor_or_broadcast(message_body, act.handle) {
				continue
			}
		}
		append(&out, pd)
	}
	return out[:]
}

store_sum_user_workspace_storage :: proc(s: ^Store, workspace_id, actor_id: string) -> i64 {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	total: i64 = 0
	for _, att in s.attachments {
		if att.workspace_id == workspace_id && att.uploader_id == actor_id {
			total += att.byte_size
		}
	}
	return total
}

Org_Storage_Entry :: struct {
	external_org_id: string,
	user_subject:    string,
	used_bytes:      i64,
}

// Aggregates total attachment byte_size per (organisation_id, user_subject) across
// all VisiOffice-backed workspaces. Uploads made by AI agents are attributed to
// their owning human actor's user subject.
store_compute_org_storage_usage :: proc(s: ^Store, allocator := context.temp_allocator) -> []Org_Storage_Entry {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	totals := make(map[string]i64, 32, context.temp_allocator)
	keys := make([dynamic]Org_Storage_Entry, 0, 32, allocator)
	index_by_key := make(map[string]int, 32, context.temp_allocator)

	add_or_get :: proc(
		keys: ^[dynamic]Org_Storage_Entry,
		index_by_key: ^map[string]int,
		totals: ^map[string]i64,
		org_id: string,
		subject: string,
		delta: i64,
		allocator: mem.Allocator,
	) {
		if org_id == "" || subject == "" {
			return
		}
		k := fmt.tprintf("%s|%s", org_id, subject)
		if idx, exists := index_by_key[k]; exists {
			totals[k] += delta
			keys[idx].used_bytes = totals[k]
		} else {
			index_by_key[k] = len(keys)
			totals[k] = delta
			append(
				keys,
				Org_Storage_Entry{
					external_org_id = strings.clone(org_id, allocator),
					user_subject    = strings.clone(subject, allocator),
					used_bytes      = delta,
				},
			)
		}
	}

	// Seed active workspace members at 0 bytes so cleared/empty usage is also reported accurately.
	for _, wm in s.workspace_members {
		if wm.revoked_at != 0 {
			continue
		}
		ws, ws_ok := s.workspaces[wm.workspace_id]
		if !ws_ok || ws.external_org_id == "" {
			continue
		}
		u, u_ok := s.users[wm.user_id]
		if !u_ok || u.subject == "" {
			continue
		}
		add_or_get(&keys, &index_by_key, &totals, ws.external_org_id, u.subject, 0, allocator)
	}

	// Sum attachment byte sizes per (external_org_id, user_subject).
	for _, att in s.attachments {
		ws, ws_ok := s.workspaces[att.workspace_id]
		if !ws_ok || ws.external_org_id == "" {
			continue
		}
		actor, a_ok := s.actors[att.uploader_id]
		if !a_ok {
			continue
		}
		uid := actor.user_id
		if uid == "" && actor.owner_actor_id != "" {
			if owner, o_ok := s.actors[actor.owner_actor_id]; o_ok {
				uid = owner.user_id
			}
		}
		if uid == "" {
			continue
		}
		u, u_ok := s.users[uid]
		if !u_ok || u.subject == "" {
			continue
		}
		size := att.byte_size if att.byte_size > 0 else 0
		add_or_get(&keys, &index_by_key, &totals, ws.external_org_id, u.subject, size, allocator)
	}

	return keys[:]
}
