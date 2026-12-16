package server

import "core:encoding/json"
import "core:strings"

import "awen:protocol"

@(private)
automation_error_status :: proc(serr: string) -> int {
	if strings.has_prefix(serr, "forbidden") {
		return 403
	}
	if strings.has_suffix(serr, "not found") {
		return 404
	}
	return 400
}

// Handles workspace-scoped automation collection routes:
//   GET  /v1/workspaces/:ws/automations[?agent_actor_id=<id>]
//   POST /v1/workspaces/:ws/automations
@(private)
handle_workspace_automations_route :: proc(
	srv: ^Server,
	req: Http_Request,
	actor: protocol.Actor,
	ws_id: string,
	segs: []string,
) -> Http_Response {
	if len(segs) != 4 {
		return json_error(404, "not found")
	}

	if req.method == "GET" {
		agent_filter := query_param(req.query, "agent_actor_id")
		items, serr := store_list_automations(&srv.store, actor, ws_id, agent_filter)
		if serr != "" {
			return json_error(automation_error_status(serr), serr)
		}
		Resp :: struct {
			automations: []protocol.Agent_Automation `json:"automations"`,
		}
		return json_response(200, Resp{automations = items})
	}

	if req.method == "POST" {
		Body :: struct {
			agent_actor_id: string      `json:"agent_actor_id"`,
			schedule:       string      `json:"schedule"`,
			timezone:       string      `json:"timezone"`,
			channel_id:     string      `json:"channel_id"`,
			prompt:         string      `json:"prompt"`,
			enabled:        Maybe(bool) `json:"enabled"`,
		}
		b: Body
		if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
			return json_error(400, "invalid JSON body")
		}
		is_enabled := true
		if ev, has_ev := b.enabled.?; has_ev {
			is_enabled = ev
		}
		auto, serr := store_create_automation(
			&srv.store,
			actor,
			ws_id,
			b.agent_actor_id,
			b.schedule,
			b.timezone,
			b.channel_id,
			b.prompt,
			is_enabled,
		)
		if serr != "" {
			return json_error(automation_error_status(serr), serr)
		}
		return json_response(201, auto)
	}

	return json_error(404, "not found")
}

// Handles single-automation routes:
//   GET    /v1/automations/:id
//   PATCH  /v1/automations/:id
//   DELETE /v1/automations/:id
//   POST   /v1/automations/:id/run
@(private)
handle_automations_route :: proc(
	srv: ^Server,
	req: Http_Request,
	actor: protocol.Actor,
	segs: []string,
) -> Http_Response {
	if len(segs) < 3 {
		return json_error(404, "not found")
	}
	auto_id := segs[2]

	if len(segs) == 3 && req.method == "GET" {
		auto, serr := store_get_automation(&srv.store, actor, auto_id)
		if serr != "" {
			return json_error(automation_error_status(serr), serr)
		}
		return json_response(200, auto)
	}

	if len(segs) == 3 && req.method == "PATCH" {
		val, perr := json.parse(transmute([]byte)req.body, allocator = context.temp_allocator)
		if perr != .None {
			return json_error(400, "invalid JSON body")
		}
		obj, is_obj := val.(json.Object)
		if !is_obj {
			return json_error(400, "JSON object expected")
		}

		has_schedule := false
		schedule_str := ""
		if sv, ok := obj["schedule"]; ok {
			s, sok := sv.(json.String)
			if !sok {
				return json_error(400, "schedule must be a string")
			}
			has_schedule = true
			schedule_str = s
		}

		has_timezone := false
		timezone_str := ""
		if tv, ok := obj["timezone"]; ok {
			s, sok := tv.(json.String)
			if !sok {
				return json_error(400, "timezone must be a string")
			}
			has_timezone = true
			timezone_str = s
		}

		has_channel := false
		channel_str := ""
		if cv, ok := obj["channel_id"]; ok {
			s, sok := cv.(json.String)
			if !sok {
				return json_error(400, "channel_id must be a string")
			}
			has_channel = true
			channel_str = s
		}

		has_prompt := false
		prompt_str := ""
		if pv, ok := obj["prompt"]; ok {
			s, sok := pv.(json.String)
			if !sok {
				return json_error(400, "prompt must be a string")
			}
			has_prompt = true
			prompt_str = s
		}

		has_enabled := false
		enabled_val := false
		if ev, ok := obj["enabled"]; ok {
			b, bok := ev.(json.Boolean)
			if !bok {
				return json_error(400, "enabled must be a boolean")
			}
			has_enabled = true
			enabled_val = b
		}

		updated, serr := store_update_automation(
			&srv.store,
			actor,
			auto_id,
			has_schedule,
			schedule_str,
			has_timezone,
			timezone_str,
			has_channel,
			channel_str,
			has_prompt,
			prompt_str,
			has_enabled,
			enabled_val,
		)
		if serr != "" {
			return json_error(automation_error_status(serr), serr)
		}
		return json_response(200, updated)
	}

	if len(segs) == 3 && req.method == "DELETE" {
		if serr := store_delete_automation(&srv.store, actor, auto_id); serr != "" {
			return json_error(automation_error_status(serr), serr)
		}
		Ok :: struct {
			ok: bool `json:"ok"`,
		}
		return json_response(200, Ok{ok = true})
	}

	if len(segs) == 4 && segs[3] == "run" && req.method == "POST" {
		updated, evt, serr := store_run_automation_now(&srv.store, actor, auto_id)
		if serr != "" {
			return json_error(automation_error_status(serr), serr)
		}
		hub_broadcast_event_to_actor(&srv.hub, evt, updated.agent_actor_id)
		server_notify_triggers_for_seq(srv, evt.seq)
		Resp :: struct {
			automation: protocol.Agent_Automation `json:"automation"`,
			event:      protocol.Event            `json:"event"`,
		}
		return json_response(200, Resp{automation = updated, event = evt})
	}

	return json_error(404, "not found")
}
