package server

import "core:encoding/json"
import "core:fmt"
import "core:strings"

import "awen:pq"
import "awen:protocol"

INITIAL_MIGRATION_SQL :: #load("../schema/migrations/0001_initial.sql", string)
MIGRATION_0002_SQL :: #load("../schema/migrations/0002_auth_orgs_dms.sql", string)
MIGRATION_0003_SQL :: #load("../schema/migrations/0003_threads_broadcast.sql", string)
MIGRATION_0004_SQL :: #load("../schema/migrations/0004_presence_status.sql", string)
MIGRATION_0005_SQL :: #load("../schema/migrations/0005_channel_pins.sql", string)
MIGRATION_0006_SQL :: #load("../schema/migrations/0006_bookmarks.sql", string)
MIGRATION_0007_SQL :: #load("../schema/migrations/0007_link_unfurls.sql", string)
MIGRATION_0008_SQL :: #load("../schema/migrations/0008_custom_emoji.sql", string)
MIGRATION_0009_SQL :: #load("../schema/migrations/0009_notification_prefs.sql", string)
MIGRATION_0010_SQL :: #load("../schema/migrations/0010_reminders_scheduled.sql", string)
MIGRATION_0011_SQL :: #load("../schema/migrations/0011_channel_stars.sql", string)
MIGRATION_0012_SQL :: #load("../schema/migrations/0012_audit_logs.sql", string)
MIGRATION_0013_SQL :: #load("../schema/migrations/0013_device_token_sid.sql", string)
MIGRATION_0014_SQL :: #load("../schema/migrations/0014_agent_profiles.sql", string)
MIGRATION_0015_SQL :: #load("../schema/migrations/0015_agent_drafts.sql", string)
MIGRATION_0016_SQL :: #load("../schema/migrations/0016_agent_automations.sql", string)
MIGRATION_0017_SQL :: #load("../schema/migrations/0017_agent_triggers.sql", string)
MIGRATION_0018_SQL :: #load("../schema/migrations/0018_agent_suggestions.sql", string)
MIGRATION_0019_SQL :: #load("../schema/migrations/0019_accounts_agent_link.sql", string)
MIGRATION_0020_SQL :: #load("../schema/migrations/0020_sync_agent_triggers.sql", string)
MIGRATION_0021_SQL :: #load("../schema/migrations/0021_agent_team_memory.sql", string)
MIGRATION_0022_SQL :: #load("../schema/migrations/0022_thread_reaction_triggers.sql", string)
MIGRATION_0023_SQL :: #load("../schema/migrations/0023_external_threads.sql", string)
MIGRATION_0024_SQL :: #load("../schema/migrations/0024_external_agent_drafts.sql", string)
MIGRATION_0025_SQL :: #load("../schema/migrations/0025_internal_agent_drafts.sql", string)

pg_run_migrations :: proc(conn: ^pq.PGconn) -> string {
	if err := pq.exec_sql(conn, INITIAL_MIGRATION_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0002_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0003_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0004_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0005_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0006_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0007_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0008_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0009_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0010_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0011_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0012_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0013_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0014_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0015_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0016_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0017_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0018_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0019_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0020_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0021_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0022_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0023_SQL); err != "" {
		return err
	}
	if err := pq.exec_sql(conn, MIGRATION_0024_SQL); err != "" {
		return err
	}
	return pq.exec_sql(conn, MIGRATION_0025_SQL)
}

pg_exec_checked :: proc(conn: ^pq.PGconn, sql: string, params: []pq.Param) -> string {
	res, ok := pq.exec_params_nullable(conn, sql, params)
	if res == nil {
		return "libpq: query returned nil result"
	}
	defer pq.PQclear(res)
	if !ok {
		return pq.result_error(res)
	}
	return ""
}

// Hydrates the in-memory store state from PostgreSQL 17 on startup so restarts are lossless.
store_hydrate_from_pg :: proc(s: ^Store) -> string {
	if s.pg == nil {
		return ""
	}
	max_seq: i64 = 0

	// 1. Workspaces
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, slug, name, external_org_id, storage_limit_bytes, session_max_age, created_at FROM workspaces",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate workspaces failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			w := protocol.Workspace{
				id                  = pq.cell_string(res, i, 0),
				slug                = pq.cell_string(res, i, 1),
				name                = pq.cell_string(res, i, 2),
				external_org_id     = pq.cell_string(res, i, 3),
				storage_limit_bytes = pq.cell_i64(res, i, 4),
				session_max_age     = pq.cell_i64(res, i, 5),
				created_at          = pq.cell_i64(res, i, 6),
			}
			s.workspaces[w.id] = w
		}
	}

	// 1b. Users
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, issuer, subject, email, display_name, entitlement_json::text, created_at, updated_at FROM users",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate users failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			u := protocol.User{
				id               = pq.cell_string(res, i, 0),
				issuer           = pq.cell_string(res, i, 1),
				subject          = pq.cell_string(res, i, 2),
				email            = pq.cell_string(res, i, 3),
				display_name     = pq.cell_string(res, i, 4),
				entitlement_json = pq.cell_string(res, i, 5),
				created_at       = pq.cell_i64(res, i, 6),
				updated_at       = pq.cell_i64(res, i, 7),
			}
			s.users[u.id] = u
			uk := fmt.aprintf("%s|%s", u.issuer, u.subject)
			s.user_by_identity[uk] = u.id
		}
	}

	// 1c. Browser sessions
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, user_id, issuer, subject, sid, auth_time, expires_at, revoked_at, created_at FROM browser_sessions",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate browser_sessions failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			bs := protocol.Browser_Session{
				id         = pq.cell_string(res, i, 0),
				user_id    = pq.cell_string(res, i, 1),
				issuer     = pq.cell_string(res, i, 2),
				subject    = pq.cell_string(res, i, 3),
				sid        = pq.cell_string(res, i, 4),
				auth_time  = pq.cell_i64(res, i, 5),
				expires_at = pq.cell_i64(res, i, 6),
				revoked_at = pq.cell_i64(res, i, 7),
				created_at = pq.cell_i64(res, i, 8),
			}
			s.sessions[bs.id] = bs
		}
	}

	// 1d. Device tokens
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, user_id, token_hash, platform, label, expires_at, revoked_at, created_at, sid FROM device_tokens",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate device_tokens failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			dt := Device_Token{
				id         = pq.cell_string(res, i, 0),
				user_id    = pq.cell_string(res, i, 1),
				token_hash = pq.cell_string(res, i, 2),
				platform   = pq.cell_string(res, i, 3),
				label      = pq.cell_string(res, i, 4),
				expires_at = pq.cell_i64(res, i, 5),
				revoked_at = pq.cell_i64(res, i, 6),
				created_at = pq.cell_i64(res, i, 7),
				sid        = pq.cell_string(res, i, 8),
			}
			s.device_tokens_by_hash[dt.token_hash] = dt
		}
	}

	// 2. Actors (humans & agents)
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, workspace_id, user_id, kind, handle, display_name, avatar_url, owner_actor_id, status, status_text, status_emoji, dnd_until, created_at FROM actors",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate actors failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			a := protocol.Actor{
				id             = pq.cell_string(res, i, 0),
				workspace_id   = pq.cell_string(res, i, 1),
				user_id        = pq.cell_string(res, i, 2),
				kind           = pq.cell_string(res, i, 3),
				handle         = pq.cell_string(res, i, 4),
				display_name   = pq.cell_string(res, i, 5),
				avatar_url     = pq.cell_string(res, i, 6),
				owner_actor_id = pq.cell_string(res, i, 7),
				status         = pq.cell_string(res, i, 8),
				status_text    = pq.cell_string(res, i, 9),
				status_emoji   = pq.cell_string(res, i, 10),
				dnd_until      = pq.cell_i64(res, i, 11),
				created_at     = pq.cell_i64(res, i, 12),
			}
			s.actors[a.id] = a
		}
	}

	// 2b. Workspace members
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT workspace_id, user_id, actor_id, role, last_verified_at, revoked_at FROM workspace_members",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate workspace_members failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			wm := Workspace_Member{
				workspace_id     = pq.cell_string(res, i, 0),
				user_id          = pq.cell_string(res, i, 1),
				actor_id         = pq.cell_string(res, i, 2),
				role             = pq.cell_string(res, i, 3),
				last_verified_at = pq.cell_i64(res, i, 4),
				revoked_at       = pq.cell_i64(res, i, 5),
			}
			wk := fmt.aprintf("%s:%s", wm.workspace_id, wm.user_id)
			s.workspace_members[wk] = wm
		}
	}

	// 3. Tokens
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, workspace_id, actor_id, token_hash, label, (revoked_at IS NOT NULL), created_at FROM actor_tokens",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate tokens failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			rec := Token_Record{
				id           = pq.cell_string(res, i, 0),
				workspace_id = pq.cell_string(res, i, 1),
				actor_id     = pq.cell_string(res, i, 2),
				token_hash   = pq.cell_string(res, i, 3),
				label        = pq.cell_string(res, i, 4),
				revoked      = pq.cell_bool(res, i, 5),
				created_at   = pq.cell_i64(res, i, 6),
			}
			s.tokens_by_hash[rec.token_hash] = rec
		}
	}

	// 4. Channels
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, workspace_id, kind, name, topic, dm_key, created_by, COALESCE(archived_at, 0), created_at FROM channels",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate channels failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			ch := protocol.Channel{
				id           = pq.cell_string(res, i, 0),
				workspace_id = pq.cell_string(res, i, 1),
				kind         = pq.cell_string(res, i, 2),
				name         = pq.cell_string(res, i, 3),
				topic        = pq.cell_string(res, i, 4),
				dm_key       = pq.cell_string(res, i, 5),
				created_by   = pq.cell_string(res, i, 6),
				archived_at  = pq.cell_i64(res, i, 7),
				created_at   = pq.cell_i64(res, i, 8),
			}
			s.channels[ch.id] = ch
		}
	}

	// 5. Channel members
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT workspace_id, channel_id, actor_id, role, joined_at FROM channel_members",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate channel_members failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			cm := Channel_Member{
				workspace_id = pq.cell_string(res, i, 0),
				channel_id   = pq.cell_string(res, i, 1),
				actor_id     = pq.cell_string(res, i, 2),
				role         = pq.cell_string(res, i, 3),
				joined_at    = pq.cell_i64(res, i, 4),
			}
			mk := member_key(cm.channel_id, cm.actor_id, context.allocator)
			s.members[mk] = cm
		}
	}

	// 6. Messages
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, seq, workspace_id, channel_id, thread_root_id, also_send_to_channel, author_id, body, client_nonce, reply_count, last_reply_at, edited_at, deleted_at, created_at, approved_by, approval_edited, approval_draft_id, COALESCE(external_thread_json::text, ''), internal FROM messages ORDER BY seq ASC, created_at ASC",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate messages failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			m := protocol.Message{
				id                   = pq.cell_string(res, i, 0),
				seq                  = pq.cell_i64(res, i, 1),
				workspace_id         = pq.cell_string(res, i, 2),
				channel_id           = pq.cell_string(res, i, 3),
				thread_root_id       = pq.cell_string(res, i, 4),
				also_send_to_channel = pq.cell_bool(res, i, 5),
				author_id            = pq.cell_string(res, i, 6),
				body                 = pq.cell_string(res, i, 7),
				client_nonce         = pq.cell_string(res, i, 8),
				reply_count          = pq.cell_i32(res, i, 9),
				last_reply_at        = pq.cell_i64(res, i, 10),
				edited_at            = pq.cell_i64(res, i, 11),
				deleted_at           = pq.cell_i64(res, i, 12),
				created_at           = pq.cell_i64(res, i, 13),
				internal             = pq.cell_bool(res, i, 18),
			}
			if approved_by := pq.cell_string(res, i, 14); approved_by != "" {
				m.approval = protocol.Message_Approval{
					approved_by = approved_by,
					edited      = pq.cell_bool(res, i, 15),
					draft_id    = pq.cell_string(res, i, 16),
				}
			}
			if ext_raw := pq.cell_string(res, i, 17, context.temp_allocator); ext_raw != "" {
				ext: protocol.External_Thread
				if uerr := json.unmarshal(transmute([]byte)ext_raw, &ext, allocator = context.allocator); uerr == nil {
					m.external_thread = ext
				}
			}
			if m.seq > max_seq {
				max_seq = m.seq
			}
			s.messages[m.id] = m
			append(&s.message_order, m.id)
			if m.client_nonce != "" {
				nk := fmt.aprintf("%s:%s", m.author_id, m.client_nonce)
				s.nonce_index[nk] = m.id
			}
		}
	}

	// 7. Reactions
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT message_id, actor_id, emoji, created_at FROM reactions",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate reactions failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			rx := protocol.Reaction{
				message_id = pq.cell_string(res, i, 0),
				actor_id   = pq.cell_string(res, i, 1),
				emoji      = pq.cell_string(res, i, 2),
				created_at = pq.cell_i64(res, i, 3),
			}
			rk := fmt.aprintf("%s:%s:%s", rx.message_id, rx.actor_id, rx.emoji)
			s.reactions[rk] = rx
		}
	}

	// 8. Read cursors
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT actor_id, channel_id, last_read_seq, manual_unread, updated_at FROM read_cursors",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate read_cursors failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			rc := protocol.Read_Cursor{
				actor_id      = pq.cell_string(res, i, 0),
				channel_id    = pq.cell_string(res, i, 1),
				last_read_seq = pq.cell_i64(res, i, 2),
				manual_unread = pq.cell_bool(res, i, 3),
				updated_at    = pq.cell_i64(res, i, 4),
			}
			key := fmt.aprintf("%s:%s", rc.actor_id, rc.channel_id)
			s.read_cursors[key] = rc
		}
	}

	// 8b. Attachments
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, workspace_id, channel_id, message_id, uploader_id, object_key, filename, mime_type, byte_size, width, height, blurhash, created_at FROM attachments",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate attachments failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			att := protocol.Attachment{
				id           = pq.cell_string(res, i, 0),
				workspace_id = pq.cell_string(res, i, 1),
				channel_id   = pq.cell_string(res, i, 2),
				message_id   = pq.cell_string(res, i, 3),
				uploader_id  = pq.cell_string(res, i, 4),
				object_key   = pq.cell_string(res, i, 5),
				filename     = pq.cell_string(res, i, 6),
				mime_type    = pq.cell_string(res, i, 7),
				byte_size    = pq.cell_i64(res, i, 8),
				width        = pq.cell_i32(res, i, 9),
				height       = pq.cell_i32(res, i, 10),
				blurhash     = pq.cell_string(res, i, 11),
				created_at   = pq.cell_i64(res, i, 12),
			}
			s.attachments[att.id] = att
		}
	}

	// 8c. Channel pins
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT workspace_id, channel_id, message_id, pinned_by, pinned_at FROM channel_pins",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate channel_pins failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			pin := protocol.Channel_Pin{
				workspace_id = pq.cell_string(res, i, 0),
				channel_id   = pq.cell_string(res, i, 1),
				message_id   = pq.cell_string(res, i, 2),
				pinned_by    = pq.cell_string(res, i, 3),
				pinned_at    = pq.cell_i64(res, i, 4),
			}
			pk := pin_key(pin.channel_id, pin.message_id, context.allocator)
			s.pins[pk] = pin
		}
	}

	// 9. Jams
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, workspace_id, channel_id, livekit_room, title, status, started_by, started_at, ended_at FROM jams",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate jams failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			j := protocol.Jam{
				id           = pq.cell_string(res, i, 0),
				workspace_id = pq.cell_string(res, i, 1),
				channel_id   = pq.cell_string(res, i, 2),
				livekit_room = pq.cell_string(res, i, 3),
				title        = pq.cell_string(res, i, 4),
				status       = pq.cell_string(res, i, 5),
				started_by   = pq.cell_string(res, i, 6),
				started_at   = pq.cell_i64(res, i, 7),
				ended_at     = pq.cell_i64(res, i, 8),
			}
			s.jams[j.id] = j
		}
	}

	// 10. Jam transcripts
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, jam_id, workspace_id, channel_id, speaker_actor_id, speaker_label, text, start_ms, end_ms, is_final, created_at FROM jam_transcripts ORDER BY start_ms ASC, created_at ASC",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate jam_transcripts failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			tr := protocol.Jam_Transcript{
				id               = pq.cell_string(res, i, 0),
				jam_id           = pq.cell_string(res, i, 1),
				workspace_id     = pq.cell_string(res, i, 2),
				channel_id       = pq.cell_string(res, i, 3),
				speaker_actor_id = pq.cell_string(res, i, 4),
				speaker_label    = pq.cell_string(res, i, 5),
				text             = pq.cell_string(res, i, 6),
				start_ms         = pq.cell_i64(res, i, 7),
				end_ms           = pq.cell_i64(res, i, 8),
				is_final         = pq.cell_bool(res, i, 9),
				created_at       = pq.cell_i64(res, i, 10),
			}
			append(&s.jam_transcripts, tr)
		}
	}

	// 10b. Push devices
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, workspace_id, actor_id, device_token_id, platform, device_token, blind_wake, created_at FROM push_devices",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate push_devices failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			pd := protocol.Push_Device{
				id              = pq.cell_string(res, i, 0),
				workspace_id    = pq.cell_string(res, i, 1),
				actor_id        = pq.cell_string(res, i, 2),
				device_token_id = pq.cell_string(res, i, 3),
				platform        = pq.cell_string(res, i, 4),
				device_token    = pq.cell_string(res, i, 5),
				blind_wake      = pq.cell_bool(res, i, 6),
				created_at      = pq.cell_i64(res, i, 7),
			}
			s.push_devices[pd.id] = pd
		}
	}

	// 10c. Bookmarks
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT workspace_id, actor_id, message_id, channel_id, created_at FROM bookmarks",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate bookmarks failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			bm := Bookmark_Record{
				workspace_id = pq.cell_string(res, i, 0),
				actor_id     = pq.cell_string(res, i, 1),
				message_id   = pq.cell_string(res, i, 2),
				channel_id   = pq.cell_string(res, i, 3),
				created_at   = pq.cell_i64(res, i, 4),
			}
			bk := bookmark_key(bm.actor_id, bm.message_id, context.allocator)
			s.bookmarks[bk] = bm
		}
	}

	// 10d. Channel notification preferences
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT actor_id, channel_id, level, updated_at FROM channel_notification_prefs",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate channel_notification_prefs failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			rec := Notif_Pref_Record{
				actor_id   = pq.cell_string(res, i, 0),
				channel_id = pq.cell_string(res, i, 1),
				level      = pq.cell_string(res, i, 2),
				updated_at = pq.cell_i64(res, i, 3),
			}
			pk := notif_pref_key(rec.actor_id, rec.channel_id, context.allocator)
			s.notif_prefs[pk] = rec
		}
	}

	// 10d. Message unfurls (hydrate non-dismissed unfurls into s.unfurls)
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT message_id, url, title, description, site_name, image_url, dismissed FROM message_unfurls ORDER BY created_at ASC, url ASC",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate message_unfurls failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			mid := pq.cell_string(res, i, 0)
			dismissed := pq.cell_bool(res, i, 6)
			if dismissed {
				s.unfurls_dismissed[mid] = true
				continue
			}
			u := protocol.Link_Unfurl{
				url         = pq.cell_string(res, i, 1),
				title       = pq.cell_string(res, i, 2),
				description = pq.cell_string(res, i, 3),
				site_name   = pq.cell_string(res, i, 4),
				image_url   = pq.cell_string(res, i, 5),
			}
			list, exists := s.unfurls[mid]
			if !exists {
				list = make([dynamic]protocol.Link_Unfurl)
			}
			append(&list, u)
			s.unfurls[mid] = list
		}
	}

	// 10d. Custom emoji
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, workspace_id, shortcode, object_key, image_url, created_by, created_at FROM custom_emoji",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate custom_emoji failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			ce := protocol.Custom_Emoji{
				id           = pq.cell_string(res, i, 0),
				workspace_id = pq.cell_string(res, i, 1),
				shortcode    = pq.cell_string(res, i, 2),
				object_key   = pq.cell_string(res, i, 3),
				image_url    = pq.cell_string(res, i, 4),
				created_by   = pq.cell_string(res, i, 5),
				created_at   = pq.cell_i64(res, i, 6),
			}
			ek := emoji_key(ce.workspace_id, ce.shortcode, context.allocator)
			s.custom_emoji[ek] = ce
		}
	}

	// 10d. Pending reminders
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, workspace_id, channel_id, actor_id, text, remind_at, delivered_at, created_at FROM reminders WHERE delivered_at = 0",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate reminders failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			rem := protocol.Reminder{
				id           = pq.cell_string(res, i, 0),
				workspace_id = pq.cell_string(res, i, 1),
				channel_id   = pq.cell_string(res, i, 2),
				actor_id     = pq.cell_string(res, i, 3),
				text         = pq.cell_string(res, i, 4),
				remind_at    = pq.cell_i64(res, i, 5),
				delivered_at = pq.cell_i64(res, i, 6),
				created_at   = pq.cell_i64(res, i, 7),
			}
			s.reminders[rem.id] = rem
		}
	}

	// 10e. Pending scheduled messages
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, workspace_id, channel_id, thread_root_id, author_id, body, send_at, sent_at, canceled_at, created_at FROM scheduled_messages WHERE sent_at = 0 AND canceled_at = 0",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate scheduled_messages failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			sm := protocol.Scheduled_Message{
				id             = pq.cell_string(res, i, 0),
				workspace_id   = pq.cell_string(res, i, 1),
				channel_id     = pq.cell_string(res, i, 2),
				thread_root_id = pq.cell_string(res, i, 3),
				author_id      = pq.cell_string(res, i, 4),
				body           = pq.cell_string(res, i, 5),
				send_at        = pq.cell_i64(res, i, 6),
				sent_at        = pq.cell_i64(res, i, 7),
				canceled_at    = pq.cell_i64(res, i, 8),
				created_at     = pq.cell_i64(res, i, 9),
			}
			s.scheduled_messages[sm.id] = sm
		}
	}

	// 10f. Channel stars
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT actor_id, channel_id, created_at FROM channel_stars",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate channel_stars failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			actor_id := pq.cell_string(res, i, 0, context.temp_allocator)
			channel_id := pq.cell_string(res, i, 1, context.temp_allocator)
			created_at := pq.cell_i64(res, i, 2)
			sk := channel_star_key(actor_id, channel_id, context.allocator)
			s.channel_stars[sk] = created_at
		}
	}

	// 10f. Recent audit logs
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, workspace_id, actor_id, action, target_id, detail, created_at FROM (SELECT id, workspace_id, actor_id, action, target_id, detail, created_at FROM audit_logs ORDER BY created_at DESC LIMIT 2000) sub ORDER BY created_at ASC",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate audit_logs failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			entry := protocol.Audit_Log_Entry{
				id           = pq.cell_string(res, i, 0),
				workspace_id = pq.cell_string(res, i, 1),
				actor_id     = pq.cell_string(res, i, 2),
				action       = pq.cell_string(res, i, 3),
				target_id    = pq.cell_string(res, i, 4),
				detail       = pq.cell_string(res, i, 5),
				created_at   = pq.cell_i64(res, i, 6),
			}
			append(&s.audit_logs, entry)
		}
	}

	// 10g. Agent profiles
	if err := hydrate_agent_profiles_from_pg(s); err != "" {
		return err
	}

	// 10h. Agent drafts
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, workspace_id, channel_id, thread_root_id, agent_actor_id, body, state, resolved_by, resolved_at, message_id, created_at, delivery_mode, external_ref, edited, delivery_error, void_reason, internal FROM agent_drafts",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate agent_drafts failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			mode := pq.cell_string(res, i, 11)
			if mode == "" {
				mode = strings.clone("awen")
			}
			d := protocol.Agent_Draft{
				id             = pq.cell_string(res, i, 0),
				workspace_id   = pq.cell_string(res, i, 1),
				channel_id     = pq.cell_string(res, i, 2),
				thread_root_id = pq.cell_string(res, i, 3),
				agent_actor_id = pq.cell_string(res, i, 4),
				body           = pq.cell_string(res, i, 5),
				state          = pq.cell_string(res, i, 6),
				resolved_by    = pq.cell_string(res, i, 7),
				resolved_at    = pq.cell_i64(res, i, 8),
				message_id     = pq.cell_string(res, i, 9),
				created_at     = pq.cell_i64(res, i, 10),
				delivery_mode  = mode,
				external_ref   = pq.cell_string(res, i, 12),
				edited         = pq.cell_bool(res, i, 13),
				delivery_error = pq.cell_string(res, i, 14),
				void_reason    = pq.cell_string(res, i, 15),
				internal       = pq.cell_bool(res, i, 16),
			}
			s.agent_drafts[d.id] = d
		}
	}

	// 10i. Agent scheduled automations
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, workspace_id, agent_actor_id, schedule, timezone, channel_id, prompt, enabled, next_run_at, last_run_at, last_result, created_by, created_at, updated_at FROM agent_automations",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate agent_automations failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			auto := protocol.Agent_Automation{
				id             = pq.cell_string(res, i, 0),
				workspace_id   = pq.cell_string(res, i, 1),
				agent_actor_id = pq.cell_string(res, i, 2),
				schedule       = pq.cell_string(res, i, 3),
				timezone       = pq.cell_string(res, i, 4),
				channel_id     = pq.cell_string(res, i, 5),
				prompt         = pq.cell_string(res, i, 6),
				enabled        = pq.cell_bool(res, i, 7),
				next_run_at    = pq.cell_i64(res, i, 8),
				last_run_at    = pq.cell_i64(res, i, 9),
				last_result    = pq.cell_string(res, i, 10),
				created_by     = pq.cell_string(res, i, 11),
				created_at     = pq.cell_i64(res, i, 12),
				updated_at     = pq.cell_i64(res, i, 13),
			}
			s.agent_automations[auto.id] = auto
		}
	}

	// 10j. Agent triggers
	if err := hydrate_agent_triggers_from_pg(s); err != "" {
		return err
	}

	// 10k. Agent suggestions, per-channel autonomy overrides, and proactive posts
	if err := hydrate_agent_suggestions_from_pg(s); err != "" {
		return err
	}

	// 10l. Nightly summary configs and run logs
	if err := hydrate_nightly_summary_from_pg(s); err != "" {
		return err
	}

	// 11. Events
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT seq, id, workspace_id, channel_id, actor_id, type, payload::text, created_at FROM events ORDER BY seq ASC",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate events failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			evt := protocol.Event{
				seq          = pq.cell_i64(res, i, 0),
				id           = pq.cell_string(res, i, 1),
				workspace_id = pq.cell_string(res, i, 2),
				channel_id   = pq.cell_string(res, i, 3),
				actor_id     = pq.cell_string(res, i, 4),
				type         = pq.cell_string(res, i, 5),
				payload_json = pq.cell_string(res, i, 6),
				created_at   = pq.cell_i64(res, i, 7),
			}
			if evt.seq > max_seq {
				max_seq = evt.seq
			}
			append(&s.events, evt)
		}
	}

	s.next_seq = max_seq + 1
	return ""
}

// Executes real PostgreSQL 17 GIN full-text search across BOTH messages AND jam_transcripts
// with SQL-enforced workspace and channel visibility checks.
pg_search_locked :: proc(
	conn: ^pq.PGconn,
	actor: protocol.Actor,
	workspace_id: string,
	query: string,
	channel_filter: string,
	allocator := context.temp_allocator,
) -> (
	hits: []protocol.Search_Hit,
	ok: bool,
) {
	q := strings.trim_space(query)
	if q == "" {
		return nil, true
	}
	like_pat := fmt.tprintf("%%%s%%", q)

	sql := `
	SELECT source, id, channel_id, actor_id, label, snippet, created_at
	FROM (
		SELECT
			'message'::text AS source,
			m.id,
			m.channel_id,
			m.author_id AS actor_id,
			''::text AS label,
			m.body AS snippet,
			m.created_at,
			ts_rank(m.search_tsv, websearch_to_tsquery('english', $2)) AS rank
		FROM messages m
		JOIN channels c ON c.id = m.channel_id
		WHERE m.workspace_id = $1
		  AND m.deleted_at IS NULL
		  AND ($4::text IS NULL OR m.channel_id = $4)
		  AND (
			  c.kind = 'public'
			  OR EXISTS (
				  SELECT 1 FROM channel_members cm
				  WHERE cm.channel_id = c.id AND cm.actor_id = $3
			  )
		  )
		  AND (
			  m.search_tsv @@ websearch_to_tsquery('english', $2)
			  OR m.body ILIKE $5
		  )
		UNION ALL
		SELECT
			'jam_transcript'::text AS source,
			t.id,
			t.channel_id,
			COALESCE(t.speaker_actor_id, '') AS actor_id,
			t.speaker_label AS label,
			t.text AS snippet,
			t.created_at,
			ts_rank(t.search_tsv, websearch_to_tsquery('english', $2)) AS rank
		FROM jam_transcripts t
		JOIN channels c ON c.id = t.channel_id
		WHERE t.workspace_id = $1
		  AND ($4::text IS NULL OR t.channel_id = $4)
		  AND (
			  c.kind = 'public'
			  OR EXISTS (
				  SELECT 1 FROM channel_members cm
				  WHERE cm.channel_id = c.id AND cm.actor_id = $3
			  )
		  )
		  AND (
			  t.search_tsv @@ websearch_to_tsquery('english', $2)
			  OR t.text ILIKE $5
		  )
	) combined
	ORDER BY rank DESC, created_at DESC
	LIMIT 100
	`

	res, qok := pq.exec_params_nullable(
		conn,
		sql,
		{workspace_id, q, actor.id, pq.opt_str(channel_filter), like_pat},
	)
	if res == nil || !qok {
		if res != nil {
			pq.PQclear(res)
		}
		return nil, false
	}
	defer pq.PQclear(res)

	out := make([dynamic]protocol.Search_Hit, allocator)
	for i := 0; i < pq.row_count(res); i += 1 {
		append(
			&out,
			protocol.Search_Hit{
				source     = pq.cell_string(res, i, 0, allocator),
				id         = pq.cell_string(res, i, 1, allocator),
				channel_id = pq.cell_string(res, i, 2, allocator),
				actor_id   = pq.cell_string(res, i, 3, allocator),
				label      = pq.cell_string(res, i, 4, allocator),
				snippet    = pq.cell_string(res, i, 5, allocator),
				created_at = pq.cell_i64(res, i, 6),
			},
		)
	}
	return out[:], true
}
