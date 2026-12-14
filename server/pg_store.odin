package server

import "core:fmt"
import "core:strings"

import "awen:pq"
import "awen:protocol"

INITIAL_MIGRATION_SQL :: #load("../schema/migrations/0001_initial.sql", string)

pg_run_migrations :: proc(conn: ^pq.PGconn) -> string {
	return pq.exec_sql(conn, INITIAL_MIGRATION_SQL)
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
		res, ok := pq.exec_params(s.pg, "SELECT id, slug, name, created_at FROM workspaces", nil)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate workspaces failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			w := protocol.Workspace{
				id         = pq.cell_string(res, i, 0),
				slug       = pq.cell_string(res, i, 1),
				name       = pq.cell_string(res, i, 2),
				created_at = pq.cell_i64(res, i, 3),
			}
			s.workspaces[w.id] = w
		}
	}

	// 2. Actors (humans & agents)
	{
		res, ok := pq.exec_params(
			s.pg,
			"SELECT id, workspace_id, kind, handle, display_name, avatar_url, owner_actor_id, status, created_at FROM actors",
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
				kind           = pq.cell_string(res, i, 2),
				handle         = pq.cell_string(res, i, 3),
				display_name   = pq.cell_string(res, i, 4),
				avatar_url     = pq.cell_string(res, i, 5),
				owner_actor_id = pq.cell_string(res, i, 6),
				status         = pq.cell_string(res, i, 7),
				created_at     = pq.cell_i64(res, i, 8),
			}
			s.actors[a.id] = a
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
			"SELECT id, workspace_id, kind, name, topic, created_by, created_at FROM channels",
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
				created_by   = pq.cell_string(res, i, 5),
				created_at   = pq.cell_i64(res, i, 6),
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
			"SELECT id, seq, workspace_id, channel_id, thread_root_id, author_id, body, client_nonce, reply_count, edited_at, deleted_at, created_at FROM messages ORDER BY seq ASC, created_at ASC",
			nil,
		)
		if res == nil || !ok {
			defer if res != nil { pq.PQclear(res) }
			return fmt.tprintf("hydrate messages failed: %s", pq.result_error(res))
		}
		defer pq.PQclear(res)
		for i := 0; i < pq.row_count(res); i += 1 {
			m := protocol.Message{
				id             = pq.cell_string(res, i, 0),
				seq            = pq.cell_i64(res, i, 1),
				workspace_id   = pq.cell_string(res, i, 2),
				channel_id     = pq.cell_string(res, i, 3),
				thread_root_id = pq.cell_string(res, i, 4),
				author_id      = pq.cell_string(res, i, 5),
				body           = pq.cell_string(res, i, 6),
				client_nonce   = pq.cell_string(res, i, 7),
				reply_count    = pq.cell_i32(res, i, 8),
				edited_at      = pq.cell_i64(res, i, 9),
				deleted_at     = pq.cell_i64(res, i, 10),
				created_at     = pq.cell_i64(res, i, 11),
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
