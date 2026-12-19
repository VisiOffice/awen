package server

import "awen:protocol"

// Dispatches /v1/agents/:id/<feature> to the feature that owns it. Each agent
// feature (profiles, drafts, status, ...) keeps its handler in its own file.
handle_agents_route :: proc(srv: ^Server, req: Http_Request, actor: protocol.Actor, segs: []string, via_hosted_runtime := false) -> Http_Response {
	if len(segs) >= 4 {
		switch segs[3] {
		case "profile":
			return handle_agent_profile_route(srv, req, actor, segs)
		case "drafts":
			return handle_agent_drafts_route(srv, req, actor, segs, via_hosted_runtime)
		case "triggers":
			return handle_agent_triggers_route(srv, req, actor, segs)
		case "client":
			return handle_agent_client_route(srv, req, actor, segs)
		case "suggestions":
			return handle_agent_suggestions_route(srv, req, actor, segs, via_hosted_runtime)
		case "autonomy", "channels":
			return handle_agent_autonomy_route(srv, req, actor, segs)
		case "write-pages":
			return handle_agent_write_pages_route(srv, req, actor, segs)
		}
	}
	return json_error(404, "not found")
}
