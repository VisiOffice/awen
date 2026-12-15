package server

import "core:fmt"
import "core:strconv"
import "core:strings"

import "awen:pq"
import "awen:protocol"

// Structured search query parsed from Slack-style search syntax:
//   from:@user / from:user
//   in:#channel / in:channel
//   has:file / has:attachment
//   has:link
//   before:YYYY-MM-DD  (created_at < YYYY-MM-DD 00:00:00 UTC)
//   after:YYYY-MM-DD   (created_at >= YYYY-MM-DD 00:00:00 UTC)
// Remaining tokens form the free-text FTS / substring query.
Parsed_Search_Query :: struct {
	text:        string,
	from_handle: string,
	in_channel:  string,
	has_file:    bool,
	has_link:    bool,
	before_unix: i64,
	has_before:  bool,
	after_unix:  i64,
	has_after:   bool,
}

search_query_has_filters :: proc(q: Parsed_Search_Query) -> bool {
	return q.from_handle != "" ||
		q.in_channel != "" ||
		q.has_file ||
		q.has_link ||
		q.has_before ||
		q.has_after
}

search_query_is_empty :: proc(q: Parsed_Search_Query) -> bool {
	return q.text == "" && !search_query_has_filters(q)
}

@(private)
is_leap_year :: proc(y: int) -> bool {
	return (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)
}

@(private)
days_in_month :: proc(y, m: int) -> int {
	switch m {
	case 1, 3, 5, 7, 8, 10, 12:
		return 31
	case 4, 6, 9, 11:
		return 30
	case 2:
		return 29 if is_leap_year(y) else 28
	}
	return 0
}

// Parses a strict YYYY-MM-DD date string into UTC midnight Unix seconds.
parse_search_date_utc :: proc(s: string) -> (unix_ts: i64, ok: bool) {
	if len(s) != 10 || s[4] != '-' || s[7] != '-' {
		return 0, false
	}
	for i := 0; i < 10; i += 1 {
		if i == 4 || i == 7 {
			continue
		}
		if s[i] < '0' || s[i] > '9' {
			return 0, false
		}
	}

	year, yok := strconv.parse_int(s[0:4])
	month, mok := strconv.parse_int(s[5:7])
	day, dok := strconv.parse_int(s[8:10])
	if !yok || !mok || !dok {
		return 0, false
	}
	if year < 1970 || year > 9999 || month < 1 || month > 12 {
		return 0, false
	}
	max_day := days_in_month(year, month)
	if day < 1 || day > max_day {
		return 0, false
	}

	// Howard Hinnant's civil-to-days algorithm (days since 1970-01-01).
	y := i64(year)
	m := i64(month)
	d := i64(day)
	if m <= 2 {
		y -= 1
	}
	era := (y if y >= 0 else y - 399) / 400
	yoe := y - era * 400
	mp := m + (-3 if m > 2 else 9)
	doy := (153 * mp + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	days := era * 146097 + doe - 719468
	return days * 86400, true
}

// Parses Slack-style search operators out of a raw query string.
// Unrecognized operators (e.g. `https://...`, `foo:bar`, invalid dates) are kept in free text.
// Incomplete operator stubs with empty values (e.g. `from:@`, `in:#`, `after:`) are ignored so
// partially typed queries don't break active filters.
parse_search_query :: proc(
	raw: string,
	allocator := context.temp_allocator,
) -> Parsed_Search_Query {
	res: Parsed_Search_Query
	trimmed_raw := strings.trim_space(raw)
	if trimmed_raw == "" {
		return res
	}

	tokens := strings.fields(trimmed_raw, context.temp_allocator)
	free_words := make([dynamic]string, 0, len(tokens), context.temp_allocator)

	for tok in tokens {
		colon := strings.index_byte(tok, ':')
		if colon > 0 {
			key := strings.to_lower(tok[:colon], context.temp_allocator)
			val := tok[colon + 1:]

			switch key {
			case "from":
				handle := strings.trim_prefix(val, "@")
				if handle != "" {
					res.from_handle = strings.to_lower(handle, allocator)
				}
				continue

			case "in":
				chan := strings.trim_prefix(val, "#")
				if chan != "" {
					res.in_channel = strings.to_lower(chan, allocator)
				}
				continue

			case "has":
				lv := strings.to_lower(val, context.temp_allocator)
				if lv == "file" || lv == "attachment" {
					res.has_file = true
					continue
				} else if lv == "link" {
					res.has_link = true
					continue
				} else if lv == "" {
					continue
				}

			case "before":
				if val == "" {
					continue
				}
				if ts, dok := parse_search_date_utc(val); dok {
					res.before_unix = ts
					res.has_before = true
					continue
				}

			case "after":
				if val == "" {
					continue
				}
				if ts, dok := parse_search_date_utc(val); dok {
					res.after_unix = ts
					res.has_after = true
					continue
				}
			}
		}

		append(&free_words, tok)
	}

	if len(free_words) > 0 {
		res.text = strings.join(free_words[:], " ", allocator)
	}
	return res
}

@(private)
text_contains_link :: proc(body: string) -> bool {
	if len(body) < 7 {
		return false
	}
	lower := strings.to_lower(body, context.temp_allocator)
	return strings.contains(lower, "http://") || strings.contains(lower, "https://")
}

@(private)
message_has_link_locked :: proc(s: ^Store, m: protocol.Message) -> bool {
	if text_contains_link(m.body) {
		return true
	}
	if len(m.unfurls) > 0 {
		return true
	}
	if ulist, ok := s.unfurls[m.id]; ok && len(ulist) > 0 {
		return true
	}
	return false
}

@(private)
collect_messages_with_attachments_locked :: proc(
	s: ^Store,
	workspace_id: string,
	allocator := context.temp_allocator,
) -> map[string]bool {
	out := make(map[string]bool, 16, allocator)
	for _, att in s.attachments {
		if att.workspace_id == workspace_id && att.message_id != "" {
			out[att.message_id] = true
		}
	}
	return out
}

@(private)
search_message_matches_locked :: proc(
	s: ^Store,
	parsed: Parsed_Search_Query,
	lower_text: string,
	m: protocol.Message,
	ch: protocol.Channel,
	msgs_with_files: map[string]bool,
) -> bool {
	if parsed.in_channel != "" {
		if strings.to_lower(ch.name, context.temp_allocator) != parsed.in_channel {
			return false
		}
	}
	if parsed.from_handle != "" {
		author, aok := s.actors[m.author_id]
		if !aok || strings.to_lower(author.handle, context.temp_allocator) != parsed.from_handle {
			return false
		}
	}
	if parsed.has_file {
		if len(m.attachments) == 0 && !msgs_with_files[m.id] {
			return false
		}
	}
	if parsed.has_link {
		if !message_has_link_locked(s, m) {
			return false
		}
	}
	if parsed.has_before && m.created_at >= parsed.before_unix {
		return false
	}
	if parsed.has_after && m.created_at < parsed.after_unix {
		return false
	}
	if lower_text != "" {
		lower_body := strings.to_lower(m.body, context.temp_allocator)
		if !strings.contains(lower_body, lower_text) {
			return false
		}
	}
	return true
}

@(private)
search_transcript_matches_locked :: proc(
	s: ^Store,
	parsed: Parsed_Search_Query,
	lower_text: string,
	tr: protocol.Jam_Transcript,
	ch: protocol.Channel,
) -> bool {
	// Jam transcripts cannot have file attachments or link unfurls.
	if parsed.has_file || parsed.has_link {
		return false
	}
	if parsed.in_channel != "" {
		if strings.to_lower(ch.name, context.temp_allocator) != parsed.in_channel {
			return false
		}
	}
	if parsed.from_handle != "" {
		if tr.speaker_actor_id == "" {
			return false
		}
		speaker, sok := s.actors[tr.speaker_actor_id]
		if !sok || strings.to_lower(speaker.handle, context.temp_allocator) != parsed.from_handle {
			return false
		}
	}
	if parsed.has_before && tr.created_at >= parsed.before_unix {
		return false
	}
	if parsed.has_after && tr.created_at < parsed.after_unix {
		return false
	}
	if lower_text != "" {
		lower_body := strings.to_lower(tr.text, context.temp_allocator)
		if !strings.contains(lower_body, lower_text) {
			return false
		}
	}
	return true
}

// Executes PostgreSQL 17 GIN full-text search with structured Slack-style filters
// across BOTH messages AND jam_transcripts, including filter-only queries (empty free text).
pg_search_filtered_locked :: proc(
	conn: ^pq.PGconn,
	actor: protocol.Actor,
	workspace_id: string,
	parsed: Parsed_Search_Query,
	channel_filter: string,
	allocator := context.temp_allocator,
) -> (
	hits: []protocol.Search_Hit,
	ok: bool,
) {
	if search_query_is_empty(parsed) {
		return nil, true
	}

	like_pat := fmt.tprintf("%%%s%%", parsed.text) if parsed.text != "" else ""
	before_param: pq.Param = nil
	if parsed.has_before {
		before_param = fmt.tprintf("%d", parsed.before_unix)
	}
	after_param: pq.Param = nil
	if parsed.has_after {
		after_param = fmt.tprintf("%d", parsed.after_unix)
	}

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
			CASE
				WHEN $2::text IS NULL THEN 0.0::real
				ELSE ts_rank(m.search_tsv, websearch_to_tsquery('english', $2::text))
			END AS rank
		FROM messages m
		JOIN channels c ON c.id = m.channel_id
		JOIN actors a ON a.id = m.author_id
		WHERE m.workspace_id = $1
		  AND m.deleted_at IS NULL
		  AND ($4::text IS NULL OR m.channel_id = $4::text)
		  AND ($6::text IS NULL OR LOWER(a.handle) = $6::text)
		  AND ($7::text IS NULL OR LOWER(c.name) = $7::text)
		  AND (
			  NOT $8::boolean
			  OR EXISTS (SELECT 1 FROM attachments att WHERE att.message_id = m.id)
		  )
		  AND (
			  NOT $9::boolean
			  OR m.body ILIKE '%http://%'
			  OR m.body ILIKE '%https://%'
			  OR EXISTS (SELECT 1 FROM message_unfurls u WHERE u.message_id = m.id)
		  )
		  AND ($10::bigint IS NULL OR m.created_at < $10::bigint)
		  AND ($11::bigint IS NULL OR m.created_at >= $11::bigint)
		  AND (
			  c.kind = 'public'
			  OR EXISTS (
				  SELECT 1 FROM channel_members cm
				  WHERE cm.channel_id = c.id AND cm.actor_id = $3
			  )
		  )
		  AND (
			  $2::text IS NULL
			  OR m.search_tsv @@ websearch_to_tsquery('english', $2::text)
			  OR m.body ILIKE $5::text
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
			CASE
				WHEN $2::text IS NULL THEN 0.0::real
				ELSE ts_rank(t.search_tsv, websearch_to_tsquery('english', $2::text))
			END AS rank
		FROM jam_transcripts t
		JOIN channels c ON c.id = t.channel_id
		LEFT JOIN actors a ON a.id = t.speaker_actor_id
		WHERE t.workspace_id = $1
		  AND NOT $8::boolean
		  AND NOT $9::boolean
		  AND ($4::text IS NULL OR t.channel_id = $4::text)
		  AND ($6::text IS NULL OR LOWER(COALESCE(a.handle, '')) = $6::text)
		  AND ($7::text IS NULL OR LOWER(c.name) = $7::text)
		  AND ($10::bigint IS NULL OR t.created_at < $10::bigint)
		  AND ($11::bigint IS NULL OR t.created_at >= $11::bigint)
		  AND (
			  c.kind = 'public'
			  OR EXISTS (
				  SELECT 1 FROM channel_members cm
				  WHERE cm.channel_id = c.id AND cm.actor_id = $3
			  )
		  )
		  AND (
			  $2::text IS NULL
			  OR t.search_tsv @@ websearch_to_tsquery('english', $2::text)
			  OR t.text ILIKE $5::text
		  )
	) combined
	ORDER BY rank DESC, created_at DESC
	LIMIT 100
	`

	res, qok := pq.exec_params_nullable(
		conn,
		sql,
		{
			workspace_id,
			pq.opt_str(parsed.text),
			actor.id,
			pq.opt_str(channel_filter),
			pq.opt_str(like_pat),
			pq.opt_str(parsed.from_handle),
			pq.opt_str(parsed.in_channel),
			"true" if parsed.has_file else "false",
			"true" if parsed.has_link else "false",
			before_param,
			after_param,
		},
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
