package server

// Profile pictures.
//
// A picture is uploaded to the server as raw bytes (PUT /v1/workspaces/:ws/me/avatar).
// The server checks the magic bytes, writes the bytes to the same S3/MinIO/R2 bucket
// attachments use, and sets actor.avatar_url to a server-relative path:
//
//     /v1/workspaces/<ws>/avatars/<actor_id>/<avatar_id>
//
// GET on that path needs the same auth as any other /v1 call, checks the caller is in
// the workspace, and returns the bytes. Each upload gets a new avatar_id, so a URL never
// changes content and clients can cache it for good. Actors imported from Slack may carry
// an absolute https avatar_url; those are left alone.

import "core:fmt"
import "core:strings"
import "core:sync"

import "awen:httpclient"
import "awen:protocol"

// Matches MAX_HTTP_BODY_BYTES: the HTTP reader drops anything larger before we see it.
MAX_AVATAR_BYTES :: 2 * 1024 * 1024

// Returns the MIME type for a PNG, JPEG, WebP or GIF by its magic bytes. The
// Content-Type header the client sends is never trusted.
sniff_avatar_image :: proc(data: []byte) -> (mime: string, ok: bool) {
	if len(data) >= 8 &&
	   data[0] == 0x89 && data[1] == 'P' && data[2] == 'N' && data[3] == 'G' &&
	   data[4] == 0x0D && data[5] == 0x0A && data[6] == 0x1A && data[7] == 0x0A {
		return "image/png", true
	}
	if len(data) >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF {
		return "image/jpeg", true
	}
	if len(data) >= 6 &&
	   data[0] == 'G' && data[1] == 'I' && data[2] == 'F' && data[3] == '8' &&
	   (data[4] == '7' || data[4] == '9') && data[5] == 'a' {
		return "image/gif", true
	}
	if len(data) >= 12 &&
	   data[0] == 'R' && data[1] == 'I' && data[2] == 'F' && data[3] == 'F' &&
	   data[8] == 'W' && data[9] == 'E' && data[10] == 'B' && data[11] == 'P' {
		return "image/webp", true
	}
	return "", false
}

avatar_url_path :: proc(workspace_id, actor_id, avatar_id: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({"/v1/workspaces/", workspace_id, "/avatars/", actor_id, "/", avatar_id}, allocator)
}

avatar_object_key :: proc(workspace_id, actor_id, avatar_id: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({workspace_id, "/avatars/", actor_id, "/", avatar_id}, allocator)
}

// Parses a server-relative avatar_url back into its parts. Absolute URLs (Slack
// import) and anything malformed return ok = false.
parse_avatar_url_path :: proc(url: string) -> (workspace_id, actor_id, avatar_id: string, ok: bool) {
	if !strings.has_prefix(url, "/v1/workspaces/") {
		return
	}
	parts := strings.split(url[len("/v1/workspaces/"):], "/", context.temp_allocator)
	if len(parts) != 4 || parts[1] != "avatars" || parts[0] == "" || parts[2] == "" || parts[3] == "" {
		return
	}
	return parts[0], parts[2], parts[3], true
}

// Sets (or, with new_url == "", clears) target_id's avatar_url and appends an
// actor.updated event. requester may change their own picture; a workspace admin or
// owner may only clear someone else's. Returns the previous URL so the caller can
// delete the old object.
store_set_actor_avatar :: proc(
	s: ^Store,
	requester: protocol.Actor,
	workspace_id: string,
	target_id: string,
	new_url: string,
) -> (
	updated: protocol.Actor,
	evt: protocol.Event,
	old_url: string,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if requester.workspace_id != workspace_id {
		return {}, {}, "", "forbidden"
	}
	existing, ok := s.actors[target_id]
	if !ok || existing.workspace_id != workspace_id || existing.status != "active" {
		return {}, {}, "", "actor not found"
	}
	if target_id != requester.id {
		if new_url != "" || !is_workspace_admin_or_owner_locked(s, workspace_id, requester) {
			return {}, {}, "", "forbidden: you can only change your own profile picture"
		}
	}

	if s.pg != nil {
		if perr := pg_exec_checked(s.pg, "UPDATE actors SET avatar_url = $1 WHERE id = $2", {new_url, existing.id}); perr != "" {
			return {}, {}, "", perr
		}
	}

	old_url = strings.clone(existing.avatar_url, context.temp_allocator)
	existing.avatar_url = strings.clone(new_url)
	s.actors[target_id] = existing

	hydrated := hydrate_actor_locked(s, existing)
	evt = append_event_locked(s, workspace_id, "", existing.id, "actor.updated", hydrated)
	return hydrated, evt, old_url, ""
}

// Checks that viewer may load the picture at this path: same workspace, and it is the
// target's current picture (a replaced or removed picture is no longer served).
store_avatar_is_current :: proc(
	s: ^Store,
	viewer: protocol.Actor,
	workspace_id, actor_id, avatar_id: string,
) -> bool {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if viewer.workspace_id != workspace_id {
		return false
	}
	target, ok := s.actors[actor_id]
	if !ok || target.workspace_id != workspace_id {
		return false
	}
	return target.avatar_url == avatar_url_path(workspace_id, actor_id, avatar_id)
}

// Object storage I/O. These run outside the store lock.

avatar_blob_put :: proc(s3_cfg: protocol.S3_Config, object_key: string, data: []byte, mime: string) -> string {
	url := protocol.presign_s3_url(s3_cfg, "PUT", object_key, 300, allocator = context.temp_allocator)
	hdr := strings.concatenate({"Content-Type: ", mime}, context.temp_allocator)
	resp := httpclient.put_bytes(url, data, {hdr}, 30, context.temp_allocator)
	if resp.err != "" {
		return resp.err
	}
	if resp.status < 200 || resp.status >= 300 {
		return fmt.tprintf("object storage returned HTTP %d", resp.status)
	}
	return ""
}

avatar_blob_get :: proc(s3_cfg: protocol.S3_Config, object_key: string) -> (data: []byte, err: string) {
	url := protocol.presign_s3_url(s3_cfg, "GET", object_key, 300, allocator = context.temp_allocator)
	resp := httpclient.get(url, nil, 20, context.temp_allocator, MAX_AVATAR_BYTES + 1024)
	if resp.err != "" {
		return nil, resp.err
	}
	if resp.status < 200 || resp.status >= 300 {
		return nil, fmt.tprintf("object storage returned HTTP %d", resp.status)
	}
	return transmute([]byte)resp.body, ""
}

// Best effort: a leftover object costs a little storage and nothing else.
avatar_blob_delete_for_url :: proc(s3_cfg: protocol.S3_Config, old_url: string) {
	ws, actor_id, avatar_id, ok := parse_avatar_url_path(old_url)
	if !ok || !is_s3_configured(s3_cfg) {
		return
	}
	url := protocol.presign_s3_url(s3_cfg, "DELETE", avatar_object_key(ws, actor_id, avatar_id), 300, allocator = context.temp_allocator)
	_ = httpclient.del(url, nil, 10, context.temp_allocator)
}

AVATAR_CACHE_HEADERS := [?][2]string{{"Cache-Control", "private, max-age=31536000, immutable"}, {"X-Content-Type-Options", "nosniff"}}

@(private)
handle_my_avatar :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, ws_id: string) -> Http_Response {
	switch req.method {
	case "PUT":
		if actor.workspace_id != ws_id {
			return json_error(403, "forbidden")
		}
		if resp, blocked := check_actor_rate_limit(srv, actor.id, "upload", srv.cfg.rate_limit.upload_per_min); blocked {
			return resp
		}
		data := transmute([]byte)req.body
		if len(data) == 0 {
			return json_error(400, "image body is required")
		}
		if len(data) > MAX_AVATAR_BYTES {
			return json_error(413, "profile picture exceeds 2 MB limit")
		}
		mime, ok := sniff_avatar_image(data)
		if !ok {
			return json_error(400, "profile picture must be a PNG, JPEG, WebP or GIF image")
		}
		if !is_s3_configured(srv.cfg.s3) {
			return json_error(503, "object storage is not configured")
		}
		avatar_id := protocol.new_id("avt", context.temp_allocator)
		if perr := avatar_blob_put(srv.cfg.s3, avatar_object_key(ws_id, actor.id, avatar_id), data, mime); perr != "" {
			return json_error(502, strings.concatenate({"could not store profile picture: ", perr}, context.temp_allocator))
		}
		updated, evt, old_url, serr := store_set_actor_avatar(&srv.store, actor, ws_id, actor.id, avatar_url_path(ws_id, actor.id, avatar_id))
		if serr != "" {
			return json_error(403 if strings.has_prefix(serr, "forbidden") else 400, serr)
		}
		hub_broadcast_event(&srv.hub, evt)
		avatar_blob_delete_for_url(srv.cfg.s3, old_url)
		return json_response(200, updated)

	case "DELETE":
		return clear_avatar(srv, actor, ws_id, actor.id)
	}
	return json_error(404, "not found")
}

@(private)
clear_avatar :: proc(srv: ^Server, actor: protocol.Actor, ws_id, target_id: string) -> Http_Response {
	updated, evt, old_url, serr := store_set_actor_avatar(&srv.store, actor, ws_id, target_id, "")
	if serr != "" {
		return json_error(403 if strings.has_prefix(serr, "forbidden") else 404, serr)
	}
	hub_broadcast_event(&srv.hub, evt)
	avatar_blob_delete_for_url(srv.cfg.s3, old_url)
	return json_response(200, updated)
}

@(private)
handle_get_avatar :: proc(srv: ^Server, actor: protocol.Actor, ws_id, target_id, avatar_id: string) -> Http_Response {
	if !store_avatar_is_current(&srv.store, actor, ws_id, target_id, avatar_id) {
		return json_error(404, "avatar not found")
	}
	data, err := avatar_blob_get(srv.cfg.s3, avatar_object_key(ws_id, target_id, avatar_id))
	if err != "" {
		return json_error(502, "could not load profile picture")
	}
	mime, ok := sniff_avatar_image(data)
	if !ok {
		return json_error(502, "stored profile picture is not an image")
	}
	return Http_Response{status = 200, content_type = mime, body = string(data), headers = AVATAR_CACHE_HEADERS[:]}
}
