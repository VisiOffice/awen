package server

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

import "awen:pq"
import "awen:protocol"

@(private)
normalize_slack_handle :: proc(raw: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_left(strings.trim_space(raw), "@")
	if trimmed == "" {
		return ""
	}
	b := strings.builder_make(0, len(trimmed), allocator)
	prev_sep := false
	for i := 0; i < len(trimmed); i += 1 {
		c := trimmed[i]
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' {
			strings.write_byte(&b, c)
			prev_sep = false
		} else if c == '-' || c == '.' || c == ' ' {
			if !prev_sep && strings.builder_len(b) > 0 {
				strings.write_byte(&b, '-')
				prev_sep = true
			}
		}
	}
	return strings.trim(strings.to_string(b), "-_")
}

@(private)
normalize_slack_channel_name :: proc(raw: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_left(strings.trim_space(raw), "#")
	if trimmed == "" {
		return ""
	}
	b := strings.builder_make(0, len(trimmed), allocator)
	prev_dash := false
	for i := 0; i < len(trimmed); i += 1 {
		c := trimmed[i]
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' {
			strings.write_byte(&b, c)
			prev_dash = false
		} else if c == '-' || c == ' ' || c == '.' {
			if !prev_dash && strings.builder_len(b) > 0 {
				strings.write_byte(&b, '-')
				prev_dash = true
			}
		}
	}
	return strings.trim(strings.to_string(b), "-")
}

@(private)
parse_slack_ts :: proc(ts: string) -> (secs: i64, micros: i64, ok: bool) {
	trimmed := strings.trim_space(ts)
	if trimmed == "" {
		return 0, 0, false
	}
	sec_part := trimmed
	frac_part := ""
	if dot := strings.index_byte(trimmed, '.'); dot >= 0 {
		sec_part = trimmed[:dot]
		frac_part = trimmed[dot + 1:]
	}
	s, sok := strconv.parse_i64(sec_part)
	if !sok {
		return 0, 0, false
	}
	m: i64 = 0
	if frac_part != "" {
		// Normalize fractional digits to 6 places (microseconds).
		scale: i64 = 100_000
		for i := 0; i < len(frac_part) && scale >= 1; i += 1 {
			c := frac_part[i]
			if c < '0' || c > '9' {
				break
			}
			m += i64(c - '0') * scale
			scale /= 10
		}
	}
	return s, m, true
}

@(private)
slack_msg_chronological_less :: proc(a, b: protocol.Slack_Import_Message) -> bool {
	as, am, aok := parse_slack_ts(a.ts)
	bs, bm, bok := parse_slack_ts(b.ts)
	if aok && bok {
		if as != bs {
			return as < bs
		}
		if am != bm {
			return am < bm
		}
	}
	return a.ts < b.ts
}

@(private)
ensure_channel_member_locked :: proc(
	s: ^Store,
	workspace_id: string,
	channel_id: string,
	actor_id: string,
	role: string,
	joined_at: i64,
) {
	mk_tmp := member_key(channel_id, actor_id)
	if _, exists := s.members[mk_tmp]; exists {
		return
	}
	mk := member_key(channel_id, actor_id, context.allocator)
	s.members[mk] = Channel_Member{
		workspace_id = strings.clone(workspace_id),
		channel_id   = strings.clone(channel_id),
		actor_id     = strings.clone(actor_id),
		role         = strings.clone(role),
		joined_at    = joined_at,
	}
	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO channel_members (workspace_id, channel_id, actor_id, role, joined_at) VALUES ($1, $2, $3, $4, $5) ON CONFLICT (channel_id, actor_id) DO NOTHING",
			{workspace_id, channel_id, actor_id, role, fmt.tprintf("%d", joined_at)},
		)
	}
}

@(private)
resolve_slack_actor_locked :: proc(
	s: ^Store,
	workspace_id: string,
	requester_id: string,
	slack_ref: string,
	slack_user_map: ^map[string]string,
	actor_by_handle: ^map[string]string,
) -> string {
	trimmed := strings.trim_space(slack_ref)
	if trimmed == "" {
		return requester_id
	}
	if aid, ok := slack_user_map[trimmed]; ok {
		return aid
	}
	if existing, ok := s.actors[trimmed]; ok && existing.workspace_id == workspace_id {
		return existing.id
	}
	lower_ref := strings.to_lower(trimmed, context.temp_allocator)
	if aid, ok := actor_by_handle[lower_ref]; ok {
		return aid
	}
	norm := normalize_slack_handle(trimmed, context.temp_allocator)
	if norm != "" {
		if aid, ok := actor_by_handle[norm]; ok {
			return aid
		}
	}
	return requester_id
}

@(private)
import_slack_reactions_locked :: proc(
	s: ^Store,
	workspace_id: string,
	channel_id: string,
	message_id: string,
	msg_created_at: i64,
	requester_id: string,
	reactions: []protocol.Slack_Import_Reaction,
	slack_user_map: ^map[string]string,
	actor_by_handle: ^map[string]string,
) -> int {
	added := 0
	for rx in reactions {
		emoji := strings.trim_space(rx.name)
		if emoji == "" {
			continue
		}
		for uref in rx.users {
			reactor_id := resolve_slack_actor_locked(s, workspace_id, requester_id, uref, slack_user_map, actor_by_handle)
			rk_tmp := fmt.tprintf("%s:%s:%s", message_id, reactor_id, emoji)
			if _, exists := s.reactions[rk_tmp]; exists {
				continue
			}
			rk := strings.clone(rk_tmp)
			rec := protocol.Reaction{
				message_id = strings.clone(message_id),
				actor_id   = strings.clone(reactor_id),
				emoji      = strings.clone(emoji),
				created_at = msg_created_at,
			}
			s.reactions[rk] = rec
			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"INSERT INTO reactions (workspace_id, channel_id, message_id, actor_id, emoji, created_at) VALUES ($1, $2, $3, $4, $5, $6) ON CONFLICT DO NOTHING",
					{workspace_id, channel_id, message_id, reactor_id, emoji, fmt.tprintf("%d", msg_created_at)},
				)
			}
			added += 1
		}
	}
	return added
}

// Imports users, channels, messages, thread replies, and reactions from a Slack workspace export payload.
// Idempotent via deterministic client_nonce ("slack:<channel>:<ts>").
store_import_slack :: proc(
	s: ^Store,
	requester: protocol.Actor,
	workspace_id: string,
	req: protocol.Slack_Import_Request,
) -> (
	res: protocol.Slack_Import_Result,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if _, wok := s.workspaces[workspace_id]; !wok {
		return {}, "workspace not found"
	}
	if requester.workspace_id != workspace_id {
		return {}, "forbidden: workspace mismatch"
	}
	if requester.kind != "human" {
		return {}, "forbidden: only human workspace members can import Slack data"
	}

	now := protocol.now_unix()

	// 1. Index existing workspace actors by handle & linked user email.
	actor_by_handle := make(map[string]string, 32, context.temp_allocator)
	actor_by_email := make(map[string]string, 32, context.temp_allocator)
	slack_user_map := make(map[string]string, 32, context.temp_allocator)

	for _, a in s.actors {
		if a.workspace_id != workspace_id {
			continue
		}
		lh := strings.to_lower(a.handle, context.temp_allocator)
		actor_by_handle[lh] = a.id
		if a.user_id != "" {
			if u, uok := s.users[a.user_id]; uok && u.email != "" {
				le := strings.to_lower(strings.trim_space(u.email), context.temp_allocator)
				actor_by_email[le] = a.id
			}
		}
	}

	// 2. Map or create Slack users as imported human actors (without issuing login tokens).
	for su in req.users {
		matched_id := ""

		// Match by email first if present.
		clean_email := strings.to_lower(strings.trim_space(su.email), context.temp_allocator)
		if clean_email != "" {
			if aid, ok := actor_by_email[clean_email]; ok {
				matched_id = aid
			}
		}

		// Determine candidate handle.
		raw_handle := su.handle
		if raw_handle == "" {
			raw_handle = su.name
		}
		if raw_handle == "" && clean_email != "" {
			if at := strings.index_byte(clean_email, '@'); at > 0 {
				raw_handle = clean_email[:at]
			}
		}
		if raw_handle == "" {
			raw_handle = su.display_name
		}
		if raw_handle == "" {
			raw_handle = su.real_name
		}
		if raw_handle == "" {
			raw_handle = su.id
		}
		norm_handle := normalize_slack_handle(raw_handle, context.temp_allocator)
		if norm_handle == "" {
			norm_handle = "slack-user"
		}

		// Match by handle if email didn't match.
		if matched_id == "" {
			if su.handle != "" {
				if aid, ok := actor_by_handle[strings.to_lower(strings.trim_space(su.handle), context.temp_allocator)]; ok {
					matched_id = aid
				}
			}
		}
		if matched_id == "" && su.name != "" {
			if aid, ok := actor_by_handle[strings.to_lower(strings.trim_space(su.name), context.temp_allocator)]; ok {
				matched_id = aid
			}
		}
		if matched_id == "" {
			if aid, ok := actor_by_handle[norm_handle]; ok {
				matched_id = aid
			}
		}

		if matched_id == "" {
			unique_handle := norm_handle
			suffix := 2
			for {
				if _, taken := actor_by_handle[unique_handle]; !taken {
					break
				}
				unique_handle = fmt.tprintf("%s-%d", norm_handle, suffix)
				suffix += 1
			}

			dname := strings.trim_space(su.display_name)
			if dname == "" {
				dname = strings.trim_space(su.real_name)
			}
			if dname == "" {
				dname = strings.trim_space(su.name)
			}
			if dname == "" {
				dname = unique_handle
			}

			act := protocol.Actor{
				id           = protocol.new_id("act"),
				workspace_id = strings.clone(workspace_id),
				kind         = "human",
				handle       = strings.clone(unique_handle),
				display_name = strings.clone(dname),
				avatar_url   = strings.clone(strings.trim_space(su.avatar_url)),
				status       = "active",
				created_at   = now,
			}
			s.actors[act.id] = act
			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"INSERT INTO actors (id, workspace_id, kind, handle, display_name, avatar_url, status, created_at) VALUES ($1, $2, 'human', $3, $4, $5, 'active', $6) ON CONFLICT (workspace_id, handle) DO NOTHING",
					{act.id, act.workspace_id, act.handle, act.display_name, act.avatar_url, fmt.tprintf("%d", now)},
				)
			}
			matched_id = act.id
			actor_by_handle[unique_handle] = act.id
			if clean_email != "" {
				actor_by_email[clean_email] = act.id
			}
			res.actors_created += 1
		}

		if su.id != "" {
			slack_user_map[su.id] = matched_id
		}
		if su.handle != "" {
			slack_user_map[su.handle] = matched_id
		}
		if su.name != "" {
			slack_user_map[su.name] = matched_id
		}
		slack_user_map[norm_handle] = matched_id
	}

	// 3. Index existing channels by normalized name, then map or create Slack channels.
	channel_by_name := make(map[string]string, 32, context.temp_allocator)
	for _, ch in s.channels {
		if ch.workspace_id != workspace_id || ch.kind == "dm" || ch.kind == "group_dm" {
			continue
		}
		n := normalize_slack_channel_name(ch.name, context.temp_allocator)
		if n != "" {
			channel_by_name[n] = ch.id
		}
	}

	for sc in req.channels {
		norm_name := normalize_slack_channel_name(sc.name, context.temp_allocator)
		if norm_name == "" {
			res.skipped += 1
			continue
		}

		if existing_ch_id, found := channel_by_name[norm_name]; found {
			existing_ch := s.channels[existing_ch_id]
			if existing_ch.kind == "private" {
				ensure_channel_member_locked(s, workspace_id, existing_ch.id, requester.id, "owner", now)
				for mref in sc.members {
					aid := resolve_slack_actor_locked(s, workspace_id, requester.id, mref, &slack_user_map, &actor_by_handle)
					ensure_channel_member_locked(s, workspace_id, existing_ch.id, aid, "member", now)
				}
			}
			continue
		}

		ckind := "private" if sc.is_private else "public"
		topic := strings.trim_space(sc.topic)
		if topic == "" {
			topic = strings.trim_space(sc.purpose)
		}

		ch := protocol.Channel{
			id           = protocol.new_id("ch"),
			workspace_id = strings.clone(workspace_id),
			kind         = strings.clone(ckind),
			name         = strings.clone(norm_name),
			topic        = strings.clone(topic),
			created_by   = strings.clone(requester.id),
			created_at   = now,
		}
		s.channels[ch.id] = ch
		if s.pg != nil {
			_ = pg_exec_checked(
				s.pg,
				"INSERT INTO channels (id, workspace_id, kind, name, topic, created_by, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7)",
				{ch.id, ch.workspace_id, ch.kind, ch.name, ch.topic, ch.created_by, fmt.tprintf("%d", now)},
			)
		}
		ensure_channel_member_locked(s, workspace_id, ch.id, requester.id, "owner", now)
		for mref in sc.members {
			aid := resolve_slack_actor_locked(s, workspace_id, requester.id, mref, &slack_user_map, &actor_by_handle)
			ensure_channel_member_locked(s, workspace_id, ch.id, aid, "member", now)
		}
		channel_by_name[norm_name] = ch.id
		res.channels_created += 1
	}

	// 4. Index existing Slack-imported messages by client_nonce for idempotency & cross-batch thread lookup.
	existing_by_nonce := make(map[string]string, 64, context.temp_allocator)
	for mid, m in s.messages {
		if m.workspace_id == workspace_id && strings.has_prefix(m.client_nonce, "slack:") {
			existing_by_nonce[m.client_nonce] = mid
		}
	}

	// Sort channel keys for deterministic import order.
	ch_keys := make([dynamic]string, 0, len(req.messages), context.temp_allocator)
	for k in req.messages {
		append(&ch_keys, k)
	}
	slice.sort(ch_keys[:])

	// 5. Import messages per channel: top-level roots chronologically first, then thread replies.
	for raw_ch_name in ch_keys {
		raw_msgs := req.messages[raw_ch_name]
		norm_ch_name := normalize_slack_channel_name(raw_ch_name, context.temp_allocator)
		if norm_ch_name == "" {
			res.skipped += len(raw_msgs)
			continue
		}

		ch_id, has_ch := channel_by_name[norm_ch_name]
		if !has_ch {
			ch := protocol.Channel{
				id           = protocol.new_id("ch"),
				workspace_id = strings.clone(workspace_id),
				kind         = "public",
				name         = strings.clone(norm_ch_name),
				topic        = "",
				created_by   = strings.clone(requester.id),
				created_at   = now,
			}
			s.channels[ch.id] = ch
			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"INSERT INTO channels (id, workspace_id, kind, name, topic, created_by, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7)",
					{ch.id, ch.workspace_id, ch.kind, ch.name, ch.topic, ch.created_by, fmt.tprintf("%d", now)},
				)
			}
			ensure_channel_member_locked(s, workspace_id, ch.id, requester.id, "owner", now)
			channel_by_name[norm_ch_name] = ch.id
			ch_id = ch.id
			res.channels_created += 1
		}
		ch := s.channels[ch_id]

		roots := make([dynamic]protocol.Slack_Import_Message, 0, len(raw_msgs), context.temp_allocator)
		replies := make([dynamic]protocol.Slack_Import_Message, 0, len(raw_msgs), context.temp_allocator)
		for m in raw_msgs {
			ts := strings.trim_space(m.ts)
			tts := strings.trim_space(m.thread_ts)
			if tts != "" && tts != ts {
				append(&replies, m)
			} else {
				append(&roots, m)
			}
		}

		slice.sort_by(roots[:], slack_msg_chronological_less)
		slice.sort_by(replies[:], slack_msg_chronological_less)

		// Pass A: Top-level messages
		for m in roots {
			ts := strings.trim_space(m.ts)
			if ts == "" || strings.trim_space(m.text) == "" {
				res.skipped += 1
				continue
			}
			nonce := fmt.tprintf("slack:%s:%s", norm_ch_name, ts)
			if existing_id, dup := existing_by_nonce[nonce]; dup {
				res.skipped += 1
				if em, emok := s.messages[existing_id]; emok && len(m.reactions) > 0 {
					res.reactions_imported += import_slack_reactions_locked(
						s,
						workspace_id,
						ch.id,
						existing_id,
						em.created_at,
						requester.id,
						m.reactions,
						&slack_user_map,
						&actor_by_handle,
					)
				}
				continue
			}

			author_id := resolve_slack_actor_locked(s, workspace_id, requester.id, m.user, &slack_user_map, &actor_by_handle)
			if ch.kind == "private" {
				ensure_channel_member_locked(s, workspace_id, ch.id, author_id, "member", now)
			}

			created_at := now
			if secs, _, ok := parse_slack_ts(ts); ok && secs > 0 {
				created_at = secs
			}

			msg := protocol.Message{
				id                   = protocol.new_id("msg"),
				seq                  = s.next_seq,
				workspace_id         = strings.clone(workspace_id),
				channel_id           = strings.clone(ch.id),
				thread_root_id       = "",
				also_send_to_channel = false,
				author_id            = strings.clone(author_id),
				body                 = strings.clone(m.text),
				client_nonce         = strings.clone(nonce),
				reply_count          = 0,
				created_at           = created_at,
			}
			s.next_seq += 1
			s.messages[msg.id] = msg
			append(&s.message_order, msg.id)
			nk_owned := fmt.aprintf("%s:%s", author_id, nonce)
			s.nonce_index[nk_owned] = msg.id
			existing_by_nonce[msg.client_nonce] = msg.id

			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"INSERT INTO messages (id, seq, workspace_id, channel_id, thread_root_id, also_send_to_channel, author_id, body, client_nonce, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10) ON CONFLICT DO NOTHING",
					{
						msg.id,
						fmt.tprintf("%d", msg.seq),
						msg.workspace_id,
						msg.channel_id,
						nil,
						"false",
						msg.author_id,
						msg.body,
						msg.client_nonce,
						fmt.tprintf("%d", msg.created_at),
					},
				)
			}

			res.messages_imported += 1
			if len(m.reactions) > 0 {
				res.reactions_imported += import_slack_reactions_locked(
					s,
					workspace_id,
					ch.id,
					msg.id,
					msg.created_at,
					requester.id,
					m.reactions,
					&slack_user_map,
					&actor_by_handle,
				)
			}
		}

		// Pass B: Threaded replies
		for m in replies {
			ts := strings.trim_space(m.ts)
			tts := strings.trim_space(m.thread_ts)
			if ts == "" || strings.trim_space(m.text) == "" {
				res.skipped += 1
				continue
			}
			nonce := fmt.tprintf("slack:%s:%s", norm_ch_name, ts)
			if existing_id, dup := existing_by_nonce[nonce]; dup {
				res.skipped += 1
				if em, emok := s.messages[existing_id]; emok && len(m.reactions) > 0 {
					res.reactions_imported += import_slack_reactions_locked(
						s,
						workspace_id,
						ch.id,
						existing_id,
						em.created_at,
						requester.id,
						m.reactions,
						&slack_user_map,
						&actor_by_handle,
					)
				}
				continue
			}

			root_id := ""
			root_nonce := fmt.tprintf("slack:%s:%s", norm_ch_name, tts)
			if rid, rok := existing_by_nonce[root_nonce]; rok {
				if root_msg, mok := s.messages[rid]; mok && root_msg.channel_id == ch.id && root_msg.deleted_at == 0 {
					root_id = rid
				}
			}

			author_id := resolve_slack_actor_locked(s, workspace_id, requester.id, m.user, &slack_user_map, &actor_by_handle)
			if ch.kind == "private" {
				ensure_channel_member_locked(s, workspace_id, ch.id, author_id, "member", now)
			}

			created_at := now
			if secs, _, ok := parse_slack_ts(ts); ok && secs > 0 {
				created_at = secs
			}

			msg := protocol.Message{
				id                   = protocol.new_id("msg"),
				seq                  = s.next_seq,
				workspace_id         = strings.clone(workspace_id),
				channel_id           = strings.clone(ch.id),
				thread_root_id       = strings.clone(root_id),
				also_send_to_channel = false,
				author_id            = strings.clone(author_id),
				body                 = strings.clone(m.text),
				client_nonce         = strings.clone(nonce),
				reply_count          = 0,
				created_at           = created_at,
			}
			s.next_seq += 1
			s.messages[msg.id] = msg
			append(&s.message_order, msg.id)
			nk_owned := fmt.aprintf("%s:%s", author_id, nonce)
			s.nonce_index[nk_owned] = msg.id
			existing_by_nonce[msg.client_nonce] = msg.id

			if root_id != "" {
				root := s.messages[root_id]
				root.reply_count += 1
				if created_at > root.last_reply_at {
					root.last_reply_at = created_at
				}
				s.messages[root_id] = root
			}

			if s.pg != nil {
				_ = pg_exec_checked(
					s.pg,
					"INSERT INTO messages (id, seq, workspace_id, channel_id, thread_root_id, also_send_to_channel, author_id, body, client_nonce, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10) ON CONFLICT DO NOTHING",
					{
						msg.id,
						fmt.tprintf("%d", msg.seq),
						msg.workspace_id,
						msg.channel_id,
						pq.opt_str(msg.thread_root_id),
						"false",
						msg.author_id,
						msg.body,
						msg.client_nonce,
						fmt.tprintf("%d", msg.created_at),
					},
				)
				if root_id != "" {
					root := s.messages[root_id]
					_ = pg_exec_checked(
						s.pg,
						"UPDATE messages SET reply_count = $2, last_reply_at = $3 WHERE id = $1",
						{root_id, fmt.tprintf("%d", root.reply_count), fmt.tprintf("%d", root.last_reply_at)},
					)
				}
			}

			if root_id != "" {
				res.replies_imported += 1
			} else {
				res.messages_imported += 1
			}

			if len(m.reactions) > 0 {
				res.reactions_imported += import_slack_reactions_locked(
					s,
					workspace_id,
					ch.id,
					msg.id,
					msg.created_at,
					requester.id,
					m.reactions,
					&slack_user_map,
					&actor_by_handle,
				)
			}
		}
	}

	return res, ""
}
