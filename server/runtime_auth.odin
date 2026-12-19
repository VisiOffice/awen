package server

import "core:crypto"
import "core:crypto/hash"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:protocol"

// Hosted agent runtime service impersonation (#53).
//
// V1 uses a single server-wide `AWEN_RUNTIME_SECRET` with workspace scoping taken from
// the target agent actor (and validated against `X-Awen-Workspace` when supplied).
// Per-workspace rotatable secrets are planned as a follow-up.
//
// Requests bearing `Authorization: Bearer <AWEN_RUNTIME_SECRET>` + `X-Awen-Act-As: <agent_id>`
// authenticate AS that agent strictly when:
//   - target actor exists with `kind == "agent"` and `status == "active"` (and owner active if owned)
//   - target agent's profile has `runtime == "hosted"` and `enabled == true`
// Otherwise rejected with 403. Normal bearer tokens and cookies can never use `X-Awen-Act-As`.

Runtime_Agent_Entry :: struct {
	actor:   protocol.Actor         `json:"actor"`,
	profile: protocol.Agent_Profile `json:"profile"`,
}

@(private)
get_header_ci :: proc(req: Http_Request, lower_name: string) -> (val: string, ok: bool) {
	if v, found := req.headers[lower_name]; found {
		return v, true
	}
	for k, v in req.headers {
		if strings.equal_fold(k, lower_name) {
			return v, true
		}
	}
	return "", false
}

// Extracts Bearer token strictly from the `Authorization` header (never from URL query params).
@(private)
extract_authorization_bearer :: proc(req: Http_Request) -> string {
	auth, ok := get_header_ci(req, "authorization")
	if !ok {
		return ""
	}
	if strings.has_prefix(auth, "Bearer ") || strings.has_prefix(auth, "bearer ") {
		return strings.trim_space(auth[7:])
	}
	return ""
}

// Constant-time comparison of the runtime secret using fixed-length SHA-256 digests so
// neither secret contents nor secret length leak via timing.
runtime_secret_matches :: proc(provided, configured: string) -> bool {
	if configured == "" || provided == "" {
		return false
	}
	d_provided: [32]byte
	d_configured: [32]byte
	hash.hash_string_to_buffer(.SHA256, provided, d_provided[:])
	hash.hash_string_to_buffer(.SHA256, configured, d_configured[:])
	return crypto.compare_constant_time(d_provided[:], d_configured[:]) == 1
}

// Validates that `target_actor_id` is eligible for hosted-runtime impersonation.
store_resolve_runtime_impersonation :: proc(
	s: ^Store,
	target_actor_id: string,
	workspace_hint := "",
	allocator := context.temp_allocator,
) -> (
	actor: protocol.Actor,
	err_msg: string,
) {
	clean_id := strings.trim_space(target_actor_id)
	if clean_id == "" {
		return {}, "forbidden: X-Awen-Act-As agent actor id is required"
	}

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	target, ok := s.actors[clean_id]
	if !ok {
		return {}, "forbidden: impersonation target not found"
	}
	if target.kind != "agent" {
		return {}, "forbidden: runtime impersonation is limited to agent actors"
	}
	if target.status != "active" {
		return {}, "forbidden: target agent is not active"
	}
	if target.owner_actor_id != "" {
		owner, ook := s.actors[target.owner_actor_id]
		if !ook || owner.status != "active" {
			return {}, "forbidden: target agent owner is not active"
		}
	}
	if workspace_hint != "" && target.workspace_id != workspace_hint {
		return {}, "forbidden: target agent does not belong to requested workspace"
	}

	prof, pok := agent_profile_get_locked(s, target.id, context.temp_allocator)
	if !pok || prof.runtime != "hosted" {
		return {}, "forbidden: target agent runtime is not hosted"
	}
	if !prof.enabled {
		return {}, "forbidden: target agent is paused"
	}

	_ = allocator
	return target, ""
}

// Lists active, hosted, enabled agents (optionally filtered to `workspace_id`).
store_list_runtime_hosted_agents :: proc(
	s: ^Store,
	workspace_id := "",
	allocator := context.temp_allocator,
) -> []Runtime_Agent_Entry {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	out := make([dynamic]Runtime_Agent_Entry, 0, 8, allocator)
	for _, a in s.actors {
		if a.kind != "agent" || a.status != "active" {
			continue
		}
		if workspace_id != "" && a.workspace_id != workspace_id {
			continue
		}
		if a.owner_actor_id != "" {
			owner, ook := s.actors[a.owner_actor_id]
			if !ook || owner.status != "active" {
				continue
			}
		}
		prof, pok := agent_profile_get_locked(s, a.id, allocator)
		if !pok || prof.runtime != "hosted" || !prof.enabled {
			continue
		}
		append(&out, Runtime_Agent_Entry{actor = a, profile = prof})
	}

	slice.sort_by(out[:], proc(a, b: Runtime_Agent_Entry) -> bool {
		return a.actor.id < b.actor.id
	})
	return out[:]
}

// Records an audit log entry attributing an impersonated action to the hosted runtime.
store_record_runtime_audit :: proc(
	s: ^Store,
	actor: protocol.Actor,
	action: string,
	target_id: string,
	detail: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	_ = record_audit_log_locked(s, actor.workspace_id, actor.id, action, target_id, detail)
}

@(private)
is_normal_credential :: proc(srv: ^Server, req: Http_Request, bearer_token: string) -> bool {
	if bearer_token != "" {
		if strings.has_prefix(bearer_token, "awen_dev_") {
			if _, _, dok := store_authenticate_device_token(&srv.store, bearer_token); dok {
				return true
			}
		} else if _, aok := store_authenticate(&srv.store, bearer_token); aok {
			return true
		}
	}
	raw_cookie := get_cookie(req, session_cookie_name(srv.cfg))
	if raw_cookie != "" {
		if _, _, sok := store_get_session(&srv.store, raw_cookie); sok {
			return true
		}
	}
	return false
}

// Handles hosted-runtime impersonation auth before normal token/cookie auth.
// Returns `handled = true` when the request used the runtime secret or sent `X-Awen-Act-As`.
authenticate_runtime_request :: proc(srv: ^Server, req: Http_Request) -> (auth_ctx: Auth_Context, handled: bool) {
	raw_act_as, has_act_as := get_header_ci(req, "x-awen-act-as")
	auth_bearer := extract_authorization_bearer(req)

	if runtime_secret_matches(auth_bearer, srv.cfg.runtime_secret) {
		if !has_act_as || strings.trim_space(raw_act_as) == "" {
			return Auth_Context{
				ok         = false,
				err_status = 403,
				err_msg    = "forbidden: X-Awen-Act-As header required for runtime authentication",
			}, true
		}
		explicit_ws := ""
		if ws_hdr, has_ws := get_header_ci(req, "x-awen-workspace"); has_ws {
			explicit_ws = strings.trim_space(ws_hdr)
		}
		target, err_msg := store_resolve_runtime_impersonation(&srv.store, raw_act_as, explicit_ws)
		if err_msg != "" {
			return Auth_Context{ok = false, err_status = 403, err_msg = err_msg}, true
		}
		return Auth_Context{actor = target, via_hosted_runtime = true, ok = true}, true
	}

	if has_act_as {
		if is_normal_credential(srv, req, extract_bearer_token(req)) {
			return Auth_Context{
				ok         = false,
				err_status = 403,
				err_msg    = "forbidden: X-Awen-Act-As cannot be used with a normal token",
			}, true
		}
		return Auth_Context{ok = false, err_status = 401, err_msg = "unauthorized"}, true
	}

	return {}, false
}

// Handles runtime-only endpoints authenticated strictly with `Authorization: Bearer <AWEN_RUNTIME_SECRET>`:
//   GET /v1/runtime/agents[?workspace_id=<ws_id>]
handle_runtime_route :: proc(srv: ^Server, req: Http_Request, segs: []string) -> Http_Response {
	auth_bearer := extract_authorization_bearer(req)
	if auth_bearer == "" {
		return json_error(401, "unauthorized")
	}
	if !runtime_secret_matches(auth_bearer, srv.cfg.runtime_secret) {
		if is_normal_credential(srv, req, auth_bearer) {
			return json_error(403, "forbidden: runtime secret required")
		}
		return json_error(401, "unauthorized")
	}

	if len(segs) == 3 && segs[2] == "agents" && req.method == "GET" {
		ws_filter := strings.trim_space(query_param(req.query, "workspace_id"))
		Resp :: struct {
			agents: []Runtime_Agent_Entry `json:"agents"`,
		}
		return json_response(200, Resp{agents = store_list_runtime_hosted_agents(&srv.store, ws_filter)})
	}

	if len(segs) == 3 && segs[2] == "write-token" && req.method == "POST" {
		return handle_runtime_write_token(srv, req)
	}

	if len(segs) >= 3 && segs[2] == "jams" {
		return handle_runtime_jams_route(srv, req, segs)
	}

	if len(segs) >= 3 && segs[2] == "workspaces" {
		return handle_runtime_workspaces_route(srv, req, segs)
	}

	return json_error(404, "not found")
}

// Helper for recording runtime audit entries on message posts and drafts.
audit_runtime_message_post :: proc(srv: ^Server, actor: protocol.Actor, msg: protocol.Message) {
	detail := ""
	if msg.thread_root_id != "" {
		detail = fmt.tprintf("Posted reply in channel %s thread %s via hosted runtime", msg.channel_id, msg.thread_root_id)
	} else {
		detail = fmt.tprintf("Posted message in channel %s via hosted runtime", msg.channel_id)
	}
	store_record_runtime_audit(&srv.store, actor, "message.created", msg.id, detail)
}

audit_runtime_draft_create :: proc(srv: ^Server, actor: protocol.Actor, draft: protocol.Agent_Draft) {
	detail := ""
	if draft.thread_root_id != "" {
		detail = fmt.tprintf("Created draft in channel %s thread %s via hosted runtime", draft.channel_id, draft.thread_root_id)
	} else {
		detail = fmt.tprintf("Created draft in channel %s via hosted runtime", draft.channel_id)
	}
	store_record_runtime_audit(&srv.store, actor, "agent.draft", draft.id, detail)
}

audit_runtime_reaction_add :: proc(srv: ^Server, actor: protocol.Actor, msg_id: string, emoji: string) {
	detail := fmt.tprintf("Added reaction %q via hosted runtime", emoji)
	store_record_runtime_audit(&srv.store, actor, "reaction.added", msg_id, detail)
}

audit_runtime_jam_start :: proc(srv: ^Server, actor: protocol.Actor, jam: protocol.Jam, created: bool) {
	verb := "Started" if created else "Joined"
	action := "jam.started" if created else "jam.joined"
	detail := fmt.tprintf("%s jam in channel %s via hosted runtime", verb, jam.channel_id)
	store_record_runtime_audit(&srv.store, actor, action, jam.id, detail)
}
