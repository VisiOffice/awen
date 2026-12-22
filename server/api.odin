package server

import "core:encoding/json"
import "core:strconv"
import "core:strings"
import "core:sync"

import "awen:protocol"

Auth_Context :: struct {
	actor:              protocol.Actor,
	user:               protocol.User,
	has_user:           bool,
	session_id:         string,
	device_token_id:    string,
	is_cookie:          bool,
	via_hosted_runtime: bool,
	ok:                 bool,
	err_status:         int,
	err_msg:            string,
}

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

@(private)
resolve_workspace_for_user :: proc(srv: ^Server, user: protocol.User, ws_hint: string) -> (actor: protocol.Actor, ok: bool, status: int, err_msg: string) {
	ws_id := ws_hint
	if ws_id == "" {
		list := store_list_user_workspaces(&srv.store, user.id)
		if len(list) == 0 {
			return {}, false, 403, "no workspace membership"
		}
		ws_id = list[0].id
	}
	wm, act, ws, found := store_get_workspace_member(&srv.store, ws_id, user.id)
	if !found {
		return {}, false, 403, "not a member of workspace"
	}
	if !ensure_org_membership_fresh(srv, user, ws, wm) {
		return {}, false, 403, "organisation membership revoked"
	}
	return act, true, 200, ""
}

// Authenticates either a Bearer token (actor/agent token or native device token)
// OR an HttpOnly browser session cookie (with SameOrigin CSRF protection on unsafe methods).
authenticate_request :: proc(srv: ^Server, req: Http_Request, ws_hint := "", check_csrf := true) -> Auth_Context {
	if rt_ctx, handled := authenticate_runtime_request(srv, req); handled {
		return rt_ctx
	}

	ws_id := ws_hint
	if ws_id == "" {
		if h, ok := req.headers["x-awen-workspace"]; ok && h != "" {
			ws_id = h
		} else if q := query_param(req.query, "workspace_id"); q != "" {
			ws_id = q
		}
	}

	// 1. Bearer token path (AI agents, awen CLI/MCP, local dev, native device tokens).
	token := extract_bearer_token(req)
	if token != "" {
		if strings.has_prefix(token, "awen_dev_") {
			if user, dt, dok := store_authenticate_device_token(&srv.store, token); dok {
				act, aok, st, emsg := resolve_workspace_for_user(srv, user, ws_id)
				if !aok {
					return Auth_Context{user = user, has_user = true, device_token_id = dt.id, ok = false, err_status = st, err_msg = emsg}
				}
				return Auth_Context{actor = act, user = user, has_user = true, device_token_id = dt.id, ok = true}
			}
			return Auth_Context{ok = false, err_status = 401, err_msg = "unauthorized"}
		}

		if actor, aok := store_authenticate(&srv.store, token); aok {
			return Auth_Context{actor = actor, ok = true}
		}
		return Auth_Context{ok = false, err_status = 401, err_msg = "unauthorized"}
	}

	// 2. Host-only HttpOnly browser session cookie path (OIDC redirect flow).
	raw_cookie := get_cookie(req, session_cookie_name(srv.cfg))
	if raw_cookie != "" {
		if check_csrf && req.method != "GET" && req.method != "HEAD" && req.method != "OPTIONS" {
			if !is_same_origin(srv, req) {
				return Auth_Context{ok = false, err_status = 403, err_msg = "cross-origin request forbidden"}
			}
		}
		if sess, user, sok := store_get_session(&srv.store, raw_cookie); sok {
			act, aok, st, emsg := resolve_workspace_for_user(srv, user, ws_id)
			if !aok {
				return Auth_Context{user = user, has_user = true, session_id = sess.id, is_cookie = true, ok = false, err_status = st, err_msg = emsg}
			}
			return Auth_Context{actor = act, user = user, has_user = true, session_id = sess.id, is_cookie = true, ok = true}
		}
	}

	return Auth_Context{ok = false, err_status = 401, err_msg = "unauthorized"}
}

@(private)
infer_workspace_from_path :: proc(srv: ^Server, segs: []string) -> string {
	if len(segs) < 3 || segs[0] != "v1" {
		return ""
	}
	switch segs[1] {
	case "workspaces":
		if segs[2] != "by-slug" {
			return segs[2]
		}
		if len(segs) >= 4 {
			if ws, ok := store_get_workspace_by_slug(&srv.store, segs[3]); ok {
				return ws.id
			}
		}
	case "channels":
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		if ch, ok := srv.store.channels[segs[2]]; ok {
			return ch.workspace_id
		}
	case "messages":
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		if m, ok := srv.store.messages[segs[2]]; ok {
			return m.workspace_id
		}
	case "attachments":
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		if att, ok := srv.store.attachments[segs[2]]; ok {
			return att.workspace_id
		}
	case "me":
		if len(segs) >= 4 && segs[2] == "bookmarks" {
			sync.mutex_lock(&srv.store.mu)
			defer sync.mutex_unlock(&srv.store.mu)
			if m, ok := srv.store.messages[segs[3]]; ok {
				return m.workspace_id
			}
		} else if len(segs) >= 4 && segs[2] == "reminders" {
			sync.mutex_lock(&srv.store.mu)
			defer sync.mutex_unlock(&srv.store.mu)
			if rem, ok := srv.store.reminders[segs[3]]; ok {
				return rem.workspace_id
			}
		} else if len(segs) >= 4 && segs[2] == "scheduled" {
			sync.mutex_lock(&srv.store.mu)
			defer sync.mutex_unlock(&srv.store.mu)
			if sm, ok := srv.store.scheduled_messages[segs[3]]; ok {
				return sm.workspace_id
			}
		} else if len(segs) >= 4 && segs[2] == "stars" {
			sync.mutex_lock(&srv.store.mu)
			defer sync.mutex_unlock(&srv.store.mu)
			if ch, ok := srv.store.channels[segs[3]]; ok {
				return ch.workspace_id
			}
		}
	case "jams":
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		if j, ok := srv.store.jams[segs[2]]; ok {
			return j.workspace_id
		}
	case "agents":
		if segs[2] != "me" {
			sync.mutex_lock(&srv.store.mu)
			defer sync.mutex_unlock(&srv.store.mu)
			if a, ok := srv.store.actors[segs[2]]; ok {
				return a.workspace_id
			}
		}
	case "drafts":
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		if d, ok := srv.store.agent_drafts[segs[2]]; ok {
			return d.workspace_id
		}
	case "automations":
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		if a, ok := srv.store.agent_automations[segs[2]]; ok {
			return a.workspace_id
		}
	case "suggestions":
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		if sg, ok := srv.store.agent_suggestions[segs[2]]; ok {
			return sg.workspace_id
		}
	}
	return ""
}

dispatch_api :: proc(srv: ^Server, req: Http_Request) -> Http_Response {
	if req.method == "OPTIONS" {
		return Http_Response{status = 204, body = ""}
	}

	if strings.has_prefix(req.path, "/auth/") || strings.has_prefix(req.path, "/v1/auth/") {
		if resp, blocked := check_auth_rate_limit(srv, req); blocked {
			return resp
		}
	}

	// --- Suite OIDC / Auth Routes ---
	if req.method == "GET" && req.path == "/auth/login" {
		return handle_auth_login(srv, req, false)
	}
	if req.method == "GET" && req.path == "/auth/signup" {
		return handle_auth_login(srv, req, true)
	}
	if req.method == "GET" && req.path == "/auth/callback" {
		return handle_auth_callback(srv, req)
	}
	if req.method == "POST" && (req.path == "/auth/logout" || req.path == "/api/auth/logout") {
		return handle_auth_logout(srv, req)
	}
	if req.method == "GET" && req.path == "/api/auth/session" {
		return handle_auth_session(srv, req)
	}
	if req.method == "POST" && req.path == "/auth/backchannel-logout" {
		return handle_backchannel_logout(srv, req)
	}
	if req.method == "POST" && req.path == "/auth/native/exchange" {
		return handle_native_exchange(srv, req)
	}

	// --- Public API Routes ---
	if req.method == "GET" && (req.path == "/v1/health" || req.path == "/up") {
		Health :: struct {
			ok:        bool   `json:"ok"`,
			service:   string `json:"service"`,
			version:   string `json:"version"`,
			auth_mode: string `json:"auth_mode"`,
			write_url: string `json:"write_url,omitempty"`,
		}
		return json_response(200, Health{
			ok        = true,
			service   = "awen",
			version   = protocol.VERSION,
			auth_mode = srv.cfg.auth_mode,
			write_url = strings.trim_right(strings.trim_space(srv.cfg.write_url), "/"),
		})
	}

	if req.method == "POST" && req.path == "/v1/auth/bootstrap" {
		if srv.cfg.auth_mode == "oidc" {
			return json_error(403, "local bootstrap is disabled in OIDC mode; sign in via /auth/login")
		}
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

	// LiveKit server webhooks (authenticated via LiveKit HS256 JWT).
	if req.method == "POST" && req.path == "/v1/webhooks/livekit" {
		return handle_livekit_webhook(srv, req)
	}

	// Serve built web SPA for non-API GET routes when AWEN_STATIC_DIR is configured.
	if req.method == "GET" && !strings.has_prefix(req.path, "/v1/") && !strings.has_prefix(req.path, "/auth/") && !strings.has_prefix(req.path, "/api/") {
		if static_resp, ok := serve_static_spa(srv.cfg.static_dir, req.path); ok {
			return static_resp
		}
	}

	segs := split_path(req.path)
	if len(segs) < 2 || segs[0] != "v1" {
		return json_error(404, "not found")
	}

	if segs[1] == "runtime" {
		return handle_runtime_route(srv, req, segs)
	}

	if segs[1] == "integrations" {
		return handle_integrations_route(srv, req, segs)
	}

	if is_runtime_service_transcript_request(srv, req, segs) {
		return handle_runtime_jam_transcript(srv, req, segs[2])
	}

	// Workspace list endpoint works even when a user has 0 workspaces yet!
	if req.method == "GET" && req.path == "/v1/workspaces" {
		auth_ctx := authenticate_request(srv, req, "", check_csrf = false)
		Resp :: struct {
			workspaces: []protocol.Workspace `json:"workspaces"`,
		}
		if auth_ctx.has_user {
			return json_response(200, Resp{workspaces = store_list_user_workspaces(&srv.store, auth_ctx.user.id)})
		}
		if auth_ctx.ok {
			if ws, wok := store_get_workspace(&srv.store, auth_ctx.actor.workspace_id); wok {
				return json_response(200, Resp{workspaces = {ws}})
			}
		}
		return json_error(401, "unauthorized")
	}

	ws_hint := infer_workspace_from_path(srv, segs)
	auth_ctx := authenticate_request(srv, req, ws_hint)
	if !auth_ctx.ok {
		return json_error(auth_ctx.err_status, auth_ctx.err_msg)
	}
	actor := auth_ctx.actor
	is_delete_agent_client := req.method == "DELETE" && len(segs) == 4 && segs[1] == "agents" && segs[3] == "client"
	if !is_delete_agent_client {
		record_agent_client_from_request(srv, req, actor)
	}

	if req.method == "GET" && req.path == "/v1/me" {
		Me_Resp :: struct {
			actor:      protocol.Actor       `json:"actor"`,
			workspace:  protocol.Workspace   `json:"workspace"`,
			workspaces: []protocol.Workspace `json:"workspaces,omitempty"`,
		}
		ws, _ := store_get_workspace(&srv.store, actor.workspace_id)
		ws_list: []protocol.Workspace
		if auth_ctx.has_user {
			ws_list = store_list_user_workspaces(&srv.store, auth_ctx.user.id)
			for w in ws_list {
				if w.id == ws.id {
					ws.role = w.role
					break
				}
			}
		} else {
			ws_list = {ws}
		}
		return json_response(200, Me_Resp{actor = actor, workspace = ws, workspaces = ws_list})
	}

	if req.method == "PATCH" && req.path == "/v1/me/status" {
		Body :: struct {
			status_text:  string `json:"status_text"`,
			status_emoji: string `json:"status_emoji"`,
		}
		b: Body
		if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
			return json_error(400, "invalid JSON body")
		}
		updated, evt, serr := store_update_actor_status(&srv.store, actor, b.status_text, b.status_emoji)
		if serr != "" {
			return json_error(400, serr)
		}
		hub_broadcast_event(&srv.hub, evt)
		return json_response(200, updated)
	}

	if req.method == "GET" && req.path == "/v1/me/notifications" {
		dnd_until, ch_prefs := store_get_notification_prefs(&srv.store, actor)
		Resp :: struct {
			dnd_until: i64                           `json:"dnd_until"`,
			channels:  []protocol.Channel_Notif_Pref `json:"channels"`,
		}
		return json_response(200, Resp{dnd_until = dnd_until, channels = ch_prefs})
	}

	if req.method == "PATCH" && req.path == "/v1/me/dnd" {
		val, perr := json.parse(transmute([]byte)req.body, allocator = context.temp_allocator)
		if perr != .None {
			return json_error(400, "invalid JSON body")
		}
		obj, is_obj := val.(json.Object)
		if !is_obj {
			return json_error(400, "JSON object expected")
		}
		has_dnd := false
		target_until: i64 = 0
		if dv, ok := obj["dnd_until"]; ok {
			if di, iok := dv.(json.Integer); iok {
				has_dnd = true
				target_until = i64(di)
			} else if df, fok := dv.(json.Float); fok {
				has_dnd = true
				target_until = i64(df)
			} else {
				return json_error(400, "dnd_until must be an integer")
			}
		} else if mv, mok := obj["minutes"]; mok {
			mins: i64 = 0
			if mi, iok := mv.(json.Integer); iok {
				has_dnd = true
				mins = i64(mi)
			} else if mf, fok := mv.(json.Float); fok {
				has_dnd = true
				mins = i64(mf)
			} else {
				return json_error(400, "minutes must be an integer")
			}
			if mins > 0 {
				target_until = protocol.now_unix() + mins * 60
			} else {
				target_until = 0
			}
		}
		if !has_dnd {
			return json_error(400, "dnd_until or minutes is required")
		}
		updated, evt, serr := store_set_actor_dnd(&srv.store, actor, target_until)
		if serr != "" {
			return json_error(400, serr)
		}
		hub_broadcast_event(&srv.hub, evt)
		return json_response(200, updated)
	}

	if segs[1] == "me" && len(segs) >= 3 && segs[2] == "push-devices" {
		return handle_push_devices_route(srv, req, auth_ctx, segs)
	}

	if segs[1] == "me" && len(segs) >= 3 && segs[2] == "bookmarks" {
		return handle_bookmarks_route(srv, req, actor, segs)
	}

	if segs[1] == "me" && len(segs) >= 3 && segs[2] == "reminders" {
		return handle_reminders_route(srv, req, actor, segs)
	}

	if segs[1] == "me" && len(segs) >= 3 && segs[2] == "scheduled" {
		return handle_scheduled_route(srv, req, actor, segs)
	}

	if segs[1] == "me" && len(segs) >= 3 && segs[2] == "stars" {
		return handle_stars_route(srv, req, actor, segs)
	}

	if req.method == "POST" && req.path == "/v1/agents/me/status" {
		return handle_agents_me_status(srv, req, actor)
	}

	switch segs[1] {
	case "workspaces":
		return handle_workspaces_route(srv, req, actor, segs)
	case "channels":
		return handle_channels_route(srv, req, actor, segs, auth_ctx.via_hosted_runtime)
	case "messages":
		return handle_messages_route(srv, req, actor, segs, auth_ctx.via_hosted_runtime)
	case "attachments":
		return handle_attachments_route(srv, req, actor, segs)
	case "jams":
		return handle_jams_route(srv, req, actor, segs)
	case "agents":
		return handle_agents_route(srv, req, actor, segs, auth_ctx.via_hosted_runtime)
	case "drafts":
		return handle_drafts_route(srv, req, actor, segs)
	case "automations":
		return handle_automations_route(srv, req, actor, segs)
	case "suggestions":
		return handle_suggestions_route(srv, req, actor, segs)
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
handle_push_devices_route :: proc(srv: ^Server, req: Http_Request, auth_ctx: Auth_Context, segs: []string) -> Http_Response {
	if len(segs) == 3 && req.method == "GET" {
		Resp :: struct {
			devices: []protocol.Push_Device `json:"devices"`,
		}
		return json_response(200, Resp{devices = store_list_push_devices(&srv.store, auth_ctx.actor)})
	}
	if len(segs) == 3 && req.method == "POST" {
		Body :: struct {
			platform:     string `json:"platform"`,
			device_token: string `json:"device_token"`,
			blind_wake:   Maybe(bool) `json:"blind_wake"`,
		}
		b: Body
		if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
			return json_error(400, "invalid JSON body")
		}
		blind := true
		if bv, has_b := b.blind_wake.?; has_b {
			blind = bv
		}
		pd, serr := store_register_push_device(&srv.store, auth_ctx.actor, b.platform, b.device_token, auth_ctx.device_token_id, blind)
		if serr != "" {
			return json_error(400, serr)
		}
		return json_response(201, pd)
	}
	if len(segs) == 4 && req.method == "DELETE" {
		if !store_delete_push_device(&srv.store, auth_ctx.actor, segs[3]) {
			return json_error(404, "push device not found")
		}
		Ok :: struct {
			ok: bool `json:"ok"`,
		}
		return json_response(200, Ok{ok = true})
	}
	return json_error(404, "not found")
}

@(private)
handle_bookmarks_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	if len(segs) == 3 && req.method == "GET" {
		Resp :: struct {
			bookmarks: []protocol.Bookmark_Item `json:"bookmarks"`,
		}
		return json_response(200, Resp{bookmarks = store_list_bookmarks(&srv.store, actor, srv.cfg.s3)})
	}
	if len(segs) == 4 && req.method == "POST" {
		item, serr := store_add_bookmark(&srv.store, actor, segs[3], srv.cfg.s3)
		if serr != "" {
			return json_error(404, serr)
		}
		return json_response(201, item)
	}
	if len(segs) == 4 && req.method == "DELETE" {
		if !store_remove_bookmark(&srv.store, actor, segs[3]) {
			return json_error(404, "bookmark not found")
		}
		Ok :: struct {
			ok: bool `json:"ok"`,
		}
		return json_response(200, Ok{ok = true})
	}
	return json_error(404, "not found")
}

@(private)
handle_reminders_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	if len(segs) == 3 && req.method == "GET" {
		Resp :: struct {
			reminders: []protocol.Reminder `json:"reminders"`,
		}
		return json_response(200, Resp{reminders = store_list_reminders(&srv.store, actor)})
	}
	if len(segs) == 3 && req.method == "POST" {
		Body :: struct {
			channel_id: string `json:"channel_id"`,
			text:       string `json:"text"`,
			remind_at:  i64    `json:"remind_at"`,
		}
		b: Body
		if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
			return json_error(400, "invalid JSON body")
		}
		rem, serr := store_create_reminder(&srv.store, actor, b.channel_id, b.text, b.remind_at)
		if serr != "" {
			return json_error(404 if serr == "channel not found" else 400, serr)
		}
		return json_response(201, rem)
	}
	if len(segs) == 4 && req.method == "DELETE" {
		if !store_delete_reminder(&srv.store, actor, segs[3]) {
			return json_error(404, "reminder not found")
		}
		Ok :: struct {
			ok: bool `json:"ok"`,
		}
		return json_response(200, Ok{ok = true})
	}
	return json_error(404, "not found")
}

@(private)
handle_scheduled_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	if len(segs) == 3 && req.method == "GET" {
		Resp :: struct {
			scheduled_messages: []protocol.Scheduled_Message `json:"scheduled_messages"`,
		}
		return json_response(200, Resp{scheduled_messages = store_list_scheduled_messages(&srv.store, actor)})
	}
	if len(segs) == 4 && req.method == "DELETE" {
		if !store_cancel_scheduled_message(&srv.store, actor, segs[3]) {
			return json_error(404, "scheduled message not found")
		}
		Ok :: struct {
			ok: bool `json:"ok"`,
		}
		return json_response(200, Ok{ok = true})
	}
	return json_error(404, "not found")
}

@(private)
handle_stars_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	if len(segs) == 3 && req.method == "GET" {
		Resp :: struct {
			channel_ids: []string `json:"channel_ids"`,
		}
		return json_response(200, Resp{channel_ids = store_list_starred_channels(&srv.store, actor)})
	}
	if len(segs) == 4 && req.method == "POST" {
		ch_id, serr := store_star_channel(&srv.store, actor, segs[3])
		if serr != "" {
			return json_error(404 if serr == "channel not found" else 500, serr)
		}
		Resp :: struct {
			channel_id: string `json:"channel_id"`,
			starred:    bool   `json:"starred"`,
		}
		return json_response(201, Resp{channel_id = ch_id, starred = true})
	}
	if len(segs) == 4 && req.method == "DELETE" {
		if serr := store_unstar_channel(&srv.store, actor, segs[3]); serr != "" {
			return json_error(500, serr)
		}
		Resp :: struct {
			channel_id: string `json:"channel_id"`,
			starred:    bool   `json:"starred"`,
		}
		return json_response(200, Resp{channel_id = segs[3], starred = false})
	}
	return json_error(404, "not found")
}

@(private)
handle_workspaces_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string) -> Http_Response {
	if len(segs) == 4 && segs[2] == "by-slug" && req.method == "GET" {
		ws, ok := store_get_workspace_by_slug(&srv.store, segs[3])
		if !ok || ws.id != actor.workspace_id {
			return json_error(404, "workspace not found")
		}
		return json_response(200, ws)
	}

	if len(segs) == 3 && req.method == "PATCH" {
		ws_id := segs[2]
		Body :: struct {
			name: string `json:"name"`,
		}
		b: Body
		if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
			return json_error(400, "invalid JSON body")
		}
		ws, evt, serr := store_update_workspace(&srv.store, actor, ws_id, b.name)
		if serr != "" {
			status := 400
			if strings.has_prefix(serr, "forbidden") {
				status = 403
			} else if strings.contains(serr, "not found") {
				status = 404
			}
			return json_error(status, serr)
		}
		hub_broadcast_event(&srv.hub, evt)
		return json_response(200, ws)
	}

	if len(segs) < 4 {
		return json_error(404, "not found")
	}
	ws_id := segs[2]
	resource := segs[3]

	switch resource {
	case "presence":
		if req.method == "GET" && len(segs) == 4 {
			if actor.workspace_id != ws_id {
				return json_error(403, "forbidden")
			}
			Resp :: struct {
				online_actor_ids: []string          `json:"online_actor_ids"`,
				away_actor_ids:   []string          `json:"away_actor_ids,omitempty"`,
				paused_agent_ids: []string          `json:"paused_agent_ids,omitempty"`,
				agent_clients:    map[string]string `json:"agent_clients,omitempty"`,
			}
			paused := make([dynamic]string, context.temp_allocator)
			{
				sync.mutex_lock(&srv.store.mu)
				defer sync.mutex_unlock(&srv.store.mu)
				for id, a in srv.store.actors {
					if a.workspace_id == ws_id && a.kind == "agent" && a.status == "active" && !agent_is_enabled_locked(&srv.store, id) {
						append(&paused, id)
					}
				}
			}
			clients := agent_client_map_for_workspace(&srv.agent_clients, ws_id, context.temp_allocator)
			return json_response(200, Resp{online_actor_ids = hub_online_actor_ids(&srv.hub, ws_id), away_actor_ids = hub_away_actor_ids(&srv.hub, ws_id), paused_agent_ids = paused[:], agent_clients = clients})
		}

	case "me":
		if len(segs) == 5 && segs[4] == "avatar" {
			return handle_my_avatar(srv, req, actor, ws_id)
		}

	case "avatars":
		if req.method == "GET" && len(segs) == 6 {
			return handle_get_avatar(srv, actor, ws_id, segs[4], segs[5])
		}

	case "actors":
		if req.method == "DELETE" && len(segs) == 6 && segs[5] == "avatar" {
			return clear_avatar(srv, actor, ws_id, segs[4])
		}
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
			agent_client_clear_actors(&srv.agent_clients, revoked)
			write_token_cache_invalidate_actors(&srv.write_tokens, revoked)
			Resp :: struct {
				revoked_actor_ids: []string `json:"revoked_actor_ids"`,
			}
			return json_response(200, Resp{revoked_actor_ids = revoked})
		}

	case "agents":
		if req.method == "POST" && len(segs) == 4 {
			return handle_create_agent_request(srv, req, actor, ws_id)
		}

	case "automations":
		return handle_workspace_automations_route(srv, req, actor, ws_id, segs)

	case "nightly-summary":
		return handle_workspace_nightly_summary_route(srv, req, actor, ws_id, segs)

	case "channels":
		if req.method == "GET" && len(segs) == 4 {
			include_archived := false
			if ia := query_param(req.query, "include_archived"); ia == "true" || ia == "1" {
				include_archived = true
			}
			Resp :: struct {
				channels: []protocol.Channel `json:"channels"`,
			}
			return json_response(200, Resp{channels = store_list_channels(&srv.store, actor, ws_id, include_archived = include_archived)})
		}
		if req.method == "POST" && len(segs) == 4 {
			if resp, blocked := check_actor_rate_limit(srv, actor.id, "post", srv.cfg.rate_limit.post_per_min); blocked {
				return resp
			}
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

	case "dms":
		if req.method == "POST" && len(segs) == 4 {
			if resp, blocked := check_actor_rate_limit(srv, actor.id, "post", srv.cfg.rate_limit.post_per_min); blocked {
				return resp
			}
			Body :: struct {
				participant_actor_ids: []string `json:"participant_actor_ids"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			ch, created, evt, serr := store_create_or_get_dm(&srv.store, actor, ws_id, b.participant_actor_ids)
			if serr != "" {
				return json_error(400, serr)
			}
			if created {
				hub_broadcast_event(&srv.hub, evt)
			}
			return json_response(201 if created else 200, ch)
		}

	case "threads":
		if req.method == "GET" && len(segs) == 4 {
			limit := 30
			if s := query_param(req.query, "limit"); s != "" {
				if v, ok := strconv.parse_int(s); ok {
					limit = v
				}
			}
			Resp :: struct {
				threads: []protocol.Thread_Summary `json:"threads"`,
			}
			return json_response(200, Resp{threads = store_list_threads(&srv.store, actor, ws_id, limit, srv.cfg.s3)})
		}

	case "activity":
		if req.method == "GET" && len(segs) == 4 {
			limit := 50
			if s := query_param(req.query, "limit"); s != "" {
				if v, ok := strconv.parse_int(s); ok {
					limit = v
				}
			}
			Resp :: struct {
				items: []protocol.Activity_Item `json:"items"`,
			}
			return json_response(200, Resp{items = store_list_activity(&srv.store, actor, ws_id, limit, srv.cfg.s3)})
		}

	case "search":
		if req.method == "GET" && len(segs) == 4 {
			if resp, blocked := check_actor_rate_limit(srv, actor.id, "search", srv.cfg.rate_limit.search_per_min); blocked {
				return resp
			}
			q := query_param(req.query, "q")
			ch_filter := query_param(req.query, "channel_id")
			Resp :: struct {
				hits: []protocol.Search_Hit `json:"hits"`,
			}
			return json_response(200, Resp{hits = store_search(&srv.store, actor, ws_id, q, ch_filter)})
		}

	case "import":
		if req.method == "POST" && len(segs) == 5 && segs[4] == "slack" {
			payload: protocol.Slack_Import_Request
			if err := json.unmarshal(transmute([]byte)req.body, &payload, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			res, serr := store_import_slack(&srv.store, actor, ws_id, payload)
			if serr != "" {
				status := 400
				if strings.has_prefix(serr, "forbidden") {
					status = 403
				} else if strings.contains(serr, "not found") {
					status = 404
				}
				return json_error(status, serr)
			}
			return json_response(200, res)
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

	case "audit-logs":
		if req.method == "GET" && len(segs) == 4 {
			limit := 100
			if s := query_param(req.query, "limit"); s != "" {
				if v, ok := strconv.parse_int(s); ok {
					limit = v
				}
			}
			entries, serr := store_list_audit_logs(&srv.store, actor, ws_id, limit)
			if serr != "" {
				return json_error(403 if strings.has_prefix(serr, "forbidden") else 400, serr)
			}
			Resp :: struct {
				audit_logs: []protocol.Audit_Log_Entry `json:"audit_logs"`,
			}
			return json_response(200, Resp{audit_logs = entries})
		}

	case "emoji":
		if req.method == "GET" && len(segs) == 4 {
			items, serr := store_list_custom_emoji(&srv.store, actor, ws_id, srv.cfg.s3)
			if serr != "" {
				return json_error(403 if strings.has_prefix(serr, "forbidden") else 400, serr)
			}
			Resp :: struct {
				emoji: []protocol.Custom_Emoji `json:"emoji"`,
			}
			return json_response(200, Resp{emoji = items})
		}
		if req.method == "POST" && len(segs) == 4 {
			Body :: struct {
				shortcode: string `json:"shortcode"`,
				image_url: string `json:"image_url"`,
				filename:  string `json:"filename"`,
				mime_type: string `json:"mime_type"`,
				byte_size: i64    `json:"byte_size"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			res, evt, serr := store_create_custom_emoji(
				&srv.store,
				actor,
				ws_id,
				b.shortcode,
				b.image_url,
				b.filename,
				b.mime_type,
				b.byte_size,
				srv.cfg.s3,
			)
			if serr != "" {
				status := 400
				if strings.has_prefix(serr, "forbidden") {
					status = 403
				} else if strings.has_prefix(serr, "duplicate") {
					status = 409
				} else if strings.has_prefix(serr, "workspace not found") {
					status = 404
				}
				return json_error(status, serr)
			}
			hub_broadcast_event(&srv.hub, evt)
			return json_response(201, res)
		}
		if req.method == "DELETE" && len(segs) == 5 {
			sc := url_decode(segs[4], context.temp_allocator)
			removed, evt, serr := store_delete_custom_emoji(&srv.store, actor, ws_id, sc)
			if serr != "" {
				status := 404
				if strings.has_prefix(serr, "forbidden") {
					status = 403
				}
				return json_error(status, serr)
			}
			hub_broadcast_event(&srv.hub, evt)
			Del_Resp :: struct {
				ok:           bool   `json:"ok"`,
				id:           string `json:"id"`,
				workspace_id: string `json:"workspace_id"`,
				shortcode:    string `json:"shortcode"`,
			}
			return json_response(
				200,
				Del_Resp{
					ok           = true,
					id           = removed.id,
					workspace_id = removed.workspace_id,
					shortcode    = removed.shortcode,
				},
			)
		}
	}

	return json_error(404, "not found")
}

@(private)
handle_channels_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string, via_hosted_runtime := false) -> Http_Response {
	if len(segs) < 3 {
		return json_error(404, "not found")
	}
	ch_id := segs[2]
	if len(segs) == 3 && req.method == "PATCH" {
		val, perr := json.parse(transmute([]byte)req.body, allocator = context.temp_allocator)
		if perr != .None {
			return json_error(400, "invalid JSON body")
		}
		obj, is_obj := val.(json.Object)
		if !is_obj {
			return json_error(400, "JSON object expected")
		}
		has_name := false
		name_str := ""
		if nv, ok := obj["name"]; ok {
			if ns, sok := nv.(json.String); sok {
				has_name = true
				name_str = ns
			}
		}
		has_topic := false
		topic_str := ""
		if tv, ok := obj["topic"]; ok {
			if ts, sok := tv.(json.String); sok {
				has_topic = true
				topic_str = ts
			}
		}
		has_archived := false
		archived_val := false
		if av, ok := obj["archived"]; ok {
			if ab, bok := av.(json.Boolean); bok {
				has_archived = true
				archived_val = ab
			}
		}
		ch, evt, serr := store_update_channel(&srv.store, actor, ch_id, has_name, name_str, has_topic, topic_str, has_archived, archived_val)
		if serr != "" {
			return json_error(400 if strings.has_prefix(serr, "cannot") || strings.has_prefix(serr, "channel name") else 404, serr)
		}
		hub_broadcast_event(&srv.hub, evt)
		return json_response(200, ch)
	}
	if len(segs) < 4 {
		return json_error(404, "not found")
	}
	sub := segs[3]

	switch sub {
	case "members":
		if req.method == "GET" && len(segs) == 4 {
			members, serr := store_list_channel_members(&srv.store, actor, ch_id)
			if serr != "" {
				return json_error(404, serr)
			}
			Resp :: struct {
				members: []protocol.Channel_Member_Info `json:"members"`,
			}
			return json_response(200, Resp{members = members})
		}
		if req.method == "POST" && len(segs) == 4 {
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
			server_broadcast_channel_sync_listening_update(srv, ch_id, b.actor_id)
			return json_response(200, evt)
		}
		if req.method == "DELETE" && len(segs) == 5 {
			evt, serr := store_remove_member(&srv.store, actor, ch_id, segs[4])
			if serr != "" {
				status := 404
				if strings.has_prefix(serr, "forbidden") {
					status = 403
				} else if strings.has_prefix(serr, "cannot") {
					status = 400
				}
				return json_error(status, serr)
			}
			hub_broadcast_event(&srv.hub, evt)
			server_broadcast_channel_sync_listening_update(srv, ch_id, segs[4])
			return json_response(200, evt)
		}

	case "pins":
		if req.method == "GET" && len(segs) == 4 {
			pins, serr := store_list_pins(&srv.store, actor, ch_id, srv.cfg.s3)
			if serr != "" {
				return json_error(404, serr)
			}
			Resp :: struct {
				pins: []protocol.Pinned_Item `json:"pins"`,
			}
			return json_response(200, Resp{pins = pins})
		}
		if req.method == "POST" && len(segs) == 5 {
			item, evt, already, serr := store_pin_message(&srv.store, actor, ch_id, segs[4], srv.cfg.s3)
			if serr != "" {
				return json_error(404, serr)
			}
			if !already {
				hub_broadcast_event(&srv.hub, evt)
			}
			return json_response(200 if already else 201, item)
		}
		if req.method == "DELETE" && len(segs) == 5 {
			evt, serr := store_unpin_message(&srv.store, actor, ch_id, segs[4])
			if serr != "" {
				return json_error(404, serr)
			}
			hub_broadcast_event(&srv.hub, evt)
			return json_response(200, evt)
		}

	case "files":
		if req.method == "GET" && len(segs) == 4 {
			files, serr := store_list_channel_files(&srv.store, actor, ch_id, srv.cfg.s3)
			if serr != "" {
				return json_error(404, serr)
			}
			Resp :: struct {
				files: []protocol.Attachment `json:"files"`,
			}
			return json_response(200, Resp{files = files})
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
			around_seq: i64 = 0
			if s := query_param(req.query, "around_seq"); s != "" {
				if v, ok := strconv.parse_i64(s); ok {
					around_seq = v
				}
			}
			limit := 50
			if s := query_param(req.query, "limit"); s != "" {
				if v, ok := strconv.parse_int(s); ok {
					limit = v
				}
			}
			msgs, has_more, serr := store_list_messages(&srv.store, actor, ch_id, thread_root, before_seq, limit, srv.cfg.s3, around_seq = around_seq)
			if serr != "" {
				return json_error(404, serr)
			}
			Resp :: struct {
				messages: []protocol.Message `json:"messages"`,
				has_more: bool               `json:"has_more"`,
			}
			return json_response(200, Resp{messages = msgs, has_more = has_more})
		}
		if req.method == "POST" {
			if resp, blocked := check_actor_rate_limit(srv, actor.id, "post", srv.cfg.rate_limit.post_per_min); blocked {
				return resp
			}
			Body :: struct {
				body:                 string                          `json:"body"`,
				thread_root_id:       string                          `json:"thread_root_id"`,
				also_send_to_channel: bool                            `json:"also_send_to_channel"`,
				client_nonce:         string                          `json:"client_nonce"`,
				attachment_ids:       []string                        `json:"attachment_ids"`,
				proactive:            bool                            `json:"proactive"`,
				external_thread:      Maybe(protocol.External_Thread) `json:"external_thread"`,
				internal:             bool                            `json:"internal"`,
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
				b.also_send_to_channel,
				b.proactive || request_has_proactive_header(req),
				b.external_thread,
				b.internal,
				via_hosted_runtime,
			)
			if serr != "" {
				status := 400
				if strings.has_prefix(serr, "forbidden") {
					status = 403
				} else if strings.has_prefix(serr, "rate_limit") {
					status = 429
				}
				return json_error(status, serr)
			}
			if !dup {
				if via_hosted_runtime {
					audit_runtime_message_post(srv, actor, msg)
				}
				hub_broadcast_event(&srv.hub, evt)
				server_notify_triggers_for_seq(srv, evt.seq)
				push_dispatch_message_wake(srv, msg)
				unfurl_dispatch_message(srv, msg)
			}
			return json_response(200 if dup else 201, msg)
		}

	case "scheduled":
		if req.method == "POST" && len(segs) == 4 {
			Body :: struct {
				body:           string `json:"body"`,
				send_at:        i64    `json:"send_at"`,
				thread_root_id: string `json:"thread_root_id"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			sm, serr := store_create_scheduled_message(&srv.store, actor, ch_id, b.body, b.thread_root_id, b.send_at)
			if serr != "" {
				return json_error(404 if serr == "channel not found" else 400, serr)
			}
			return json_response(201, sm)
		}

	case "drafts":
		if req.method == "GET" && len(segs) == 4 {
			drafts, serr := store_list_channel_drafts(&srv.store, actor, ch_id)
			if serr != "" {
				return json_error(draft_error_status(serr), serr)
			}
			Resp :: struct {
				drafts: []protocol.Agent_Draft `json:"drafts"`,
			}
			return json_response(200, Resp{drafts = drafts})
		}

	case "suggestions":
		if req.method == "GET" && len(segs) == 4 {
			sugs, exp_evts, serr := store_list_channel_suggestions(&srv.store, actor, ch_id)
			for exp_evt in exp_evts {
				hub_broadcast_event_to_channel_members(srv, exp_evt)
			}
			if serr != "" {
				return json_error(suggestion_error_status(serr), serr)
			}
			Resp :: struct {
				suggestions: []protocol.Agent_Suggestion `json:"suggestions"`,
			}
			return json_response(200, Resp{suggestions = sugs})
		}

	case "uploads":
		if req.method == "POST" {
			if resp, blocked := check_actor_rate_limit(srv, actor.id, "upload", srv.cfg.rate_limit.upload_per_min); blocked {
				return resp
			}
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
			res, serr := store_create_upload(
				&srv.store,
				actor,
				ch_id,
				b.filename,
				b.mime_type,
				b.byte_size,
				b.width,
				b.height,
				srv.cfg.s3,
				srv.cfg.max_upload_bytes,
			)
			if serr != "" {
				status := 400
				if serr == "file exceeds maximum upload size" || serr == "workspace storage quota exceeded" {
					status = 413
				} else if serr == "channel not found" {
					status = 404
				}
				return json_error(status, serr)
			}
			return json_response(201, res)
		}

	case "typing":
		if req.method == "POST" {
			Body :: struct {
				thread_root_id: string `json:"thread_root_id"`,
				label:          string `json:"label"`,
			}
			b: Body
			trimmed_body := strings.trim_space(req.body)
			if trimmed_body != "" {
				if err := json.unmarshal(transmute([]byte)trimmed_body, &b, allocator = context.temp_allocator); err != nil {
					return json_error(400, "invalid JSON body")
				}
			}
			code, serr := server_send_typing(srv, actor, ch_id, b.thread_root_id, b.label)
			if serr != "" {
				return json_error(code, serr)
			}
			Ok :: struct {
				ok: bool `json:"ok"`,
			}
			return json_response(200, Ok{ok = true})
		}

	case "agent-statuses":
		if req.method == "GET" && len(segs) == 4 {
			statuses, code, serr := server_list_channel_agent_statuses(srv, actor, ch_id)
			if serr != "" {
				return json_error(code, serr)
			}
			Resp :: struct {
				statuses: []protocol.Agent_Status `json:"statuses"`,
			}
			return json_response(200, Resp{statuses = statuses})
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

	case "notifications":
		if req.method == "PUT" && len(segs) == 4 {
			Body :: struct {
				level: string `json:"level"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			pref, serr := store_set_channel_notification_pref(&srv.store, actor, ch_id, b.level)
			if serr != "" {
				return json_error(404 if serr == "channel not found" else 400, serr)
			}
			return json_response(200, pref)
		}

	case "jams":
		if req.method == "GET" {
			jam, found, serr := store_get_active_jam(&srv.store, actor, ch_id)
			if serr != "" {
				return json_error(403 if strings.has_prefix(serr, "forbidden") else 404, serr)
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
			if via_hosted_runtime {
				audit_runtime_jam_start(srv, actor, jam, created)
			}
			if created {
				hub_broadcast_event_to_channel_members(srv, evt)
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
handle_messages_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string, via_hosted_runtime := false) -> Http_Response {
	if len(segs) < 3 {
		return json_error(404, "not found")
	}
	msg_id := segs[2]

	if len(segs) == 3 && req.method == "PATCH" {
		val, perr := json.parse(transmute([]byte)req.body, allocator = context.temp_allocator)
		if perr != .None {
			return json_error(400, "invalid JSON body")
		}
		obj, is_obj := val.(json.Object)
		if !is_obj {
			return json_error(400, "JSON object expected")
		}
		has_body := false
		if bv, ok := obj["body"]; ok {
			if _, is_str := bv.(json.String); !is_str {
				return json_error(400, "body must be a string")
			}
			has_body = true
		}
		has_ext := false
		if ev, ok := obj["external_thread"]; ok {
			if _, is_ext_obj := ev.(json.Object); !is_ext_obj {
				return json_error(400, "external_thread must be an object")
			}
			has_ext = true
		}
		if !has_body && !has_ext {
			return json_error(400, "body or external_thread is required")
		}
		Body :: struct {
			body:            string                          `json:"body"`,
			external_thread: Maybe(protocol.External_Thread) `json:"external_thread"`,
		}
		b: Body
		if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
			return json_error(400, "invalid JSON body")
		}
		ext_val: protocol.External_Thread
		if has_ext {
			ev, eok := b.external_thread.?
			if !eok {
				return json_error(400, "invalid external_thread")
			}
			ext_val = ev
		}
		msg, evt, serr := store_edit_message(&srv.store, actor, msg_id, b.body, has_body, has_ext, ext_val, srv.cfg.s3, via_hosted_runtime)
		if serr != "" {
			status := 400
			if strings.has_prefix(serr, "forbidden") {
				status = 403
			} else if serr == "message not found" {
				status = 404
			}
			return json_error(status, serr)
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
		if resp, blocked := check_actor_rate_limit(srv, actor.id, "post", srv.cfg.rate_limit.post_per_min); blocked {
			return resp
		}
		Body :: struct {
			emoji: string `json:"emoji"`,
		}
		b: Body
		if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
			return json_error(400, "invalid JSON body")
		}
		rx, evt, already, serr := store_add_reaction(&srv.store, actor, msg_id, b.emoji)
		if serr != "" {
			return json_error(400, serr)
		}
		if !already {
			if via_hosted_runtime {
				audit_runtime_reaction_add(srv, actor, msg_id, b.emoji)
			}
			hub_broadcast_event(&srv.hub, evt)
			server_notify_triggers_for_seq(srv, evt.seq)
		}
		return json_response(200 if already else 201, rx)
	}

	if len(segs) == 5 && segs[3] == "reactions" && req.method == "DELETE" {
		emoji := url_decode(segs[4], context.temp_allocator)
		evt, serr := store_remove_reaction(&srv.store, actor, msg_id, emoji)
		if serr != "" {
			return json_error(404, serr)
		}
		hub_broadcast_event(&srv.hub, evt)
		server_notify_triggers_for_seq(srv, evt.seq)
		return json_response(200, evt)
	}

	if len(segs) == 4 && segs[3] == "unfurls" && req.method == "DELETE" {
		evt, serr := store_dismiss_message_unfurls(&srv.store, actor, msg_id)
		if serr != "" {
			return json_error(403 if strings.has_prefix(serr, "forbidden") else 404, serr)
		}
		hub_broadcast_event(&srv.hub, evt)
		return json_response(200, evt)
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
			hub_broadcast_event_to_channel_members(srv, evt)
			server_notify_triggers_for_seq(srv, evt.seq)
			return json_response(200, jam)
		}
	case "transcripts":
		if req.method == "GET" {
			items, serr := store_list_jam_transcripts(&srv.store, actor, jam_id)
			if serr != "" {
				return json_error(403 if strings.has_prefix(serr, "forbidden") else 404, serr)
			}
			Resp :: struct {
				transcripts: []protocol.Jam_Transcript `json:"transcripts"`,
			}
			return json_response(200, Resp{transcripts = items})
		}
		if req.method == "POST" {
			Body :: struct {
				speaker_actor_id: string      `json:"speaker_actor_id"`,
				speaker_label:    string      `json:"speaker_label"`,
				text:             string      `json:"text"`,
				start_ms:         i64         `json:"start_ms"`,
				end_ms:           i64         `json:"end_ms"`,
				is_final:         Maybe(bool) `json:"is_final"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			is_final := b.is_final.? or_else true
			tr, evt, member_ids, restrict, status, serr := store_add_jam_transcript_actor(
				&srv.store,
				actor,
				jam_id,
				b.speaker_actor_id,
				b.speaker_label,
				b.text,
				b.start_ms,
				b.end_ms,
				is_final,
			)
			if serr != "" {
				return json_error(status, serr)
			}
			if !is_final {
				hub_broadcast_interim_transcript(&srv.hub, tr, actor.id, member_ids, restrict)
				return json_response(200, tr)
			}
			hub_broadcast_event_to_channel_members(srv, evt)
			server_notify_triggers_for_seq(srv, evt.seq)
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
	case "room_started":
		if jam, found := store_find_active_jam_by_room(&srv.store, wh.room.name); found {
			hub_broadcast_ephemeral_to_channel_members(srv, jam.workspace_id, jam.channel_id, wh.event, jam.started_by)
		}
	case "room_finished":
		if _, evt, found := store_end_jam_by_room(&srv.store, wh.room.name); found {
			hub_broadcast_event_to_channel_members(srv, evt)
			server_notify_triggers_for_seq(srv, evt.seq)
		}
	case "participant_joined", "participant_left":
		if jam, found := store_find_active_jam_by_room(&srv.store, wh.room.name); found {
			store_record_jam_participant(&srv.store, jam.id, wh.participant.identity)
			hub_broadcast_ephemeral_to_channel_members(srv, jam.workspace_id, jam.channel_id, wh.event, wh.participant.identity)
		}
	}

	Ok :: struct {
		ok: bool `json:"ok"`,
	}
	return json_response(200, Ok{ok = true})
}
