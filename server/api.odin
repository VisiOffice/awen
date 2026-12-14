package server

import "core:encoding/json"
import "core:strconv"
import "core:strings"

import "awen:protocol"

json_response :: proc(status: int, payload: any) -> Http_Response {
	data, err := json.marshal(payload, allocator = context.temp_allocator)
	if err != nil {
		return Http_Response{status = 500, body = `{"error":"json marshal failed"}`}
	}
	return Http_Response{status = status, body = string(data)}
}

json_error :: proc(status: int, message: string) -> Http_Response {
	Err_Body :: struct {
		error: string `json:"error"`,
	}
	return json_response(status, Err_Body{error = message})
}

dispatch_api :: proc(srv: ^Server, req: Http_Request) -> Http_Response {
	if req.method == "OPTIONS" {
		return Http_Response{status = 204, body = ""}
	}

	// Public endpoints.
	if req.method == "GET" && req.path == "/v1/health" {
		Health :: struct {
			ok:      bool   `json:"ok"`,
			service: string `json:"service"`,
			version: string `json:"version"`,
		}
		return json_response(200, Health{ok = true, service = "awen", version = protocol.VERSION})
	}

	if req.method == "POST" && req.path == "/v1/auth/bootstrap" {
		Body :: struct {
			slug:           string `json:"slug"`,
			workspace_name: string `json:"workspace_name"`,
			handle:         string `json:"handle"`,
			display_name:   string `json:"display_name"`,
		}
		b: Body
		if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
			return json_error(400, "invalid JSON body")
		}
		res, serr := store_bootstrap(&srv.store, b.slug, b.workspace_name, b.handle, b.display_name)
		if serr != "" {
			return json_error(400, serr)
		}
		return json_response(201, res)
	}

	// LiveKit server webhooks (authenticated via LiveKit HS256 JWT in Authorization header).
	if req.method == "POST" && req.path == "/v1/webhooks/livekit" {
		return handle_livekit_webhook(srv, req)
	}

	// Authenticated routes.
	token := extract_bearer_token(req)
	actor, authed := store_authenticate(&srv.store, token)
	if !authed {
		return json_error(401, "unauthorized")
	}

	if req.method == "GET" && req.path == "/v1/me" {
		Me_Resp :: struct {
			actor:     protocol.Actor     `json:"actor"`,
			workspace: protocol.Workspace `json:"workspace"`,
		}
		ws, _ := store_get_workspace(&srv.store, actor.workspace_id)
		return json_response(200, Me_Resp{actor = actor, workspace = ws})
	}

	segs := split_path(req.path)
	if len(segs) < 2 || segs[0] != "v1" {
		return json_error(404, "not found")
	}

	switch segs[1] {
	case "workspaces":
		return handle_workspaces_route(srv, req, actor, segs)
	case "channels":
		return handle_channels_route(srv, req, actor, segs)
	case "messages":
		return handle_messages_route(srv, req, actor, segs)
	case "attachments":
		return handle_attachments_route(srv, req, actor, segs)
	case "jams":
		return handle_jams_route(srv, req, actor, segs)
	}

	return json_error(404, "not found")
}

@(private)
split_path :: proc(path: string) -> []string {
	trimmed := strings.trim(path, "/")
	if trimmed == "" {
		return nil
	}
	return strings.split(trimmed, "/", context.temp_allocator)
}

@(private)
handle_workspaces_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	if len(segs) < 4 {
		return json_error(404, "not found")
	}
	ws_id := segs[2]
	resource := segs[3]

	switch resource {
	case "actors":
		if req.method == "GET" && len(segs) == 4 {
			if actor.workspace_id != ws_id {
				return json_error(403, "forbidden")
			}
			Resp :: struct {
				actors: []protocol.Actor `json:"actors"`,
			}
			return json_response(200, Resp{actors = store_list_actors(&srv.store, ws_id)})
		}
		if req.method == "DELETE" && len(segs) == 5 {
			revoked, err := store_revoke_actor(&srv.store, actor, ws_id, segs[4])
			if err != "" {
				return json_error(403 if strings.has_prefix(err, "forbidden") else 404, err)
			}
			hub_disconnect_actors(&srv.hub, revoked)
			Resp :: struct {
				revoked_actor_ids: []string `json:"revoked_actor_ids"`,
			}
			return json_response(200, Resp{revoked_actor_ids = revoked})
		}

	case "agents":
		if req.method == "POST" && len(segs) == 4 {
			Body :: struct {
				handle:       string `json:"handle"`,
				display_name: string `json:"display_name"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			res, serr := store_create_agent(&srv.store, actor, ws_id, b.handle, b.display_name)
			if serr != "" {
				return json_error(403 if strings.has_prefix(serr, "forbidden") else 400, serr)
			}
			return json_response(201, res)
		}

	case "channels":
		if req.method == "GET" && len(segs) == 4 {
			Resp :: struct {
				channels: []protocol.Channel `json:"channels"`,
			}
			return json_response(200, Resp{channels = store_list_channels(&srv.store, actor, ws_id)})
		}
		if req.method == "POST" && len(segs) == 4 {
			Body :: struct {
				kind:  string `json:"kind"`,
				name:  string `json:"name"`,
				topic: string `json:"topic"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			ch, evt, serr := store_create_channel(&srv.store, actor, ws_id, b.kind, b.name, b.topic)
			if serr != "" {
				return json_error(400, serr)
			}
			hub_broadcast_event(&srv.hub, evt)
			return json_response(201, ch)
		}

	case "search":
		if req.method == "GET" && len(segs) == 4 {
			q := query_param(req.query, "q")
			ch_filter := query_param(req.query, "channel_id")
			Resp :: struct {
				hits: []protocol.Search_Hit `json:"hits"`,
			}
			return json_response(200, Resp{hits = store_search(&srv.store, actor, ws_id, q, ch_filter)})
		}

	case "events":
		if req.method == "GET" && len(segs) == 4 {
			after_seq: i64 = 0
			if s := query_param(req.query, "after_seq"); s != "" {
				if v, ok := strconv.parse_i64(s); ok {
					after_seq = v
				}
			}
			limit := 200
			if s := query_param(req.query, "limit"); s != "" {
				if v, ok := strconv.parse_int(s); ok {
					limit = v
				}
			}
			Resp :: struct {
				events: []protocol.Event `json:"events"`,
			}
			return json_response(200, Resp{events = store_list_events(&srv.store, actor, ws_id, after_seq, limit)})
		}
	}

	return json_error(404, "not found")
}

@(private)
handle_channels_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	if len(segs) < 4 {
		return json_error(404, "not found")
	}
	ch_id := segs[2]
	sub := segs[3]

	switch sub {
	case "members":
		if req.method == "POST" {
			Body :: struct {
				actor_id: string `json:"actor_id"`,
				role:     string `json:"role"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			evt, serr := store_add_member(&srv.store, actor, ch_id, b.actor_id, b.role)
			if serr != "" {
				return json_error(400, serr)
			}
			hub_broadcast_event(&srv.hub, evt)
			return json_response(200, evt)
		}

	case "messages":
		if req.method == "GET" {
			thread_root := query_param(req.query, "thread_root_id")
			before_seq: i64 = 0
			if s := query_param(req.query, "before_seq"); s != "" {
				if v, ok := strconv.parse_i64(s); ok {
					before_seq = v
				}
			}
			limit := 50
			if s := query_param(req.query, "limit"); s != "" {
				if v, ok := strconv.parse_int(s); ok {
					limit = v
				}
			}
			msgs, serr := store_list_messages(&srv.store, actor, ch_id, thread_root, before_seq, limit, srv.cfg.s3)
			if serr != "" {
				return json_error(404, serr)
			}
			Resp :: struct {
				messages: []protocol.Message `json:"messages"`,
			}
			return json_response(200, Resp{messages = msgs})
		}
		if req.method == "POST" {
			Body :: struct {
				body:           string   `json:"body"`,
				thread_root_id: string   `json:"thread_root_id"`,
				client_nonce:   string   `json:"client_nonce"`,
				attachment_ids: []string `json:"attachment_ids"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			msg, evt, dup, serr := store_post_message(
				&srv.store,
				actor,
				ch_id,
				b.body,
				b.thread_root_id,
				b.client_nonce,
				b.attachment_ids,
				srv.cfg.s3,
			)
			if serr != "" {
				return json_error(400, serr)
			}
			if !dup {
				hub_broadcast_event(&srv.hub, evt)
			}
			return json_response(200 if dup else 201, msg)
		}

	case "uploads":
		if req.method == "POST" {
			Body :: struct {
				filename:  string `json:"filename"`,
				mime_type: string `json:"mime_type"`,
				byte_size: i64    `json:"byte_size"`,
				width:     i32    `json:"width"`,
				height:    i32    `json:"height"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			res, serr := store_create_upload(&srv.store, actor, ch_id, b.filename, b.mime_type, b.byte_size, b.width, b.height, srv.cfg.s3)
			if serr != "" {
				return json_error(400, serr)
			}
			return json_response(201, res)
		}

	case "typing":
		if req.method == "POST" {
			hub_broadcast_ephemeral(&srv.hub, actor.workspace_id, ch_id, "typing", actor.id)
			Ok :: struct {
				ok: bool `json:"ok"`,
			}
			return json_response(200, Ok{ok = true})
		}

	case "read":
		if req.method == "POST" {
			Body :: struct {
				last_read_seq: i64  `json:"last_read_seq"`,
				manual_unread: bool `json:"manual_unread"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			rc, serr := store_update_read_cursor(&srv.store, actor, ch_id, b.last_read_seq, b.manual_unread)
			if serr != "" {
				return json_error(404, serr)
			}
			return json_response(200, rc)
		}

	case "jams":
		if req.method == "GET" {
			jam, found, serr := store_get_active_jam(&srv.store, actor, ch_id)
			if serr != "" {
				return json_error(404, serr)
			}
			Active_Jam_Resp :: struct {
				active: bool         `json:"active"`,
				jam:    protocol.Jam `json:"jam"`,
			}
			return json_response(200, Active_Jam_Resp{active = found, jam = jam})
		}
		if req.method == "POST" {
			Body :: struct {
				title: string `json:"title"`,
			}
			b: Body
			if len(req.body) > 0 {
				_ = json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator)
			}
			jam, created, evt, serr := store_start_or_join_jam(&srv.store, actor, ch_id, b.title)
			if serr != "" {
				return json_error(404, serr)
			}
			if created {
				hub_broadcast_event(&srv.hub, evt)
			}
			lk_token, tok_ok := protocol.mint_livekit_token(
				srv.cfg.livekit_api_key,
				srv.cfg.livekit_api_secret,
				actor.id,
				actor.display_name,
				jam.livekit_room,
				3600,
				context.temp_allocator,
			)
			if !tok_ok {
				return json_error(500, "failed to mint LiveKit token")
			}
			Jam_Join_Resp :: struct {
				jam:         protocol.Jam `json:"jam"`,
				livekit_url: string       `json:"livekit_url"`,
				token:       string       `json:"token"`,
			}
			return json_response(
				201 if created else 200,
				Jam_Join_Resp{jam = jam, livekit_url = srv.cfg.livekit_url, token = lk_token},
			)
		}
	}

	return json_error(404, "not found")
}

@(private)
handle_messages_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	if len(segs) < 3 {
		return json_error(404, "not found")
	}
	msg_id := segs[2]

	if len(segs) == 3 && req.method == "PATCH" {
		Body :: struct {
			body: string `json:"body"`,
		}
		b: Body
		if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
			return json_error(400, "invalid JSON body")
		}
		msg, evt, serr := store_edit_message(&srv.store, actor, msg_id, b.body)
		if serr != "" {
			return json_error(403 if strings.has_prefix(serr, "forbidden") else 404, serr)
		}
		hub_broadcast_event(&srv.hub, evt)
		return json_response(200, msg)
	}

	if len(segs) == 3 && req.method == "DELETE" {
		evt, serr := store_delete_message(&srv.store, actor, msg_id)
		if serr != "" {
			return json_error(403 if strings.has_prefix(serr, "forbidden") else 404, serr)
		}
		hub_broadcast_event(&srv.hub, evt)
		return json_response(200, evt)
	}

	if len(segs) == 4 && segs[3] == "reactions" && req.method == "POST" {
		Body :: struct {
			emoji: string `json:"emoji"`,
		}
		b: Body
		if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
			return json_error(400, "invalid JSON body")
		}
		rx, evt, serr := store_add_reaction(&srv.store, actor, msg_id, b.emoji)
		if serr != "" {
			return json_error(400, serr)
		}
		hub_broadcast_event(&srv.hub, evt)
		return json_response(201, rx)
	}

	return json_error(404, "not found")
}

@(private)
handle_attachments_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	if len(segs) == 3 && req.method == "GET" {
		att, serr := store_get_attachment(&srv.store, actor, segs[2], srv.cfg.s3)
		if serr != "" {
			return json_error(404, serr)
		}
		Resp :: struct {
			attachment:   protocol.Attachment `json:"attachment"`,
			download_url: string              `json:"download_url"`,
		}
		return json_response(200, Resp{attachment = att, download_url = att.download_url})
	}
	return json_error(404, "not found")
}

@(private)
handle_jams_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	if len(segs) < 4 {
		return json_error(404, "not found")
	}
	jam_id := segs[2]
	sub := segs[3]

	switch sub {
	case "end":
		if req.method == "POST" {
			jam, evt, serr := store_end_jam(&srv.store, actor, jam_id)
			if serr != "" {
				return json_error(404, serr)
			}
			hub_broadcast_event(&srv.hub, evt)
			return json_response(200, jam)
		}
	case "transcripts":
		if req.method == "GET" {
			items, serr := store_list_jam_transcripts(&srv.store, actor, jam_id)
			if serr != "" {
				return json_error(404, serr)
			}
			Resp :: struct {
				transcripts: []protocol.Jam_Transcript `json:"transcripts"`,
			}
			return json_response(200, Resp{transcripts = items})
		}
		if req.method == "POST" {
			Body :: struct {
				speaker_actor_id: string `json:"speaker_actor_id"`,
				speaker_label:    string `json:"speaker_label"`,
				text:             string `json:"text"`,
				start_ms:         i64    `json:"start_ms"`,
				end_ms:           i64    `json:"end_ms"`,
				is_final:         bool   `json:"is_final"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			tr, evt, serr := store_add_jam_transcript(
				&srv.store,
				actor,
				jam_id,
				b.speaker_actor_id,
				b.speaker_label,
				b.text,
				b.start_ms,
				b.end_ms,
				b.is_final,
			)
			if serr != "" {
				return json_error(400, serr)
			}
			hub_broadcast_event(&srv.hub, evt)
			return json_response(201, tr)
		}
	}

	return json_error(404, "not found")
}

@(private)
handle_livekit_webhook :: proc(srv: ^Server, req: Http_Request) -> Http_Response {
	auth_raw, has_auth := req.headers["authorization"]
	if !has_auth || auth_raw == "" {
		return json_error(401, "missing LiveKit Authorization JWT")
	}
	jwt := strings.trim_space(auth_raw)
	if strings.has_prefix(jwt, "Bearer ") || strings.has_prefix(jwt, "bearer ") {
		jwt = strings.trim_space(jwt[7:])
	}
	if !protocol.verify_hs256_jwt(jwt, srv.cfg.livekit_api_secret) {
		return json_error(401, "invalid LiveKit webhook signature")
	}

	Lk_Room :: struct {
		name: string `json:"name"`,
	}
	Lk_Participant :: struct {
		identity: string `json:"identity"`,
		name:     string `json:"name"`,
	}
	Lk_Webhook :: struct {
		event:       string         `json:"event"`,
		room:        Lk_Room        `json:"room"`,
		participant: Lk_Participant `json:"participant"`,
	}
	wh: Lk_Webhook
	if err := json.unmarshal(transmute([]byte)req.body, &wh, allocator = context.temp_allocator); err != nil {
		return json_error(400, "invalid LiveKit webhook payload")
	}

	switch wh.event {
	case "room_finished":
		if _, evt, found := store_end_jam_by_room(&srv.store, wh.room.name); found {
			hub_broadcast_event(&srv.hub, evt)
		}
	case "participant_joined", "participant_left":
		if jam, found := store_find_active_jam_by_room(&srv.store, wh.room.name); found {
			hub_broadcast_ephemeral(&srv.hub, jam.workspace_id, jam.channel_id, wh.event, wh.participant.identity)
		}
	}

	Ok :: struct {
		ok: bool `json:"ok"`,
	}
	return json_response(200, Ok{ok = true})
}
