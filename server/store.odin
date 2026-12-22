package server

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:pq"
import "awen:protocol"

Token_Record :: struct {
	id:           string,
	workspace_id: string,
	actor_id:     string,
	token_hash:   string,
	label:        string,
	revoked:      bool,
	created_at:   i64,
}

Channel_Member :: struct {
	workspace_id: string,
	channel_id:   string,
	actor_id:     string,
	role:         string,
	joined_at:    i64,
}

Workspace_Member :: struct {
	workspace_id:     string,
	user_id:          string,
	actor_id:         string,
	role:             string,
	last_verified_at: i64,
	revoked_at:       i64,
}

Device_Token :: struct {
	id:         string,
	user_id:    string,
	token_hash: string,
	platform:   string,
	label:      string,
	sid:        string, // Accounts sign-in (OIDC sid) that minted it; "" for older tokens
	expires_at: i64,
	revoked_at: i64,
	created_at: i64,
}

Native_Auth_Code :: struct {
	code_hash:    string,
	user_id:      string,
	sid:          string,
	redirect_uri: string,
	expires_at:   i64,
	used_at:      i64,
	created_at:   i64,
}

Store :: struct {
	mu:                    sync.Mutex,
	pg:                    ^pq.PGconn,
	next_seq:              i64,
	workspaces:            map[string]protocol.Workspace,
	users:                 map[string]protocol.User,
	user_by_identity:      map[string]string, // "<issuer>|<subject>" -> user_id
	sessions:              map[string]protocol.Browser_Session, // sha256(raw_cookie) -> session
	device_tokens_by_hash: map[string]Device_Token,
	native_auth_codes:     map[string]Native_Auth_Code,
	workspace_members:     map[string]Workspace_Member, // "<workspace_id>:<user_id>" -> member
	actors:                map[string]protocol.Actor,
	tokens_by_hash:        map[string]Token_Record,
	channels:              map[string]protocol.Channel,
	members:               map[string]Channel_Member, // key: "<channel_id>:<actor_id>"
	messages:              map[string]protocol.Message,
	message_order:         [dynamic]string,
	nonce_index:           map[string]string, // key: "<actor_id>:<nonce>" -> message_id
	reactions:             map[string]protocol.Reaction, // key: "<message_id>:<actor_id>:<emoji>"
	pins:                  map[string]protocol.Channel_Pin, // key: "<channel_id>:<message_id>"
	read_cursors:          map[string]protocol.Read_Cursor, // key: "<actor_id>:<channel_id>"
	attachments:           map[string]protocol.Attachment,
	jams:                  map[string]protocol.Jam,
	jam_participants:      map[string]bool, // key: "<jam_id>:<actor_id>"
	jam_transcripts:       [dynamic]protocol.Jam_Transcript,
	push_devices:          map[string]protocol.Push_Device,
	bookmarks:             map[string]Bookmark_Record, // key: "<actor_id>:<message_id>"
	channel_stars:         map[string]i64, // key: "<actor_id>:<channel_id>" -> created_at
	notif_prefs:           map[string]Notif_Pref_Record, // key: "<actor_id>:<channel_id>"
	unfurls:               map[string][dynamic]protocol.Link_Unfurl, // key: message_id
	unfurls_dismissed:     map[string]bool, // key: message_id
	custom_emoji:          map[string]protocol.Custom_Emoji, // key: "<workspace_id>:<shortcode>"
	reminders:             map[string]protocol.Reminder,
	scheduled_messages:    map[string]protocol.Scheduled_Message,
	agent_drafts:          map[string]protocol.Agent_Draft,
	agent_automations:     map[string]protocol.Agent_Automation,
	audit_logs:            [dynamic]protocol.Audit_Log_Entry,
	agent_profiles:        map[string]protocol.Agent_Profile, // key: agent actor_id
	agent_triggers:        map[string]protocol.Agent_Trigger, // key: trigger id
	agent_trigger_order:   [dynamic]string,
	agent_trigger_dedup:   map[string]string, // key: "<agent_actor_id>:<message_id>" -> trigger_id
	trigger_max_hops:      i32,
	agent_suggestions:       map[string]protocol.Agent_Suggestion,
	agent_channel_autonomy:  map[string]protocol.Agent_Channel_Autonomy, // key: "<agent_actor_id>:<channel_id>"
	agent_proactive_posts:   [dynamic]Proactive_Post_Record,
	proactive_batches:       map[string]Proactive_Activity_Batch, // key: "<agent_actor_id>:<channel_id>"
	proactive_noise_budget:   int,
	proactive_debounce_secs:  i64,
	suggestion_ttl_secs:      i64,
	sync_mention_windows:     map[string]Sync_Mention_Window, // key: "<agent_actor_id>:<jam_id>"
	sync_mention_dedupe_secs: i64,
	sync_mention_fold_secs:   i64,
	nightly_summary_configs:  map[string]protocol.Nightly_Summary_Config, // key: workspace_id
	nightly_summary_runs:     [dynamic]protocol.Nightly_Summary_Run,
	events:                   [dynamic]protocol.Event,
}

store_init :: proc(s: ^Store, database_url := "") -> (err_msg: string) {
	s.next_seq = 1
	s.workspaces = make(map[string]protocol.Workspace)
	s.users = make(map[string]protocol.User)
	s.user_by_identity = make(map[string]string)
	s.sessions = make(map[string]protocol.Browser_Session)
	s.device_tokens_by_hash = make(map[string]Device_Token)
	s.native_auth_codes = make(map[string]Native_Auth_Code)
	s.workspace_members = make(map[string]Workspace_Member)
	s.actors = make(map[string]protocol.Actor)
	s.tokens_by_hash = make(map[string]Token_Record)
	s.channels = make(map[string]protocol.Channel)
	s.members = make(map[string]Channel_Member)
	s.messages = make(map[string]protocol.Message)
	s.message_order = make([dynamic]string)
	s.nonce_index = make(map[string]string)
	s.reactions = make(map[string]protocol.Reaction)
	s.pins = make(map[string]protocol.Channel_Pin)
	s.read_cursors = make(map[string]protocol.Read_Cursor)
	s.attachments = make(map[string]protocol.Attachment)
	s.jams = make(map[string]protocol.Jam)
	s.jam_participants = make(map[string]bool)
	s.jam_transcripts = make([dynamic]protocol.Jam_Transcript)
	s.push_devices = make(map[string]protocol.Push_Device)
	s.bookmarks = make(map[string]Bookmark_Record)
	s.channel_stars = make(map[string]i64)
	s.notif_prefs = make(map[string]Notif_Pref_Record)
	s.unfurls = make(map[string][dynamic]protocol.Link_Unfurl)
	s.unfurls_dismissed = make(map[string]bool)
	s.custom_emoji = make(map[string]protocol.Custom_Emoji)
	s.reminders = make(map[string]protocol.Reminder)
	s.scheduled_messages = make(map[string]protocol.Scheduled_Message)
	s.agent_drafts = make(map[string]protocol.Agent_Draft)
	s.agent_automations = make(map[string]protocol.Agent_Automation)
	s.audit_logs = make([dynamic]protocol.Audit_Log_Entry)
	s.agent_profiles = make(map[string]protocol.Agent_Profile)
	s.agent_triggers = make(map[string]protocol.Agent_Trigger)
	s.agent_trigger_order = make([dynamic]string)
	s.agent_trigger_dedup = make(map[string]string)
	s.trigger_max_hops = DEFAULT_TRIGGER_MAX_HOPS
	init_proactive_store(s)
	init_sync_agents_store(s)
	init_nightly_summary_store(s)
	s.events = make([dynamic]protocol.Event)

	if database_url != "" {
		conn, cerr := pq.connect(database_url)
		if cerr != "" {
			return cerr
		}
		s.pg = conn
		if merr := pg_run_migrations(s.pg); merr != "" {
			pq.close(s.pg)
			s.pg = nil
			return fmt.tprintf("migrations failed: %s", merr)
		}
		if herr := store_hydrate_from_pg(s); herr != "" {
			pq.close(s.pg)
			s.pg = nil
			return herr
		}
	}
	return ""
}

store_destroy :: proc(s: ^Store) {
	if s.pg != nil {
		pq.close(s.pg)
		s.pg = nil
	}
	delete(s.workspaces)
	delete(s.users)
	delete(s.user_by_identity)
	delete(s.sessions)
	delete(s.device_tokens_by_hash)
	delete(s.native_auth_codes)
	delete(s.workspace_members)
	delete(s.actors)
	delete(s.tokens_by_hash)
	delete(s.channels)
	delete(s.members)
	delete(s.messages)
	delete(s.message_order)
	delete(s.nonce_index)
	delete(s.reactions)
	delete(s.pins)
	delete(s.read_cursors)
	delete(s.attachments)
	delete(s.jams)
	delete(s.jam_participants)
	delete(s.jam_transcripts)
	delete(s.push_devices)
	delete(s.bookmarks)
	delete(s.channel_stars)
	delete(s.notif_prefs)
	for _, ulist in s.unfurls {
		delete(ulist)
	}
	delete(s.unfurls)
	delete(s.unfurls_dismissed)
	delete(s.custom_emoji)
	delete(s.reminders)
	delete(s.scheduled_messages)
	delete(s.agent_drafts)
	delete(s.agent_automations)
	delete(s.audit_logs)
	destroy_agent_profiles(s)
	delete(s.agent_triggers)
	delete(s.agent_trigger_order)
	delete(s.agent_trigger_dedup)
	destroy_proactive_store(s)
	destroy_sync_agents_store(s)
	destroy_nightly_summary_store(s)
	delete(s.events)
}

@(private)
member_key :: proc(channel_id, actor_id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s:%s", channel_id, actor_id, allocator = allocator)
}

@(private)
append_event_locked :: proc(
	s: ^Store,
	workspace_id: string,
	channel_id: string,
	actor_id: string,
	event_type: string,
	payload: any,
) -> protocol.Event {
	seq := s.next_seq
	s.next_seq += 1
	payload_bytes, _ := json.marshal(payload, allocator = context.temp_allocator)
	evt := protocol.Event{
		seq          = seq,
		id           = protocol.new_id("evt"),
		workspace_id = strings.clone(workspace_id),
		channel_id   = strings.clone(channel_id),
		actor_id     = strings.clone(actor_id),
		type         = strings.clone(event_type),
		payload_json = strings.clone(string(payload_bytes)),
		created_at   = protocol.now_unix(),
	}
	append(&s.events, evt)

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO events (seq, id, workspace_id, channel_id, actor_id, type, payload, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7::jsonb, $8)",
			{
				fmt.tprintf("%d", evt.seq),
				evt.id,
				evt.workspace_id,
				pq.opt_str(evt.channel_id),
				evt.actor_id,
				evt.type,
				evt.payload_json,
				fmt.tprintf("%d", evt.created_at),
			},
		)
	}
	return evt
}

@(private)
revoke_actor_tokens_locked :: proc(s: ^Store, actor_id: string) {
	for h, rec in s.tokens_by_hash {
		if rec.actor_id == actor_id && !rec.revoked {
			updated := rec
			updated.revoked = true
			s.tokens_by_hash[h] = updated
		}
	}
	if s.pg != nil {
		now_str := fmt.tprintf("%d", protocol.now_unix())
		_ = pg_exec_checked(
			s.pg,
			"UPDATE actor_tokens SET revoked_at = $2 WHERE actor_id = $1 AND revoked_at IS NULL",
			{actor_id, now_str},
		)
	}
}

@(private)
issue_token_locked :: proc(s: ^Store, workspace_id, actor_id, label: string) -> string {
	raw := fmt.aprintf("awen_%s", protocol.random_hex(24, context.temp_allocator))
	thash := protocol.hash_token(raw)
	rec := Token_Record{
		id           = protocol.new_id("tok"),
		workspace_id = strings.clone(workspace_id),
		actor_id     = strings.clone(actor_id),
		token_hash   = thash,
		label        = strings.clone(label),
		revoked      = false,
		created_at   = protocol.now_unix(),
	}
	s.tokens_by_hash[thash] = rec

	if s.pg != nil {
		if res, ok := pq.exec_params(
			s.pg,
			"INSERT INTO actor_tokens (id, workspace_id, actor_id, token_hash, label, created_at) VALUES ($1, $2, $3, $4, $5, $6)",
			{rec.id, rec.workspace_id, rec.actor_id, rec.token_hash, rec.label, fmt.tprintf("%d", rec.created_at)},
		); res != nil {
			pq.PQclear(res)
			_ = ok
		}
	}
	return raw
}

Bootstrap_Result :: struct {
	workspace: protocol.Workspace `json:"workspace"`,
	actor:     protocol.Actor     `json:"actor"`,
	channel:   protocol.Channel   `json:"default_channel"`,
	token:     string             `json:"token"`,
}

store_bootstrap :: proc(
	s: ^Store,
	slug: string,
	workspace_name: string,
	handle: string,
	display_name: string,
) -> (
	res: Bootstrap_Result,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if slug == "" || handle == "" {
		return {}, "slug and handle are required"
	}
	for _, w in s.workspaces {
		if w.slug == slug {
			return {}, "workspace slug already exists"
		}
	}

	now := protocol.now_unix()
	ws := protocol.Workspace{
		id         = protocol.new_id("ws"),
		slug       = strings.clone(slug),
		name       = strings.clone(workspace_name if workspace_name != "" else slug),
		created_at = now,
	}
	s.workspaces[ws.id] = ws

	actor := protocol.Actor{
		id           = protocol.new_id("act"),
		workspace_id = strings.clone(ws.id),
		kind         = "human",
		handle       = strings.clone(handle),
		display_name = strings.clone(display_name if display_name != "" else handle),
		avatar_url   = "",
		status       = "active",
		created_at   = now,
	}
	s.actors[actor.id] = actor

	ch := protocol.Channel{
		id           = protocol.new_id("ch"),
		workspace_id = strings.clone(ws.id),
		kind         = "public",
		name         = "general",
		topic        = "Workspace-wide announcements and collaboration",
		created_by   = strings.clone(actor.id),
		created_at   = now,
	}
	s.channels[ch.id] = ch

	mk := member_key(ch.id, actor.id, context.allocator)
	s.members[mk] = Channel_Member{
		workspace_id = strings.clone(ws.id),
		channel_id   = strings.clone(ch.id),
		actor_id     = strings.clone(actor.id),
		role         = "owner",
		joined_at    = now,
	}

	if s.pg != nil {
		if r, _ := pq.exec_params(
			s.pg,
			"INSERT INTO workspaces (id, slug, name, created_at) VALUES ($1, $2, $3, $4)",
			{ws.id, ws.slug, ws.name, fmt.tprintf("%d", ws.created_at)},
		); r != nil {
			pq.PQclear(r)
		}
		if r, _ := pq.exec_params(
			s.pg,
			"INSERT INTO actors (id, workspace_id, kind, handle, display_name, status, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7)",
			{actor.id, actor.workspace_id, actor.kind, actor.handle, actor.display_name, actor.status, fmt.tprintf("%d", actor.created_at)},
		); r != nil {
			pq.PQclear(r)
		}
		if r, _ := pq.exec_params(
			s.pg,
			"INSERT INTO channels (id, workspace_id, kind, name, topic, created_by, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7)",
			{ch.id, ch.workspace_id, ch.kind, ch.name, ch.topic, ch.created_by, fmt.tprintf("%d", ch.created_at)},
		); r != nil {
			pq.PQclear(r)
		}
		if r, _ := pq.exec_params(
			s.pg,
			"INSERT INTO channel_members (workspace_id, channel_id, actor_id, role, joined_at) VALUES ($1, $2, $3, $4, $5)",
			{ws.id, ch.id, actor.id, "owner", fmt.tprintf("%d", now)},
		); r != nil {
			pq.PQclear(r)
		}
	}

	_ = append_event_locked(s, ws.id, ch.id, actor.id, "channel.created", ch)
	token := issue_token_locked(s, ws.id, actor.id, "bootstrap")

	return Bootstrap_Result{workspace = ws, actor = actor, channel = ch, token = token}, ""
}

@(private)
hydrate_actor_locked :: proc(
	s: ^Store,
	a: protocol.Actor,
	allocator := context.temp_allocator,
) -> protocol.Actor {
	res := a
	res.accounts_subject = ""
	if res.kind == "human" && res.user_id != "" {
		if ws, ws_ok := s.workspaces[res.workspace_id]; ws_ok && ws.external_org_id != "" {
			if u, u_ok := s.users[res.user_id]; u_ok && u.issuer != "" && u.subject != "" {
				res.accounts_subject = strings.clone(u.subject, allocator)
			}
		}
	}
	return res
}

store_authenticate :: proc(s: ^Store, raw_token: string) -> (actor: protocol.Actor, ok: bool) {
	if raw_token == "" {
		return {}, false
	}
	thash := protocol.hash_token(raw_token, context.temp_allocator)

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	rec, found := s.tokens_by_hash[thash]
	if !found || rec.revoked {
		return {}, false
	}
	act, aok := s.actors[rec.actor_id]
	if !aok || act.status != "active" {
		return {}, false
	}
	// Cascading owner check: if an agent's human owner was revoked, deny immediately.
	if act.kind == "agent" && act.owner_actor_id != "" {
		owner, ook := s.actors[act.owner_actor_id]
		if !ook || owner.status != "active" {
			return {}, false
		}
	}
	return hydrate_actor_locked(s, act), true
}

Agent_Result :: struct {
	actor:   protocol.Actor         `json:"actor"`,
	token:   string                 `json:"token"`,
	profile: protocol.Agent_Profile `json:"profile"`,
}

store_create_agent :: proc(
	s: ^Store,
	owner: protocol.Actor,
	workspace_id: string,
	handle: string,
	display_name: string,
) -> (
	res: Agent_Result,
	err_msg: string,
) {
	res, _, err_msg = store_create_agent_with_profile(s, owner, workspace_id, handle, display_name)
	return res, err_msg
}

store_revoke_actor :: proc(
	s: ^Store,
	requester: protocol.Actor,
	workspace_id: string,
	target_id: string,
	allocator := context.temp_allocator,
) -> (
	revoked_ids: []string,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if requester.workspace_id != workspace_id || requester.kind != "human" {
		return nil, "forbidden"
	}
	target, ok := s.actors[target_id]
	if !ok || target.workspace_id != workspace_id {
		return nil, "actor not found"
	}
	is_self := target.id == requester.id
	is_own_agent := target.kind == "agent" && target.owner_actor_id == requester.id
	if !is_self && !is_own_agent && !actor_is_workspace_admin_locked(s, requester) {
		return nil, "forbidden: workspace admin or owner required"
	}

	ids := make([dynamic]string, allocator)
	target.status = "revoked"
	s.actors[target_id] = target
	append(&ids, target_id)

	// Cascade revocation from human owner to all owned agents.
	if target.kind == "human" {
		for aid, a in s.actors {
			if a.workspace_id == workspace_id && a.owner_actor_id == target_id && a.status != "revoked" {
				updated := a
				updated.status = "revoked"
				s.actors[aid] = updated
				append(&ids, aid)
			}
		}
	}

	for rid in ids {
		for h, rec in s.tokens_by_hash {
			if rec.actor_id == rid && !rec.revoked {
				updated_rec := rec
				updated_rec.revoked = true
				s.tokens_by_hash[h] = updated_rec
			}
		}
	}

	if s.pg != nil {
		now_str := fmt.tprintf("%d", protocol.now_unix())
		_ = pg_exec_checked(
			s.pg,
			"UPDATE actors SET status = 'revoked' WHERE id = $1 OR owner_actor_id = $1",
			{target_id},
		)
		_ = pg_exec_checked(
			s.pg,
			"UPDATE actor_tokens SET revoked_at = $2 WHERE actor_id IN (SELECT id FROM actors WHERE id = $1 OR owner_actor_id = $1)",
			{target_id, now_str},
		)
	}

	_ = record_audit_log_locked(
		s,
		workspace_id,
		requester.id,
		"actor.revoked",
		target_id,
		fmt.tprintf("Revoked %s @%s (%d actor(s))", target.kind, target.handle, len(ids)),
	)

	return ids[:], ""
}

store_list_actors :: proc(
	s: ^Store,
	workspace_id: string,
	allocator := context.temp_allocator,
) -> []protocol.Actor {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	out := make([dynamic]protocol.Actor, allocator)
	for _, a in s.actors {
		if a.workspace_id == workspace_id {
			append(&out, hydrate_actor_locked(s, a, allocator))
		}
	}
	return out[:]
}

store_get_workspace :: proc(s: ^Store, workspace_id: string) -> (protocol.Workspace, bool) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	w, ok := s.workspaces[workspace_id]
	return w, ok
}

store_latest_seq :: proc(s: ^Store) -> i64 {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	return s.next_seq - 1
}

@(private)
can_access_channel_locked :: proc(s: ^Store, actor: protocol.Actor, ch: protocol.Channel) -> bool {
	if ch.workspace_id != actor.workspace_id {
		return false
	}
	if ch.kind == "public" {
		return true
	}
	mk := member_key(ch.id, actor.id)
	_, is_member := s.members[mk]
	return is_member
}

store_create_channel :: proc(
	s: ^Store,
	actor: protocol.Actor,
	workspace_id: string,
	kind: string,
	name: string,
	topic: string,
) -> (
	ch: protocol.Channel,
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if actor.workspace_id != workspace_id {
		return {}, {}, "forbidden: workspace mismatch"
	}
	if name == "" {
		return {}, {}, "channel name is required"
	}
	ckind := kind if kind != "" else "public"
	if ckind != "public" && ckind != "private" && ckind != "dm" && ckind != "group_dm" {
		return {}, {}, "invalid channel kind"
	}

	now := protocol.now_unix()
	ch = protocol.Channel{
		id           = protocol.new_id("ch"),
		workspace_id = strings.clone(workspace_id),
		kind         = strings.clone(ckind),
		name         = strings.clone(name),
		topic        = strings.clone(topic),
		created_by   = strings.clone(actor.id),
		created_at   = now,
	}
	s.channels[ch.id] = ch

	mk := member_key(ch.id, actor.id, context.allocator)
	s.members[mk] = Channel_Member{
		workspace_id = strings.clone(workspace_id),
		channel_id   = strings.clone(ch.id),
		actor_id     = strings.clone(actor.id),
		role         = "owner",
		joined_at    = now,
	}

	if s.pg != nil {
		if r, _ := pq.exec_params(
			s.pg,
			"INSERT INTO channels (id, workspace_id, kind, name, topic, created_by, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7)",
			{ch.id, ch.workspace_id, ch.kind, ch.name, ch.topic, ch.created_by, fmt.tprintf("%d", now)},
		); r != nil {
			pq.PQclear(r)
		}
		if r, _ := pq.exec_params(
			s.pg,
			"INSERT INTO channel_members (workspace_id, channel_id, actor_id, role, joined_at) VALUES ($1, $2, $3, 'owner', $4)",
			{workspace_id, ch.id, actor.id, fmt.tprintf("%d", now)},
		); r != nil {
			pq.PQclear(r)
		}
	}

	evt = append_event_locked(s, workspace_id, ch.id, actor.id, "channel.created", ch)
	return ch, evt, ""
}

store_update_channel :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	has_name: bool,
	name: string,
	has_topic: bool,
	topic: string,
	has_archived: bool,
	archived: bool,
) -> (
	ch: protocol.Channel,
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	existing, ok := s.channels[channel_id]
	if !ok {
		return {}, {}, "channel not found"
	}
	is_admin := existing.workspace_id == actor.workspace_id && actor_is_workspace_admin_locked(s, actor)
	if !can_access_channel_locked(s, actor, existing) && !(is_admin && has_archived) {
		return {}, {}, "channel not found"
	}
	is_dm := existing.kind == "dm" || existing.kind == "group_dm"
	if has_name {
		if is_dm {
			return {}, {}, "cannot rename a direct message"
		}
		clean_name := strings.trim_space(name)
		if clean_name == "" {
			return {}, {}, "channel name cannot be empty"
		}
		existing.name = strings.clone(clean_name)
	}
	if has_topic {
		existing.topic = strings.clone(strings.trim_space(topic))
	}
	archived_action := ""
	if has_archived {
		if is_dm {
			return {}, {}, "cannot archive a direct message"
		}
		if archived && existing.name == "general" {
			return {}, {}, "cannot archive #general"
		}
		if archived {
			existing.archived_at = protocol.now_unix()
			archived_action = "channel.archived"
		} else {
			existing.archived_at = 0
			archived_action = "channel.unarchived"
		}
	}
	s.channels[channel_id] = existing

	if s.pg != nil {
		arch_param: pq.Param = fmt.tprintf("%d", existing.archived_at) if existing.archived_at != 0 else nil
		if r, _ := pq.exec_params_nullable(
			s.pg,
			"UPDATE channels SET name = $1, topic = $2, archived_at = $3 WHERE id = $4",
			{existing.name, existing.topic, arch_param, existing.id},
		); r != nil {
			pq.PQclear(r)
		}
	}

	if archived_action != "" {
		detail := fmt.tprintf(
			"%s #%s",
			"Archived" if archived_action == "channel.archived" else "Unarchived",
			existing.name,
		)
		_ = record_audit_log_locked(s, existing.workspace_id, actor.id, archived_action, existing.id, detail)
	}

	evt = append_event_locked(s, existing.workspace_id, existing.id, actor.id, "channel.updated", existing)
	return existing, evt, ""
}

store_add_member :: proc(
	s: ^Store,
	requester: protocol.Actor,
	channel_id: string,
	target_actor_id: string,
	role: string,
) -> (
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, requester, ch) {
		return {}, "channel not found"
	}
	target, tok := s.actors[target_actor_id]
	if !tok || target.workspace_id != ch.workspace_id || target.status != "active" {
		return {}, "target actor not found"
	}
	mrole := role if role != "" else "member"
	now := protocol.now_unix()
	mk := member_key(ch.id, target.id, context.allocator)
	s.members[mk] = Channel_Member{
		workspace_id = strings.clone(ch.workspace_id),
		channel_id   = strings.clone(ch.id),
		actor_id     = strings.clone(target.id),
		role         = strings.clone(mrole),
		joined_at    = now,
	}

	if s.pg != nil {
		if r, _ := pq.exec_params(
			s.pg,
			"INSERT INTO channel_members (workspace_id, channel_id, actor_id, role, joined_at) VALUES ($1, $2, $3, $4, $5) ON CONFLICT (channel_id, actor_id) DO UPDATE SET role = EXCLUDED.role",
			{ch.workspace_id, ch.id, target.id, mrole, fmt.tprintf("%d", now)},
		); r != nil {
			pq.PQclear(r)
		}
	}

	Payload :: struct {
		channel_id: string `json:"channel_id"`,
		actor_id:   string `json:"actor_id"`,
		role:       string `json:"role"`,
	}
	evt = append_event_locked(
		s,
		ch.workspace_id,
		ch.id,
		requester.id,
		"member.joined",
		Payload{channel_id = ch.id, actor_id = target.id, role = mrole},
	)
	return evt, ""
}

store_list_channels :: proc(
	s: ^Store,
	actor: protocol.Actor,
	workspace_id: string,
	allocator := context.temp_allocator,
	include_archived := false,
) -> []protocol.Channel {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	out := make([dynamic]protocol.Channel, allocator)
	if actor.workspace_id != workspace_id {
		return out[:]
	}
	is_admin := include_archived && actor_is_workspace_admin_locked(s, actor)
	for _, ch in s.channels {
		if ch.workspace_id != workspace_id {
			continue
		}
		if ch.archived_at != 0 && !include_archived {
			continue
		}
		can_see := can_access_channel_locked(s, actor, ch) || (is_admin && ch.archived_at != 0 && ch.kind != "dm" && ch.kind != "group_dm")
		if can_see {
			enriched := ch
			rc_key := fmt.tprintf("%s:%s", actor.id, ch.id)
			last_read: i64 = 0
			manual_unread := false
			if rc, has_rc := s.read_cursors[rc_key]; has_rc {
				last_read = rc.last_read_seq
				manual_unread = rc.manual_unread
			}
			unread: i32 = 0
			last_seq: i64 = 0
			for mid in s.message_order {
				m := s.messages[mid]
				if m.channel_id != ch.id || m.deleted_at != 0 || m.thread_root_id != "" {
					continue
				}
				if m.seq > last_seq {
					last_seq = m.seq
				}
				if m.seq > last_read && m.author_id != actor.id {
					unread += 1
				}
			}
			if manual_unread && unread == 0 {
				unread = 1
			}
			enriched.unread_count = unread
			enriched.last_message_seq = last_seq
			append(&out, enriched)
		}
	}
	return out[:]
}

@(private)
sanitize_filename :: proc(name: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, len(name), allocator)
	for i := 0; i < len(name); i += 1 {
		c := name[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_' {
			strings.write_byte(&b, c)
		} else {
			strings.write_byte(&b, '_')
		}
	}
	res := strings.to_string(b)
	return res if res != "" else "file"
}

MAX_UPLOAD_BYTES :: DEFAULT_MAX_UPLOAD_BYTES

Upload_Result :: struct {
	attachment:   protocol.Attachment `json:"attachment"`,
	upload_url:   string              `json:"upload_url"`,
	download_url: string              `json:"download_url"`,
}

store_create_upload :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	filename: string,
	mime_type: string,
	byte_size: i64,
	width: i32,
	height: i32,
	s3_cfg: protocol.S3_Config,
	max_upload_bytes: i64 = MAX_UPLOAD_BYTES,
) -> (
	res: Upload_Result,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, actor, ch) {
		return {}, "channel not found"
	}
	if filename == "" {
		return {}, "filename is required"
	}
	if byte_size < 0 {
		return {}, "byte_size must be non-negative"
	}
	limit := max_upload_bytes if max_upload_bytes > 0 else MAX_UPLOAD_BYTES
	if byte_size > limit {
		return {}, "file exceeds maximum upload size"
	}
	if ws, wok := s.workspaces[ch.workspace_id]; wok && ws.storage_limit_bytes > 0 {
		used: i64 = 0
		for _, existing in s.attachments {
			if existing.workspace_id == ch.workspace_id {
				used += existing.byte_size
			}
		}
		if byte_size > ws.storage_limit_bytes - used {
			return {}, "workspace storage quota exceeded"
		}
	}

	now := protocol.now_unix()
	aid := protocol.new_id("att")
	safe := sanitize_filename(filename)
	obj_key := fmt.aprintf("%s/%s/%s_%s", ch.workspace_id, ch.id, aid, safe)
	mime := mime_type if mime_type != "" else "application/octet-stream"

	att := protocol.Attachment{
		id           = aid,
		workspace_id = strings.clone(ch.workspace_id),
		channel_id   = strings.clone(ch.id),
		uploader_id  = strings.clone(actor.id),
		object_key   = obj_key,
		filename     = strings.clone(filename),
		mime_type    = strings.clone(mime),
		byte_size    = byte_size,
		width        = width,
		height       = height,
		created_at   = now,
	}
	s.attachments[att.id] = att

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO attachments (id, workspace_id, channel_id, uploader_id, object_key, filename, mime_type, byte_size, width, height, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)",
			{
				att.id,
				att.workspace_id,
				att.channel_id,
				att.uploader_id,
				att.object_key,
				att.filename,
				att.mime_type,
				fmt.tprintf("%d", att.byte_size),
				fmt.tprintf("%d", att.width),
				fmt.tprintf("%d", att.height),
				fmt.tprintf("%d", now),
			},
		)
	}

	upload_url := protocol.presign_s3_url(s3_cfg, "PUT", att.object_key, 900, allocator = context.temp_allocator)
	download_url := protocol.presign_s3_url(s3_cfg, "GET", att.object_key, 3600, allocator = context.temp_allocator)
	att.download_url = download_url
	return Upload_Result{attachment = att, upload_url = upload_url, download_url = download_url}, ""
}

store_get_attachment :: proc(
	s: ^Store,
	actor: protocol.Actor,
	attachment_id: string,
	s3_cfg: protocol.S3_Config,
) -> (
	att: protocol.Attachment,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	found, ok := s.attachments[attachment_id]
	if !ok {
		return {}, "attachment not found"
	}
	ch, cok := s.channels[found.channel_id]
	if !cok || !can_access_channel_locked(s, actor, ch) {
		return {}, "attachment not found"
	}
	found.download_url = protocol.presign_s3_url(s3_cfg, "GET", found.object_key, 3600, allocator = context.temp_allocator)
	return found, ""
}

@(private)
resolve_message_attachments_locked :: proc(
	s: ^Store,
	message_id: string,
	s3_cfg: protocol.S3_Config,
	allocator := context.temp_allocator,
) -> []protocol.Attachment {
	out := make([dynamic]protocol.Attachment, allocator)
	for _, att in s.attachments {
		if att.message_id == message_id {
			copy_att := att
			copy_att.download_url = protocol.presign_s3_url(s3_cfg, "GET", att.object_key, 3600, allocator = allocator)
			append(&out, copy_att)
		}
	}
	return out[:]
}

@(private)
validate_external_thread :: proc(ext: protocol.External_Thread) -> (clean: protocol.External_Thread, err_msg: string) {
	app := strings.trim_space(ext.app)
	channel := strings.trim_space(ext.channel)
	label := strings.trim_space(ext.label)
	state := strings.trim_space(ext.state)
	url := strings.trim_space(ext.url)

	if app == "" {
		return {}, "external_thread.app is required"
	}
	if channel == "" {
		return {}, "external_thread.channel is required"
	}
	if label == "" {
		return {}, "external_thread.label is required"
	}
	switch state {
	case "waiting", "active", "resolved":
	case:
		return {}, "external_thread.state must be waiting, active, or resolved"
	}
	if url != "" {
		lower := strings.to_lower(url, context.temp_allocator)
		has_http := strings.has_prefix(lower, "http://") && len(url) > 7
		has_https := strings.has_prefix(lower, "https://") && len(url) > 8
		if !has_http && !has_https {
			return {}, "external_thread.url must be an http:// or https:// URL"
		}
		for i := 0; i < len(url); i += 1 {
			c := url[i]
			if c <= 0x20 || c == 0x7f {
				return {}, "external_thread.url contains invalid characters"
			}
		}
	}
	return protocol.External_Thread{
		app     = app,
		channel = channel,
		label   = label,
		state   = state,
		url     = url,
	}, ""
}

@(private)
clone_external_thread :: proc(ext: protocol.External_Thread, allocator := context.allocator) -> protocol.External_Thread {
	return protocol.External_Thread{
		app     = strings.clone(ext.app, allocator),
		channel = strings.clone(ext.channel, allocator),
		label   = strings.clone(ext.label, allocator),
		state   = strings.clone(ext.state, allocator),
		url     = strings.clone(ext.url, allocator),
	}
}

store_post_message :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	body: string,
	thread_root_id: string,
	client_nonce: string,
	attachment_ids: []string = nil,
	s3_cfg := protocol.S3_Config{},
	also_send_to_channel := false,
	explicit_proactive := false,
	external_thread: Maybe(protocol.External_Thread) = nil,
	internal := false,
	via_hosted_runtime := false,
) -> (
	msg: protocol.Message,
	evt: protocol.Event,
	is_duplicate: bool,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, actor, ch) {
		return {}, {}, false, "channel not found"
	}
	if strings.trim_space(body) == "" && len(attachment_ids) == 0 {
		return {}, {}, false, "message body or attachments required"
	}

	if client_nonce != "" {
		nk := fmt.tprintf("%s:%s", actor.id, client_nonce)
		if existing_id, dup := s.nonce_index[nk]; dup {
			if existing_msg, mok := s.messages[existing_id]; mok {
				existing_msg.attachments = resolve_message_attachments_locked(s, existing_msg.id, s3_cfg)
				return existing_msg, {}, true, ""
			}
		}
	}

	clean_ext: Maybe(protocol.External_Thread) = nil
	if raw_ext, has_ext := external_thread.?; has_ext {
		if !actor_can_manage_external_thread_locked(s, actor, via_hosted_runtime) {
			return {}, {}, false, "forbidden: only bridge agents can attach external_thread"
		}
		if thread_root_id != "" {
			return {}, {}, false, "external_thread is only allowed on root messages"
		}
		validated, verr := validate_external_thread(raw_ext)
		if verr != "" {
			return {}, {}, false, verr
		}
		clean_ext = clone_external_thread(validated, context.allocator)
	}

	if internal {
		if thread_root_id == "" {
			return {}, {}, false, "internal notes are only allowed on external thread replies"
		}
		if also_send_to_channel {
			return {}, {}, false, "internal notes cannot set also_send_to_channel"
		}
	}

	now := protocol.now_unix()
	is_proactive, pro_err := check_proactive_post_allowed_locked(s, actor, ch.id, explicit_proactive, now)
	if pro_err != "" {
		return {}, {}, false, pro_err
	}

	broadcast := also_send_to_channel && thread_root_id != ""
	if thread_root_id != "" {
		root, rok := s.messages[thread_root_id]
		if !rok || root.channel_id != channel_id || root.deleted_at != 0 {
			return {}, {}, false, "thread_root_id not found in channel"
		}
		if internal {
			if _, is_ext := root.external_thread.?; !is_ext {
				return {}, {}, false, "internal notes are only allowed on external threads"
			}
		}
		root.reply_count += 1
		root.last_reply_at = now
		s.messages[thread_root_id] = root
	}

	msg = protocol.Message{
		id                   = protocol.new_id("msg"),
		seq                  = s.next_seq,
		workspace_id         = strings.clone(ch.workspace_id),
		channel_id           = strings.clone(ch.id),
		thread_root_id       = strings.clone(thread_root_id),
		also_send_to_channel = broadcast,
		author_id            = strings.clone(actor.id),
		body                 = strings.clone(body),
		client_nonce         = strings.clone(client_nonce),
		reply_count          = 0,
		created_at           = now,
		proactive            = is_proactive,
		external_thread      = clean_ext,
		internal             = internal,
	}
	s.messages[msg.id] = msg
	append(&s.message_order, msg.id)

	if client_nonce != "" {
		nk_owned := fmt.aprintf("%s:%s", actor.id, client_nonce)
		s.nonce_index[nk_owned] = msg.id
	}

	if s.pg != nil {
		ext_param: pq.Param = nil
		if ext_val, has_ext := msg.external_thread.?; has_ext {
			if eb, eerr := json.marshal(ext_val, allocator = context.temp_allocator); eerr == nil {
				ext_param = string(eb)
			}
		}
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO messages (id, seq, workspace_id, channel_id, thread_root_id, also_send_to_channel, author_id, body, client_nonce, created_at, external_thread_json, internal) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11::jsonb, $12)",
			{
				msg.id,
				fmt.tprintf("%d", msg.seq),
				msg.workspace_id,
				msg.channel_id,
				pq.opt_str(msg.thread_root_id),
				"true" if broadcast else "false",
				msg.author_id,
				msg.body,
				pq.opt_str(msg.client_nonce),
				fmt.tprintf("%d", now),
				ext_param,
				"true" if msg.internal else "false",
			},
		)
		if thread_root_id != "" {
			_ = pg_exec_checked(
				s.pg,
				"UPDATE messages SET reply_count = reply_count + 1, last_reply_at = $2 WHERE id = $1",
				{thread_root_id, fmt.tprintf("%d", now)},
			)
		}
	}

	// Link attached files to this message.
	for aid in attachment_ids {
		if att, aok := s.attachments[aid]; aok && att.channel_id == ch.id && att.workspace_id == ch.workspace_id {
			att.message_id = strings.clone(msg.id)
			s.attachments[aid] = att
			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"UPDATE attachments SET message_id = $1 WHERE id = $2",
					{msg.id, aid},
				)
			}
		}
	}
	if len(attachment_ids) > 0 {
		msg.attachments = resolve_message_attachments_locked(s, msg.id, s3_cfg)
	}

	if is_proactive {
		record_proactive_post_locked(s, actor, msg.channel_id, msg.thread_root_id, "message", msg.id, now)
	}

	evt = append_event_locked(s, ch.workspace_id, ch.id, actor.id, "message.created", msg)
	evaluate_message_triggers_locked(s, msg, evt.seq)
	return msg, evt, false, ""
}

@(private)
resolve_message_reactions_locked :: proc(
	s: ^Store,
	message_id: string,
	allocator := context.temp_allocator,
) -> []protocol.Reaction {
	out := make([dynamic]protocol.Reaction, allocator)
	for _, rx in s.reactions {
		if rx.message_id == message_id {
			append(&out, rx)
		}
	}
	return out[:]
}

@(private)
resolve_thread_participants_locked :: proc(
	s: ^Store,
	root_id: string,
	max_count := 4,
	allocator := context.temp_allocator,
) -> []string {
	out := make([dynamic]string, allocator)
	for i := len(s.message_order) - 1; i >= 0 && len(out) < max_count; i -= 1 {
		r := s.messages[s.message_order[i]]
		if r.thread_root_id != root_id || r.deleted_at != 0 {
			continue
		}
		dup := false
		for existing in out {
			if existing == r.author_id {
				dup = true
				break
			}
		}
		if !dup {
			append(&out, r.author_id)
		}
	}
	slice.reverse(out[:])
	return out[:]
}

@(private)
hydrate_message_locked :: proc(
	s: ^Store,
	m: protocol.Message,
	s3_cfg: protocol.S3_Config,
	allocator := context.temp_allocator,
) -> protocol.Message {
	res := m
	res.attachments = resolve_message_attachments_locked(s, res.id, s3_cfg, allocator)
	res.reactions = resolve_message_reactions_locked(s, res.id, allocator)
	res.unfurls = resolve_message_unfurls_locked(s, res.id, allocator)
	if res.reply_count > 0 {
		res.thread_participant_ids = resolve_thread_participants_locked(s, res.id, 4, allocator)
	}
	return res
}

store_list_messages :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	thread_root_id: string,
	before_seq: i64,
	limit: int,
	s3_cfg := protocol.S3_Config{},
	allocator := context.temp_allocator,
	around_seq: i64 = 0,
) -> (
	msgs: []protocol.Message,
	has_more: bool,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, actor, ch) {
		return nil, false, "channel not found"
	}

	max_items := limit if (limit > 0 && limit <= 200) else 50
	out := make([dynamic]protocol.Message, allocator)

	if around_seq > 0 && thread_root_id == "" {
		matching := make([dynamic]string, context.temp_allocator)
		le_count := 0
		for mid in s.message_order {
			m := s.messages[mid]
			if m.channel_id != channel_id || m.deleted_at != 0 {
				continue
			}
			if m.thread_root_id != "" && !m.also_send_to_channel {
				continue
			}
			append(&matching, mid)
			if m.seq <= around_seq {
				le_count += 1
			}
		}

		total := len(matching)
		if total == 0 {
			return out[:], false, ""
		}

		after_avail := total - le_count
		want_after := max_items / 2
		want_before := max_items - want_after

		take_before := min(le_count, want_before)
		take_after := min(after_avail, want_after)
		rem := max_items - (take_before + take_after)
		if rem > 0 {
			extra_before := min(le_count - take_before, rem)
			take_before += extra_before
			rem -= extra_before
		}
		if rem > 0 {
			extra_after := min(after_avail - take_after, rem)
			take_after += extra_after
		}

		start_idx := le_count - take_before
		end_idx := le_count + take_after
		for idx := start_idx; idx < end_idx; idx += 1 {
			m := s.messages[matching[idx]]
			append(&out, hydrate_message_locked(s, m, s3_cfg, allocator))
		}
		return out[:], start_idx > 0, ""
	}

	for i := len(s.message_order) - 1; i >= 0; i -= 1 {
		m := s.messages[s.message_order[i]]
		if m.channel_id != channel_id || m.deleted_at != 0 {
			continue
		}
		if thread_root_id != "" {
			if m.thread_root_id != thread_root_id {
				continue
			}
		} else {
			if m.thread_root_id != "" && !m.also_send_to_channel {
				continue
			}
		}
		if before_seq > 0 && m.seq >= before_seq {
			continue
		}
		if len(out) >= max_items {
			has_more = true
			break
		}
		append(&out, hydrate_message_locked(s, m, s3_cfg, allocator))
	}
	slice.reverse(out[:])
	return out[:], has_more, ""
}

// Lists threads across a workspace that the actor started or replied to, sorted by most recent activity.
store_list_threads :: proc(
	s: ^Store,
	actor: protocol.Actor,
	workspace_id: string,
	limit := 30,
	s3_cfg := protocol.S3_Config{},
	allocator := context.temp_allocator,
) -> []protocol.Thread_Summary {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if actor.workspace_id != workspace_id {
		return nil
	}

	// Collect replies grouped by thread_root_id for accessible channels in this workspace.
	replies_by_root := make(map[string][dynamic]protocol.Message, allocator = allocator)
	participated := make(map[string]bool, allocator = allocator)

	for mid in s.message_order {
		m := s.messages[mid]
		if m.workspace_id != workspace_id || m.deleted_at != 0 || m.thread_root_id == "" {
			continue
		}
		ch, cok := s.channels[m.channel_id]
		if !cok || ch.archived_at != 0 || !can_access_channel_locked(s, actor, ch) {
			continue
		}
		if m.author_id == actor.id {
			participated[m.thread_root_id] = true
		}
		list, exists := replies_by_root[m.thread_root_id]
		if !exists {
			list = make([dynamic]protocol.Message, allocator)
		}
		append(&list, m)
		replies_by_root[m.thread_root_id] = list
	}

	out := make([dynamic]protocol.Thread_Summary, allocator)
	for root_id, rlist in replies_by_root {
		root, rok := s.messages[root_id]
		if !rok || root.deleted_at != 0 || len(rlist) == 0 {
			continue
		}
		if root.author_id != actor.id && !participated[root_id] {
			continue
		}
		ch, cok := s.channels[root.channel_id]
		if !cok || ch.archived_at != 0 || !can_access_channel_locked(s, actor, ch) {
			continue
		}

		root.attachments = resolve_message_attachments_locked(s, root.id, s3_cfg, allocator)
		root.reactions = resolve_message_reactions_locked(s, root.id, allocator)
		root.unfurls = resolve_message_unfurls_locked(s, root.id, allocator)
		root.thread_participant_ids = resolve_thread_participants_locked(s, root.id, 4, allocator)
		if root.last_reply_at == 0 {
			root.last_reply_at = rlist[len(rlist) - 1].created_at
		}

		// Hydrate up to the last 3 replies for inline preview.
		start_idx := len(rlist) - 3 if len(rlist) > 3 else 0
		recent := make([dynamic]protocol.Message, allocator)
		for idx := start_idx; idx < len(rlist); idx += 1 {
			rm := rlist[idx]
			rm.attachments = resolve_message_attachments_locked(s, rm.id, s3_cfg, allocator)
			rm.reactions = resolve_message_reactions_locked(s, rm.id, allocator)
			rm.unfurls = resolve_message_unfurls_locked(s, rm.id, allocator)
			append(&recent, rm)
		}

		last_reply := rlist[len(rlist) - 1]
		ck := fmt.tprintf("%s:%s", actor.id, ch.id)
		last_read := s.read_cursors[ck].last_read_seq if ck in s.read_cursors else 0
		is_unread := last_reply.author_id != actor.id && last_reply.seq > last_read

		append(
			&out,
			protocol.Thread_Summary{
				root           = root,
				channel_id     = ch.id,
				channel_name   = ch.name,
				channel_kind   = ch.kind,
				recent_replies = recent[:],
				unread         = is_unread,
			},
		)
	}

	slice.sort_by(out[:], proc(a, b: protocol.Thread_Summary) -> bool {
		ta := a.root.last_reply_at if a.root.last_reply_at > 0 else a.root.created_at
		tb := b.root.last_reply_at if b.root.last_reply_at > 0 else b.root.created_at
		return ta > tb
	})

	max_items := limit if (limit > 0 && limit <= 100) else 30
	if len(out) > max_items {
		return out[:max_items]
	}
	return out[:]
}

store_edit_message :: proc(
	s: ^Store,
	actor: protocol.Actor,
	message_id: string,
	new_body: string,
	has_body := true,
	has_external_thread := false,
	external_thread := protocol.External_Thread{},
	s3_cfg := protocol.S3_Config{},
	via_hosted_runtime := false,
	allocator := context.temp_allocator,
) -> (
	msg: protocol.Message,
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if !has_body && !has_external_thread {
		return {}, {}, "body or external_thread is required"
	}

	m, ok := s.messages[message_id]
	if !ok || m.workspace_id != actor.workspace_id || m.deleted_at != 0 {
		return {}, {}, "message not found"
	}
	if m.author_id != actor.id {
		return {}, {}, "forbidden: only author can edit message"
	}

	validated_ext: protocol.External_Thread
	if has_external_thread {
		if !actor_can_manage_external_thread_locked(s, actor, via_hosted_runtime) {
			return {}, {}, "forbidden: only bridge agents can update external_thread"
		}
		if m.thread_root_id != "" {
			return {}, {}, "external_thread is only allowed on root messages"
		}
		verr: string
		validated_ext, verr = validate_external_thread(external_thread)
		if verr != "" {
			return {}, {}, verr
		}
	}

	if has_body {
		if strings.trim_space(new_body) == "" {
			return {}, {}, "body is required"
		}
		if new_body != m.body {
			m.body = strings.clone(new_body)
			m.edited_at = protocol.now_unix()
		}
	}

	if has_external_thread {
		m.external_thread = clone_external_thread(validated_ext, context.allocator)
	}

	s.messages[message_id] = m

	if s.pg != nil {
		edited_param: pq.Param = fmt.tprintf("%d", m.edited_at) if m.edited_at != 0 else nil
		ext_param: pq.Param = nil
		if ext_val, has_ext := m.external_thread.?; has_ext {
			if eb, eerr := json.marshal(ext_val, allocator = context.temp_allocator); eerr == nil {
				ext_param = string(eb)
			}
		}
		_ = pg_exec_checked(
			s.pg,
			"UPDATE messages SET body = $2, edited_at = $3, external_thread_json = $4::jsonb WHERE id = $1",
			{m.id, m.body, edited_param, ext_param},
		)
	}

	hydrated := hydrate_message_locked(s, m, s3_cfg, allocator)
	evt = append_event_locked(s, m.workspace_id, m.channel_id, actor.id, "message.updated", hydrated)
	return hydrated, evt, ""
}

store_delete_message :: proc(
	s: ^Store,
	actor: protocol.Actor,
	message_id: string,
) -> (
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	m, ok := s.messages[message_id]
	if !ok || m.workspace_id != actor.workspace_id || m.deleted_at != 0 {
		return {}, "message not found"
	}
	is_author := m.author_id == actor.id
	is_moderated := !is_author && actor_is_workspace_admin_locked(s, actor)
	if !is_author && !is_moderated {
		return {}, "forbidden: only author or workspace admin can delete message"
	}
	m.deleted_at = protocol.now_unix()
	s.messages[message_id] = m
	if m.thread_root_id != "" {
		if root, rok := s.messages[m.thread_root_id]; rok && root.reply_count > 0 {
			root.reply_count -= 1
			s.messages[m.thread_root_id] = root
		}
	}

	if s.pg != nil {
		if r, _ := pq.exec_params(
			s.pg,
			"UPDATE messages SET deleted_at = $2 WHERE id = $1",
			{m.id, fmt.tprintf("%d", m.deleted_at)},
		); r != nil {
			pq.PQclear(r)
		}
		if m.thread_root_id != "" {
			if r, _ := pq.exec_params(
				s.pg,
				"UPDATE messages SET reply_count = GREATEST(reply_count - 1, 0) WHERE id = $1",
				{m.thread_root_id},
			); r != nil {
				pq.PQclear(r)
			}
		}
	}

	if is_moderated {
		author_label := m.author_id
		if author, aok := s.actors[m.author_id]; aok {
			author_label = fmt.tprintf("@%s", author.handle)
		}
		ch_label := m.channel_id
		if ch, cok := s.channels[m.channel_id]; cok {
			ch_label = fmt.tprintf("#%s", ch.name)
		}
		_ = record_audit_log_locked(
			s,
			m.workspace_id,
			actor.id,
			"message.moderated_delete",
			m.id,
			fmt.tprintf("Deleted message by %s in %s", author_label, ch_label),
		)
	}

	Payload :: struct {
		message_id:     string `json:"message_id"`,
		channel_id:     string `json:"channel_id"`,
		thread_root_id: string `json:"thread_root_id,omitempty"`,
	}
	evt = append_event_locked(
		s,
		m.workspace_id,
		m.channel_id,
		actor.id,
		"message.deleted",
		Payload{message_id = m.id, channel_id = m.channel_id, thread_root_id = m.thread_root_id},
	)
	return evt, ""
}

store_add_reaction :: proc(
	s: ^Store,
	actor: protocol.Actor,
	message_id: string,
	emoji: string,
) -> (
	rx: protocol.Reaction,
	evt: protocol.Event,
	already: bool,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	m, ok := s.messages[message_id]
	if !ok || m.deleted_at != 0 {
		return {}, {}, false, "message not found"
	}
	ch, cok := s.channels[m.channel_id]
	if !cok || !can_access_channel_locked(s, actor, ch) {
		return {}, {}, false, "message not found"
	}
	if emoji == "" {
		return {}, {}, false, "emoji is required"
	}

	rk_lookup := fmt.tprintf("%s:%s:%s", m.id, actor.id, emoji)
	if existing, exists := s.reactions[rk_lookup]; exists {
		return existing, {}, true, ""
	}

	rk := fmt.aprintf("%s:%s:%s", m.id, actor.id, emoji)
	rx = protocol.Reaction{
		message_id = strings.clone(m.id),
		actor_id   = strings.clone(actor.id),
		emoji      = strings.clone(emoji),
		created_at = protocol.now_unix(),
	}
	s.reactions[rk] = rx

	if s.pg != nil {
		if r, _ := pq.exec_params(
			s.pg,
			"INSERT INTO reactions (workspace_id, channel_id, message_id, actor_id, emoji, created_at) VALUES ($1, $2, $3, $4, $5, $6) ON CONFLICT DO NOTHING",
			{m.workspace_id, m.channel_id, m.id, actor.id, emoji, fmt.tprintf("%d", rx.created_at)},
		); r != nil {
			pq.PQclear(r)
		}
	}

	evt = append_event_locked(s, m.workspace_id, m.channel_id, actor.id, "reaction.added", rx)
	evaluate_reaction_trigger_locked(s, m, actor, rx.emoji, "added", evt.seq, rx.created_at)
	return rx, evt, false, ""
}

store_remove_reaction :: proc(
	s: ^Store,
	actor: protocol.Actor,
	message_id: string,
	emoji: string,
) -> (
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	m, ok := s.messages[message_id]
	if !ok || m.deleted_at != 0 {
		return {}, "message not found"
	}
	ch, cok := s.channels[m.channel_id]
	if !cok || !can_access_channel_locked(s, actor, ch) {
		return {}, "message not found"
	}

	rk := fmt.tprintf("%s:%s:%s", m.id, actor.id, emoji)
	rx, exists := s.reactions[rk]
	if !exists {
		return {}, "reaction not found"
	}
	delete_key(&s.reactions, rk)

	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"DELETE FROM reactions WHERE message_id = $1 AND actor_id = $2 AND emoji = $3",
			{m.id, actor.id, emoji},
		)
	}

	evt = append_event_locked(s, m.workspace_id, m.channel_id, actor.id, "reaction.removed", rx)
	evaluate_reaction_trigger_locked(s, m, actor, rx.emoji, "removed", evt.seq, evt.created_at)
	return evt, ""
}

store_update_read_cursor :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	last_read_seq: i64,
	manual_unread: bool,
) -> (
	rc: protocol.Read_Cursor,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, actor, ch) {
		return {}, "channel not found"
	}
	key := fmt.aprintf("%s:%s", actor.id, channel_id)
	rc = protocol.Read_Cursor{
		actor_id      = strings.clone(actor.id),
		channel_id    = strings.clone(channel_id),
		last_read_seq = last_read_seq,
		manual_unread = manual_unread,
		updated_at    = protocol.now_unix(),
	}
	s.read_cursors[key] = rc

	if s.pg != nil {
		if r, _ := pq.exec_params(
			s.pg,
			"INSERT INTO read_cursors (workspace_id, actor_id, channel_id, last_read_seq, manual_unread, updated_at) VALUES ($1, $2, $3, $4, $5, $6) ON CONFLICT (actor_id, channel_id) DO UPDATE SET last_read_seq = EXCLUDED.last_read_seq, manual_unread = EXCLUDED.manual_unread, updated_at = EXCLUDED.updated_at",
			{
				ch.workspace_id,
				actor.id,
				channel_id,
				fmt.tprintf("%d", last_read_seq),
				"true" if manual_unread else "false",
				fmt.tprintf("%d", rc.updated_at),
			},
		); r != nil {
			pq.PQclear(r)
		}
	}
	return rc, ""
}

store_search :: proc(
	s: ^Store,
	actor: protocol.Actor,
	workspace_id: string,
	query: string,
	channel_filter: string,
	allocator := context.temp_allocator,
) -> []protocol.Search_Hit {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	hits := make([dynamic]protocol.Search_Hit, allocator)
	if actor.workspace_id != workspace_id {
		return hits[:]
	}

	parsed := parse_search_query(query, context.temp_allocator)
	if search_query_is_empty(parsed) {
		return hits[:]
	}

	if s.pg != nil {
		if pg_hits, pg_ok := pg_search_filtered_locked(
			s.pg,
			actor,
			workspace_id,
			parsed,
			channel_filter,
			allocator,
		); pg_ok {
			return pg_hits
		}
	}

	lower_text := strings.to_lower(parsed.text, context.temp_allocator)
	msgs_with_files: map[string]bool
	if parsed.has_file {
		msgs_with_files = collect_messages_with_attachments_locked(s, workspace_id, context.temp_allocator)
	}

	// Search messages.
	for i := len(s.message_order) - 1; i >= 0 && len(hits) < 50; i -= 1 {
		m := s.messages[s.message_order[i]]
		if m.workspace_id != workspace_id || m.deleted_at != 0 {
			continue
		}
		if channel_filter != "" && m.channel_id != channel_filter {
			continue
		}
		ch, cok := s.channels[m.channel_id]
		if !cok || !can_access_channel_locked(s, actor, ch) {
			continue
		}
		if search_message_matches_locked(s, parsed, lower_text, m, ch, msgs_with_files) {
			append(
				&hits,
				protocol.Search_Hit{
					source     = "message",
					id         = m.id,
					channel_id = m.channel_id,
					actor_id   = m.author_id,
					snippet    = m.body,
					created_at = m.created_at,
				},
			)
		}
	}

	// Search live Jam transcripts alongside chat messages!
	if !parsed.has_file && !parsed.has_link {
		for i := len(s.jam_transcripts) - 1; i >= 0 && len(hits) < 100; i -= 1 {
			tr := s.jam_transcripts[i]
			if tr.workspace_id != workspace_id {
				continue
			}
			if channel_filter != "" && tr.channel_id != channel_filter {
				continue
			}
			ch, cok := s.channels[tr.channel_id]
			if !cok || !can_access_channel_locked(s, actor, ch) {
				continue
			}
			if search_transcript_matches_locked(s, parsed, lower_text, tr, ch) {
				append(
					&hits,
					protocol.Search_Hit{
						source     = "jam_transcript",
						id         = tr.id,
						channel_id = tr.channel_id,
						actor_id   = tr.speaker_actor_id,
						label      = tr.speaker_label,
						snippet    = tr.text,
						created_at = tr.created_at,
					},
				)
			}
		}
	}

	return hits[:]
}

store_list_events :: proc(
	s: ^Store,
	actor: protocol.Actor,
	workspace_id: string,
	after_seq: i64,
	limit: int,
	allocator := context.temp_allocator,
) -> []protocol.Event {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	out := make([dynamic]protocol.Event, allocator)
	if actor.workspace_id != workspace_id {
		return out[:]
	}
	max_items := limit if (limit > 0 && limit <= 500) else 200

	for evt in s.events {
		if evt.workspace_id != workspace_id || evt.seq <= after_seq {
			continue
		}
		if (evt.type == "reminder.triggered" || evt.type == "agent.automation_due") && evt.actor_id != actor.id {
			continue
		}
		if evt.channel_id != "" {
			ch, cok := s.channels[evt.channel_id]
			if !cok || !can_access_channel_locked(s, actor, ch) {
				continue
			}
		}
		append(&out, evt)
		if len(out) >= max_items {
			break
		}
	}
	return out[:]
}

store_get_active_jam :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
) -> (
	jam: protocol.Jam,
	found: bool,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || ch.workspace_id != actor.workspace_id {
		return {}, false, "channel not found"
	}
	// Channel membership is the permission boundary for agents (#51).
	if actor.kind == "agent" {
		if _, is_member := s.members[member_key(ch.id, actor.id)]; !is_member {
			return {}, false, "forbidden: agent is not a member of channel"
		}
	} else if !can_access_channel_locked(s, actor, ch) {
		return {}, false, "channel not found"
	}
	for _, existing in s.jams {
		if existing.channel_id == channel_id && existing.status == "active" {
			return hydrate_jam_locked(s, existing), true, ""
		}
	}
	return {}, false, ""
}

store_start_or_join_jam :: proc(
	s: ^Store,
	actor: protocol.Actor,
	channel_id: string,
	title: string,
) -> (
	jam: protocol.Jam,
	created: bool,
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	ch, ok := s.channels[channel_id]
	if !ok || !can_access_channel_locked(s, actor, ch) {
		return {}, false, {}, "channel not found"
	}

	for _, existing in s.jams {
		if existing.channel_id == channel_id && existing.status == "active" {
			record_jam_participant_locked(s, existing.id, actor.id)
			return hydrate_jam_locked(s, existing), false, {}, ""
		}
	}

	now := protocol.now_unix()
	jid := protocol.new_id("jam")
	jam = protocol.Jam{
		id           = jid,
		workspace_id = strings.clone(ch.workspace_id),
		channel_id   = strings.clone(ch.id),
		livekit_room = fmt.aprintf("awen_%s_%s", ch.id, jid),
		title        = strings.clone(title if title != "" else ch.name),
		status       = "active",
		started_by   = strings.clone(actor.id),
		started_at   = now,
	}
	s.jams[jam.id] = jam
	record_jam_participant_locked(s, jam.id, actor.id)

	if s.pg != nil {
		if r, _ := pq.exec_params(
			s.pg,
			"INSERT INTO jams (id, workspace_id, channel_id, livekit_room, title, status, started_by, started_at) VALUES ($1, $2, $3, $4, $5, 'active', $6, $7)",
			{jam.id, jam.workspace_id, jam.channel_id, jam.livekit_room, jam.title, jam.started_by, fmt.tprintf("%d", now)},
		); r != nil {
			pq.PQclear(r)
		}
	}

	hydrated := hydrate_jam_locked(s, jam)
	evt = append_event_locked(s, ch.workspace_id, ch.id, actor.id, "jam.started", hydrated)
	return hydrated, true, evt, ""
}

store_end_jam_by_room :: proc(s: ^Store, livekit_room: string) -> (jam: protocol.Jam, evt: protocol.Event, found: bool) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	for jid, j in s.jams {
		if j.livekit_room == livekit_room && j.status == "active" {
			updated := j
			updated.status = "ended"
			updated.ended_at = protocol.now_unix()
			updated.transcribing = false
			s.jams[jid] = updated
			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"UPDATE jams SET status = 'ended', ended_at = $2 WHERE id = $1",
					{updated.id, fmt.tprintf("%d", updated.ended_at)},
				)
			}
			hydrated := hydrate_jam_locked(s, updated)
			evt = append_event_locked(s, updated.workspace_id, updated.channel_id, updated.started_by, "jam.ended", hydrated)
			prune_sync_mention_windows_for_jam_locked(s, updated.id)
			evaluate_sync_ended_triggers_locked(s, updated, evt.seq)
			return hydrated, evt, true
		}
	}
	return {}, {}, false
}

store_find_active_jam_by_room :: proc(s: ^Store, livekit_room: string) -> (jam: protocol.Jam, found: bool) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	for _, j in s.jams {
		if j.livekit_room == livekit_room && j.status == "active" {
			return hydrate_jam_locked(s, j), true
		}
	}
	return {}, false
}

store_end_jam :: proc(
	s: ^Store,
	actor: protocol.Actor,
	jam_id: string,
) -> (
	jam: protocol.Jam,
	evt: protocol.Event,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	j, ok := s.jams[jam_id]
	if !ok {
		return {}, {}, "jam not found"
	}
	ch, cok := s.channels[j.channel_id]
	if !cok || !can_access_channel_locked(s, actor, ch) {
		return {}, {}, "jam not found"
	}
	was_active := j.status == "active"
	j.status = "ended"
	if j.ended_at == 0 {
		j.ended_at = protocol.now_unix()
	}
	j.transcribing = false
	s.jams[jam_id] = j

	if s.pg != nil {
		if r, _ := pq.exec_params(
			s.pg,
			"UPDATE jams SET status = 'ended', ended_at = $2 WHERE id = $1",
			{j.id, fmt.tprintf("%d", j.ended_at)},
		); r != nil {
			pq.PQclear(r)
		}
	}

	hydrated := hydrate_jam_locked(s, j)
	evt = append_event_locked(s, j.workspace_id, j.channel_id, actor.id, "jam.ended", hydrated)
	prune_sync_mention_windows_for_jam_locked(s, j.id)
	if was_active {
		evaluate_sync_ended_triggers_locked(s, j, evt.seq)
	}
	return hydrated, evt, ""
}

store_list_jam_transcripts :: proc(
	s: ^Store,
	actor: protocol.Actor,
	jam_id: string,
	allocator := context.temp_allocator,
) -> (
	items: []protocol.Jam_Transcript,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	j, ok := s.jams[jam_id]
	if !ok {
		return nil, "jam not found"
	}
	ch, cok := s.channels[j.channel_id]
	if !cok || ch.workspace_id != actor.workspace_id {
		return nil, "jam not found"
	}
	// Channel membership is the permission boundary for agents (#51).
	if actor.kind == "agent" {
		if _, is_member := s.members[member_key(ch.id, actor.id)]; !is_member {
			return nil, "forbidden: agent is not a member of channel"
		}
	} else if !can_access_channel_locked(s, actor, ch) {
		return nil, "jam not found"
	}

	out := make([dynamic]protocol.Jam_Transcript, allocator)
	for tr in s.jam_transcripts {
		if tr.jam_id == jam_id {
			append(&out, tr)
		}
	}
	return out[:], ""
}
