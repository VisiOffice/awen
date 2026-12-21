#+test
package client

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"

import "awen:protocol"

@(test)
test_agent_formatting_and_tools_helpers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	testing.expect_value(t, format_agent_autonomy("on_request"), "Only when asked")
	testing.expect_value(t, format_agent_autonomy("suggest"), "Suggest")
	testing.expect_value(t, format_agent_autonomy("act"), "Act")

	testing.expect_value(t, format_agent_send_mode("draft"), "Draft for approval")
	testing.expect_value(t, format_agent_send_mode("direct"), "Post directly")

	testing.expect_value(t, format_agent_runtime("hosted"), "Hosted runtime")
	testing.expect_value(t, format_agent_runtime("external"), "External (MCP / CLI)")
	testing.expect_value(t, format_agent_runtime("external", "Claude Code"), "Runs on Claude Code")

	testing.expect_value(t, format_agent_status_verb("thinking"), "thinking")
	testing.expect_value(t, format_agent_status_verb("searching"), "searching")
	testing.expect_value(t, format_agent_status_verb("replying"), "replying")
	testing.expect_value(t, format_agent_status_verb("working"), "working")

	// Role summary skips leading blank lines and truncates long lines
	testing.expect_value(t, get_agent_role_summary("\n  \n  Triages customer incidents.\nSecond line."), "Triages customer incidents.")
	short := get_agent_role_summary("A very long instruction line that should be cleanly truncated at max bytes", 20)
	testing.expect(t, strings.has_suffix(short, "…"))
	testing.expect(t, len(short) <= 23)

	// Default allowed tools match server DEFAULT_AGENT_ALLOWED_TOOLS (11 safe tools)
	testing.expect_value(t, len(DEFAULT_AGENT_ALLOWED_TOOLS), 11)
	testing.expect(t, is_default_allowed_tool("read_messages"))
	testing.expect(t, is_default_allowed_tool("create_draft"))
	testing.expect(t, is_default_allowed_tool("create_suggestion"))
	testing.expect(t, is_default_allowed_tool("read_sync_transcript"))
	testing.expect(t, is_default_allowed_tool("search_glossary"))
	testing.expect(t, !is_default_allowed_tool("post_message"))
	testing.expect(t, !is_default_allowed_tool("edit_page"))
	testing.expect(t, !is_default_allowed_tool("save_glossary_term"))

	// nil allowed_tools resolves to safe default set; explicit slice preserves custom set
	def_prof := protocol.Agent_Profile{actor_id = "ag1", allowed_tools = nil}
	eff_def := effective_agent_allowed_tools(def_prof)
	testing.expect_value(t, len(eff_def), 11)

	custom_tools := []string{"read_messages", "post_message"}
	custom_prof := protocol.Agent_Profile{actor_id = "ag1", allowed_tools = custom_tools}
	eff_custom := effective_agent_allowed_tools(custom_prof)
	testing.expect_value(t, len(eff_custom), 2)
	testing.expect_value(t, eff_custom[1], "post_message")
}

@(test)
test_state_ws_agent_status_drafts_suggestions_and_profile :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	st: Client_State
	state_init(&st)
	defer state_destroy(&st)

	// 1. Ephemeral agent.status frames (channel + thread scoped)
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"agent.status","channel_id":"ch1","actor_id":"ag1","state":"searching","detail":"Searching pricing docs","payload":{"actor_id":"ag1","channel_id":"ch1","state":"searching","detail":"Searching pricing docs","updated_at":1000,"expires_at":1060},"ts":1000}`)
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"agent.status","channel_id":"ch1","thread_root_id":"m1","actor_id":"ag2","state":"replying","payload":{"actor_id":"ag2","channel_id":"ch1","thread_root_id":"m1","state":"replying","updated_at":1005,"expires_at":1065},"ts":1005}`)

	ch_statuses := state_active_agent_statuses(&st, "ch1", "", true, 1020)
	testing.expect_value(t, len(ch_statuses), 1)
	testing.expect_value(t, ch_statuses[0].actor_id, "ag1")
	testing.expect_value(t, ch_statuses[0].state, "searching")
	testing.expect_value(t, ch_statuses[0].detail, "Searching pricing docs")

	th_statuses := state_active_agent_statuses(&st, "ch1", "m1", true, 1020)
	testing.expect_value(t, len(th_statuses), 1)
	testing.expect_value(t, th_statuses[0].actor_id, "ag2")
	testing.expect_value(t, th_statuses[0].state, "replying")

	all_statuses := state_active_agent_statuses(&st, "ch1", "", false, 1020)
	testing.expect_value(t, len(all_statuses), 2)

	// Idle clears only the matching (actor, channel, thread) status
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"agent.status","channel_id":"ch1","actor_id":"ag1","state":"idle","ts":1025}`)
	testing.expect_value(t, len(state_active_agent_statuses(&st, "ch1", "", true, 1026)), 0)
	testing.expect_value(t, len(state_active_agent_statuses(&st, "ch1", "m1", true, 1026)), 1)

	// Expiry pruning removes stale status
	testing.expect(t, !state_prune_expired_agent_statuses(&st, 1064))
	testing.expect(t, state_prune_expired_agent_statuses(&st, 1065))
	testing.expect_value(t, len(state_active_agent_statuses(&st, "ch1", "m1", true, 1066)), 0)

	// 2. agent.client_updated ephemeral updates & clears external client name
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"agent.client_updated","actor_id":"ag1","client_name":"Claude Code","ts":1070}`)
	testing.expect_value(t, st.agent_clients_by_id["ag1"], "Claude Code")
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"agent.client_updated","actor_id":"ag1","client_name":"","ts":1075}`)
	_, has_client := st.agent_clients_by_id["ag1"]
	testing.expect(t, !has_client)

	// 3. agent.profile_updated updates profile, toggles paused_agent_ids, and purges live status on pause
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"agent.status","channel_id":"ch1","actor_id":"ag1","state":"thinking","payload":{"actor_id":"ag1","channel_id":"ch1","state":"thinking","updated_at":1100,"expires_at":1160}}`)
	testing.expect_value(t, len(state_active_agent_statuses(&st, "ch1", "", true, 1110)), 1)

	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":10,"id":"e10","workspace_id":"ws1","actor_id":"u1","type":"agent.profile_updated","payload_json":"{\"actor_id\":\"ag1\",\"workspace_id\":\"ws1\",\"instructions\":\"Help with triage\",\"autonomy\":\"suggest\",\"send_mode\":\"draft\",\"runtime\":\"hosted\",\"enabled\":false,\"created_at\":1,\"updated_at\":1115}","created_at":1115}}`)
	testing.expect(t, st.paused_agent_ids["ag1"])
	testing.expect_value(t, st.agent_profiles_by_id["ag1"].instructions, "Help with triage")
	testing.expect_value(t, st.agent_profiles_by_id["ag1"].autonomy, "suggest")
	testing.expect_value(t, len(state_active_agent_statuses(&st, "ch1", "", true, 1116)), 0)

	// Resuming clears paused_agent_ids
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":11,"id":"e11","workspace_id":"ws1","actor_id":"u1","type":"agent.profile_updated","payload_json":"{\"actor_id\":\"ag1\",\"workspace_id\":\"ws1\",\"instructions\":\"Help with triage\",\"autonomy\":\"suggest\",\"send_mode\":\"draft\",\"runtime\":\"hosted\",\"enabled\":true,\"created_at\":1,\"updated_at\":1120}","created_at":1120}}`)
	testing.expect(t, !st.paused_agent_ids["ag1"])

	// 4. agent.draft & agent.draft_resolved
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":12,"id":"e12","workspace_id":"ws1","channel_id":"ch1","actor_id":"ag1","type":"agent.draft","payload_json":"{\"id\":\"dr_2\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"agent_actor_id\":\"ag1\",\"body\":\"Second draft\",\"state\":\"pending\",\"created_at\":200}","created_at":200}}`)
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":13,"id":"e13","workspace_id":"ws1","channel_id":"ch1","actor_id":"ag1","type":"agent.draft","payload_json":"{\"id\":\"dr_1\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"agent_actor_id\":\"ag1\",\"body\":\"First draft\",\"state\":\"pending\",\"created_at\":100}","created_at":100}}`)
	testing.expect_value(t, len(st.drafts_by_channel["ch1"]), 2)
	testing.expect_value(t, st.drafts_by_channel["ch1"][0].id, "dr_1")
	testing.expect_value(t, st.drafts_by_channel["ch1"][1].id, "dr_2")

	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":14,"id":"e14","workspace_id":"ws1","channel_id":"ch1","actor_id":"u1","type":"agent.draft_resolved","payload_json":"{\"id\":\"dr_1\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"agent_actor_id\":\"ag1\",\"body\":\"First draft\",\"state\":\"sent\",\"resolved_by\":\"u1\",\"created_at\":100}","created_at":205}}`)
	testing.expect_value(t, len(st.drafts_by_channel["ch1"]), 1)
	testing.expect_value(t, st.drafts_by_channel["ch1"][0].id, "dr_2")

	// 4b. External draft transitions via agent.draft_updated (pending -> sending -> failed) and voided removal
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":140,"id":"e140","workspace_id":"ws1","channel_id":"ch1","actor_id":"u1","type":"agent.draft_updated","payload_json":"{\"id\":\"dr_2\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"agent_actor_id\":\"ag1\",\"body\":\"Second draft edited\",\"state\":\"sending\",\"delivery_mode\":\"external\",\"edited\":true,\"resolved_by\":\"u1\",\"resolved_at\":210,\"created_at\":200}","created_at":210}}`)
	testing.expect_value(t, len(st.drafts_by_channel["ch1"]), 1)
	testing.expect_value(t, st.drafts_by_channel["ch1"][0].state, "sending")
	testing.expect_value(t, st.drafts_by_channel["ch1"][0].body, "Second draft edited")
	testing.expect_value(t, st.drafts_by_channel["ch1"][0].delivery_mode, "external")
	testing.expect_value(t, st.drafts_by_channel["ch1"][0].edited, true)

	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":141,"id":"e141","workspace_id":"ws1","channel_id":"ch1","actor_id":"ag1","type":"agent.draft_updated","payload_json":"{\"id\":\"dr_2\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"agent_actor_id\":\"ag1\",\"body\":\"Second draft edited\",\"state\":\"failed\",\"delivery_mode\":\"external\",\"delivery_error\":\"SMTP refused\",\"created_at\":200}","created_at":215}}`)
	testing.expect_value(t, len(st.drafts_by_channel["ch1"]), 1)
	testing.expect_value(t, st.drafts_by_channel["ch1"][0].state, "failed")
	testing.expect_value(t, st.drafts_by_channel["ch1"][0].delivery_error, "SMTP refused")

	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":142,"id":"e142","workspace_id":"ws1","channel_id":"ch1","actor_id":"ag1","type":"agent.draft_resolved","payload_json":"{\"id\":\"dr_2\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"agent_actor_id\":\"ag1\",\"body\":\"Second draft edited\",\"state\":\"voided\",\"void_reason\":\"stale\",\"created_at\":200}","created_at":220}}`)
	testing.expect_value(t, len(st.drafts_by_channel["ch1"]), 0)

	// 5. agent.suggestion & agent.suggestion_resolved
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":15,"id":"e15","workspace_id":"ws1","channel_id":"ch1","actor_id":"ag1","type":"agent.suggestion","payload_json":"{\"id\":\"sug_1\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"agent_actor_id\":\"ag1\",\"summary\":\"Summarize Q3 risks\",\"proposed_action\":\"Post summary in #general\",\"state\":\"pending\",\"created_at\":300}","created_at":300}}`)
	testing.expect_value(t, len(st.suggestions_by_channel["ch1"]), 1)
	testing.expect_value(t, st.suggestions_by_channel["ch1"][0].summary, "Summarize Q3 risks")

	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":16,"id":"e16","workspace_id":"ws1","channel_id":"ch1","actor_id":"u1","type":"agent.suggestion_resolved","payload_json":"{\"id\":\"sug_1\",\"workspace_id\":\"ws1\",\"channel_id\":\"ch1\",\"agent_actor_id\":\"ag1\",\"summary\":\"Summarize Q3 risks\",\"proposed_action\":\"Post summary in #general\",\"state\":\"accepted\",\"resolved_by\":\"u1\",\"created_at\":300}","created_at":305}}`)
	testing.expect_value(t, len(st.suggestions_by_channel["ch1"]), 0)

	// 6. Revoking an actor clears live statuses, external client cache, and paused flag cleanly (0 leaks)
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"agent.client_updated","actor_id":"ag1","client_name":"Claude Code","ts":1200}`)
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"agent.status","channel_id":"ch1","actor_id":"ag1","state":"working","payload":{"actor_id":"ag1","channel_id":"ch1","state":"working","updated_at":1200,"expires_at":1260}}`)
	sync.mutex_lock(&st.mu)
	state_clear_revoked_agent_locked(&st, "ag1")
	sync.mutex_unlock(&st.mu)
	testing.expect_value(t, len(state_active_agent_statuses(&st, "ch1", "", true, 1210)), 0)
	_, has_rev_client := st.agent_clients_by_id["ag1"]
	testing.expect(t, !has_rev_client)
	testing.expect(t, !st.paused_agent_ids["ag1"])
}

@(private = "file")
Mock_Agents_HTTP_Server :: struct {
	listen_sock:      net.TCP_Socket,
	bound_port:       int,
	thr:              ^thread.Thread,
	got_create:       bool,
	got_patch:        bool,
	got_send_draft:   bool,
	got_discard:      bool,
	got_accept_sug:   bool,
	got_dismiss_sug:  bool,
	got_auto_create:  bool,
	got_auto_patch:   bool,
	got_auto_delete:  bool,
	got_auto_run:     bool,
}

@(private = "file")
mock_agents_http_loop :: proc(ms: ^Mock_Agents_HTTP_Server) {
	for {
		sock, _, aerr := net.accept_tcp(ms.listen_sock)
		if aerr != nil {
			return
		}
		defer free_all(context.temp_allocator)

		buf: [8192]byte
		n, rerr := net.recv_tcp(sock, buf[:])
		if rerr != nil || n <= 0 {
			net.close(sock)
			continue
		}
		req_str := string(buf[:n])
		first_line := req_str
		if idx := strings.index(req_str, "\r\n"); idx >= 0 {
			first_line = req_str[:idx]
		}
		body := ""
		if sep := strings.index(req_str, "\r\n\r\n"); sep >= 0 {
			body = req_str[sep + 4:]
		}

		resp_status := "200 OK"
		resp_body := "{}"
		if strings.has_prefix(first_line, "GET /v1/workspaces/ws1/presence ") {
			resp_body = `{"online_actor_ids":["u1"],"paused_agent_ids":["ag_paused"],"agent_clients":{"ag1":"Claude Code"}}`
		} else if strings.has_prefix(first_line, "POST /v1/workspaces/ws1/agents ") {
			if strings.contains(body, `"autonomy":"suggest"`) && strings.contains(body, `"send_mode":"draft"`) && strings.contains(body, `"instructions":"Watch alerts"`) {
				sync.atomic_store(&ms.got_create, true)
				resp_status = "201 Created"
				resp_body = `{"actor":{"id":"ag1","workspace_id":"ws1","kind":"agent","handle":"scout","display_name":"Scout","owner_actor_id":"u1","status":"active","created_at":10},"token":"awen_agt_secret123","profile":{"actor_id":"ag1","workspace_id":"ws1","instructions":"Watch alerts","autonomy":"suggest","send_mode":"draft","runtime":"hosted","enabled":true,"daily_turn_budget":null,"allowed_tools":null,"created_at":10,"updated_at":10}}`
			} else {
				resp_status = "400 Bad Request"
				resp_body = `{"error":"missing fields"}`
			}
		} else if strings.has_prefix(first_line, "GET /v1/agents/ag1/profile ") {
			resp_body = `{"actor_id":"ag1","workspace_id":"ws1","instructions":"Watch alerts","model":"anthropic/claude-opus-5-5","autonomy":"suggest","send_mode":"draft","runtime":"hosted","enabled":true,"daily_turn_budget":50,"allowed_tools":["read_messages","search"],"client_name":"Claude Code","created_at":10,"updated_at":20}`
		} else if strings.has_prefix(first_line, "PATCH /v1/agents/ag1/profile ") {
			if strings.contains(body, `"enabled":false`) && strings.contains(body, `"allowed_tools":null`) && strings.contains(body, `"daily_turn_budget":null`) {
				sync.atomic_store(&ms.got_patch, true)
				resp_body = `{"actor_id":"ag1","workspace_id":"ws1","instructions":"Updated role","autonomy":"act","send_mode":"direct","runtime":"hosted","enabled":false,"daily_turn_budget":null,"allowed_tools":null,"created_at":10,"updated_at":30}`
			} else {
				resp_status = "400 Bad Request"
				resp_body = `{"error":"unexpected patch body"}`
			}
		} else if strings.has_prefix(first_line, "GET /v1/channels/ch1/drafts ") {
			resp_body = `{"drafts":[{"id":"dr1","workspace_id":"ws1","channel_id":"ch1","agent_actor_id":"ag1","body":"Draft reply","state":"pending","created_at":100}]}`
		} else if strings.has_prefix(first_line, "POST /v1/drafts/dr1/send ") {
			if strings.contains(body, `"Edited reply"`) {
				sync.atomic_store(&ms.got_send_draft, true)
				resp_body = `{"draft":{"id":"dr1","workspace_id":"ws1","channel_id":"ch1","agent_actor_id":"ag1","body":"Edited reply","state":"edited_sent","resolved_by":"u1","message_id":"m99","created_at":100},"message":{"id":"m99","seq":5,"workspace_id":"ws1","channel_id":"ch1","author_id":"ag1","body":"Edited reply","created_at":101,"approval":{"approved_by":"u1","edited":true,"draft_id":"dr1"}}}`
			} else {
				resp_status = "400 Bad Request"
				resp_body = `{"error":"missing edited body"}`
			}
		} else if strings.has_prefix(first_line, "POST /v1/drafts/dr1/discard ") {
			sync.atomic_store(&ms.got_discard, true)
			resp_body = `{"id":"dr1","workspace_id":"ws1","channel_id":"ch1","agent_actor_id":"ag1","body":"Draft reply","state":"discarded","resolved_by":"u1","created_at":100}`
		} else if strings.has_prefix(first_line, "GET /v1/channels/ch1/suggestions ") {
			resp_body = `{"suggestions":[{"id":"sg1","workspace_id":"ws1","channel_id":"ch1","agent_actor_id":"ag1","summary":"Create incident summary","proposed_action":"Post summary","state":"pending","created_at":200}]}`
		} else if strings.has_prefix(first_line, "POST /v1/suggestions/sg1/accept ") {
			sync.atomic_store(&ms.got_accept_sug, true)
			resp_body = `{"suggestion":{"id":"sg1","workspace_id":"ws1","channel_id":"ch1","agent_actor_id":"ag1","summary":"Create incident summary","proposed_action":"Post summary","state":"accepted","resolved_by":"u1","created_at":200}}`
		} else if strings.has_prefix(first_line, "POST /v1/suggestions/sg1/dismiss ") {
			sync.atomic_store(&ms.got_dismiss_sug, true)
			resp_body = `{"id":"sg1","workspace_id":"ws1","channel_id":"ch1","agent_actor_id":"ag1","summary":"Create incident summary","proposed_action":"Post summary","state":"dismissed","resolved_by":"u1","created_at":200}`
		} else if strings.has_prefix(first_line, "GET /v1/channels/ch1/agent-statuses ") {
			resp_body = `{"statuses":[{"actor_id":"ag1","channel_id":"ch1","state":"searching","detail":"Checking logs","updated_at":500,"expires_at":560}]}`
		} else if strings.has_prefix(first_line, "GET /v1/workspaces/ws1/automations?agent_actor_id=ag1 ") {
			resp_body = `{"automations":[{"id":"auto1","workspace_id":"ws1","agent_actor_id":"ag1","schedule":"0 9 * * 1-5","timezone":"UTC","channel_id":"ch1","prompt":"Daily standup","enabled":true,"next_run_at":900,"created_by":"u1","created_at":10,"updated_at":10}]}`
		} else if strings.has_prefix(first_line, "POST /v1/workspaces/ws1/automations ") {
			sync.atomic_store(&ms.got_auto_create, true)
			resp_status = "201 Created"
			resp_body = `{"id":"auto2","workspace_id":"ws1","agent_actor_id":"ag1","schedule":"@daily","timezone":"UTC","channel_id":"ch1","prompt":"Summary","enabled":true,"next_run_at":1000,"created_by":"u1","created_at":20,"updated_at":20}`
		} else if strings.has_prefix(first_line, "PATCH /v1/automations/auto1 ") {
			sync.atomic_store(&ms.got_auto_patch, true)
			resp_body = `{"id":"auto1","workspace_id":"ws1","agent_actor_id":"ag1","schedule":"0 9 * * 1-5","timezone":"UTC","channel_id":"ch1","prompt":"Daily standup","enabled":false,"next_run_at":900,"created_by":"u1","created_at":10,"updated_at":25}`
		} else if strings.has_prefix(first_line, "DELETE /v1/automations/auto1 ") {
			sync.atomic_store(&ms.got_auto_delete, true)
			resp_body = `{"ok":true}`
		} else if strings.has_prefix(first_line, "POST /v1/automations/auto1/run ") {
			sync.atomic_store(&ms.got_auto_run, true)
			resp_body = `{"automation":{"id":"auto1","workspace_id":"ws1","agent_actor_id":"ag1","schedule":"0 9 * * 1-5","timezone":"UTC","channel_id":"ch1","prompt":"Daily standup","enabled":true,"next_run_at":999,"last_run_at":500,"last_result":"dispatched","created_by":"u1","created_at":10,"updated_at":500},"event":{"seq":1,"id":"e1","workspace_id":"ws1","actor_id":"ag1","type":"agent.automation_due","payload_json":"{}","created_at":500}}`
		} else {
			resp_status = "404 Not Found"
			resp_body = `{"error":"not found"}`
		}

		resp := fmt.tprintf(
			"HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
			resp_status,
			len(resp_body),
			resp_body,
		)
		_ = protocol.send_all(sock, transmute([]byte)resp)
		net.close(sock)
	}
}

@(test)
test_agent_rest_endpoints :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ms := new(Mock_Agents_HTTP_Server)
	defer free(ms)

	sock, berr := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	testing.expect(t, berr == nil, "listen loopback failed")
	ep, _ := net.bound_endpoint(sock)
	ms.listen_sock = sock
	ms.bound_port = ep.port
	ms.thr = thread.create_and_start_with_poly_data(ms, mock_agents_http_loop)
	defer {
		_ = net.shutdown(ms.listen_sock, .Both)
		net.close(ms.listen_sock)
		thread.join(ms.thr)
		thread.destroy(ms.thr)
	}

	api := api_client_init(fmt.tprintf("http://127.0.0.1:%d", ms.bound_port), "awen_dev_tok", "ws1")
	defer api_client_destroy(&api)

	// Presence full
	pres, perr := api_get_presence_full(&api, "ws1", context.temp_allocator)
	testing.expect_value(t, perr, "")
	testing.expect_value(t, len(pres.paused_agent_ids), 1)
	testing.expect_value(t, pres.paused_agent_ids[0], "ag_paused")
	testing.expect_value(t, pres.agent_clients["ag1"], "Claude Code")

	// Create agent full
	created, cerr := api_create_agent_full(&api, "ws1", {
		handle       = "scout",
		display_name = "Scout",
		instructions = "Watch alerts",
		autonomy     = "suggest",
		send_mode    = "draft",
	}, context.temp_allocator)
	testing.expect_value(t, cerr, "")
	testing.expect(t, sync.atomic_load(&ms.got_create))
	testing.expect_value(t, created.actor.id, "ag1")
	testing.expect_value(t, created.token, "awen_agt_secret123")
	testing.expect_value(t, created.profile.autonomy, "suggest")

	// Get & patch profile
	prof, gerr := api_get_agent_profile(&api, "ag1", context.temp_allocator)
	testing.expect_value(t, gerr, "")
	testing.expect_value(t, prof.model, "anthropic/claude-opus-5-5")
	testing.expect_value(t, prof.client_name, "Claude Code")

	patched, uerr := api_update_agent_profile(&api, "ag1", {
		has_instructions       = true,
		instructions           = "Updated role",
		has_enabled            = true,
		enabled                = false,
		has_daily_turn_budget  = true,
		daily_turn_budget_null = true,
		has_allowed_tools      = true,
		allowed_tools_null     = true,
	}, context.temp_allocator)
	testing.expect_value(t, uerr, "")
	testing.expect(t, sync.atomic_load(&ms.got_patch))
	testing.expect(t, !patched.enabled)

	// Drafts
	drafts, derr := api_list_channel_drafts(&api, "ch1", context.temp_allocator)
	testing.expect_value(t, derr, "")
	testing.expect_value(t, len(drafts), 1)
	testing.expect_value(t, drafts[0].body, "Draft reply")

	sent, serr := api_send_draft(&api, "dr1", "Edited reply", true, context.temp_allocator)
	testing.expect_value(t, serr, "")
	testing.expect(t, sync.atomic_load(&ms.got_send_draft))
	appr, has_appr := sent.message.approval.?
	testing.expect(t, has_appr)
	testing.expect_value(t, appr.approved_by, "u1")
	testing.expect(t, appr.edited)

	disc, diserr := api_discard_draft(&api, "dr1", context.temp_allocator)
	testing.expect_value(t, diserr, "")
	testing.expect(t, sync.atomic_load(&ms.got_discard))
	testing.expect_value(t, disc.state, "discarded")

	// Suggestions
	sugs, sgerr := api_list_channel_suggestions(&api, "ch1", context.temp_allocator)
	testing.expect_value(t, sgerr, "")
	testing.expect_value(t, len(sugs), 1)
	testing.expect_value(t, sugs[0].summary, "Create incident summary")

	acc, accerr := api_accept_suggestion(&api, "sg1", context.temp_allocator)
	testing.expect_value(t, accerr, "")
	testing.expect(t, sync.atomic_load(&ms.got_accept_sug))
	testing.expect_value(t, acc.suggestion.state, "accepted")

	dsg, dsgerr := api_dismiss_suggestion(&api, "sg1", context.temp_allocator)
	testing.expect_value(t, dsgerr, "")
	testing.expect(t, sync.atomic_load(&ms.got_dismiss_sug))
	testing.expect_value(t, dsg.state, "dismissed")

	// Channel statuses
	asts, asterr := api_list_channel_agent_statuses(&api, "ch1", context.temp_allocator)
	testing.expect_value(t, asterr, "")
	testing.expect_value(t, len(asts), 1)
	testing.expect_value(t, asts[0].detail, "Checking logs")

	// Automations CRUD + run now
	autos, aerr := api_list_automations(&api, "ws1", "ag1", context.temp_allocator)
	testing.expect_value(t, aerr, "")
	testing.expect_value(t, len(autos), 1)

	ca, caerr := api_create_automation(&api, "ws1", {
		agent_actor_id = "ag1",
		schedule       = "@daily",
		timezone       = "UTC",
		channel_id     = "ch1",
		prompt         = "Summary",
		enabled        = true,
	}, context.temp_allocator)
	testing.expect_value(t, caerr, "")
	testing.expect(t, sync.atomic_load(&ms.got_auto_create))
	testing.expect_value(t, ca.id, "auto2")

	ua, uaerr := api_update_automation(&api, "auto1", {has_enabled = true, enabled = false}, context.temp_allocator)
	testing.expect_value(t, uaerr, "")
	testing.expect(t, sync.atomic_load(&ms.got_auto_patch))
	testing.expect(t, !ua.enabled)

	ra, raerr := api_run_automation_now(&api, "auto1", context.temp_allocator)
	testing.expect_value(t, raerr, "")
	testing.expect(t, sync.atomic_load(&ms.got_auto_run))
	testing.expect_value(t, ra.automation.last_result, "dispatched")

	delerr := api_delete_automation(&api, "auto1")
	testing.expect_value(t, delerr, "")
	testing.expect(t, sync.atomic_load(&ms.got_auto_delete))
}
