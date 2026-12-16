#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

import "awen:protocol"

@(private = "file")
test_http_call_with_client_hdr :: proc(
	port: int,
	method: string,
	path: string,
	token: string,
	client_hdr: string,
	body: string,
) -> (
	status: int,
	resp_body: string,
	ok: bool,
) {
	sock, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	if derr != nil {
		return 0, "", false
	}
	defer net.close(sock)

	auth_hdr := fmt.tprintf("Authorization: Bearer %s\r\n", token) if token != "" else ""
	extra_hdr := fmt.tprintf("X-Awen-Client: %s\r\n", client_hdr) if client_hdr != "" else ""
	req := fmt.tprintf(
		"%s %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n%s%sContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		method,
		path,
		port,
		auth_hdr,
		extra_hdr,
		len(body),
		body,
	)
	if !protocol.send_all(sock, transmute([]byte)req) {
		return 0, "", false
	}

	raw := make([dynamic]byte, 0, 4096, context.temp_allocator)
	tmp: [4096]byte
	for {
		n, rerr := net.recv_tcp(sock, tmp[:])
		if rerr != nil || n <= 0 {
			break
		}
		append(&raw, ..tmp[:n])
	}
	text := string(raw[:])
	sep := strings.index(text, "\r\n\r\n")
	if sep < 0 {
		return 0, "", false
	}
	first_line_end := strings.index(text, "\r\n")
	parts := strings.split(text[:first_line_end], " ", context.temp_allocator)
	if len(parts) < 2 {
		return 0, "", false
	}
	code, cok := strconv.parse_int(parts[1])
	if !cok {
		return 0, "", false
	}
	return code, text[sep + 4:], true
}

@(test)
test_agent_client_identity_header_endpoint_profile_presence_and_revoke :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	// Bootstrap workspace + human owner
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"ext-agent","workspace_name":"Ext Agent","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)
	ws_id := boot.workspace.id

	// Spawn two external agents
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		boot.token,
		`{"handle":"builder","display_name":"Builder","runtime":"external","send_mode":"direct"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	builder: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &builder, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, builder.profile.runtime, "external")
	testing.expect_value(t, builder.profile.client_name, "")

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		boot.token,
		`{"handle":"helper","display_name":"Helper","runtime":"external"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	helper: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &helper, allocator = context.temp_allocator) == nil)

	// Initially: profile omits client_name and presence omits agent_clients
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/agents/%s/profile", builder.actor.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, !strings.contains(body, `"client_name"`), "empty client_name should be omitted")

	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/presence", ws_id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, !strings.contains(body, `"agent_clients"`), "empty agent_clients should be omitted")

	// Human cannot call POST /v1/agents/me/client and X-Awen-Client on human requests is ignored
	st, _, ok = test_http_call(port, "POST", "/v1/agents/me/client", boot.token, `{"client_name":"Claude Code"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	st, _, ok = test_http_call_with_client_hdr(port, "GET", "/v1/me", boot.token, "HumanBrowser", "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect_value(t, agent_client_get(&srv.agent_clients, boot.actor.id), "")

	// Agent cannot submit empty client_name
	st, _, ok = test_http_call(port, "POST", "/v1/agents/me/client", builder.token, `{"client_name":"   "}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// Agent cannot update another agent's client identity
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/agents/%s/client", helper.actor.id),
		builder.token,
		`{"client_name":"Spoofed"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Agent reports client identity via POST /v1/agents/me/client
	st, body, ok = test_http_call(port, "POST", "/v1/agents/me/client", builder.token, `{"client_name":"Claude Code"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	info: Agent_Client_Info
	testing.expect(t, json.unmarshal(transmute([]byte)body, &info, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, info.actor_id, builder.actor.id)
	testing.expect_value(t, info.client_name, "Claude Code")
	testing.expect(t, info.connected_at > 0)
	testing.expect(t, info.last_seen_at >= info.connected_at)

	// Profile endpoint surfaces client_name
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/agents/%s/profile", builder.actor.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	prof: protocol.Agent_Profile
	testing.expect(t, json.unmarshal(transmute([]byte)body, &prof, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, prof.client_name, "Claude Code")
	testing.expect_value(t, prof.runtime, "external")

	// Presence endpoint surfaces agent_clients
	Presence_Resp :: struct {
		online_actor_ids: []string          `json:"online_actor_ids"`,
		paused_agent_ids: []string          `json:"paused_agent_ids,omitempty"`,
		agent_clients:    map[string]string `json:"agent_clients,omitempty"`,
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/presence", ws_id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	pres: Presence_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &pres, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, pres.agent_clients[builder.actor.id], "Claude Code")

	// PATCH profile preserves client_name
	st, body, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", builder.actor.id),
		boot.token,
		`{"instructions":"Build things carefully."}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	prof = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &prof, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, prof.instructions, "Build things carefully.")
	testing.expect_value(t, prof.client_name, "Claude Code")

	// X-Awen-Client header on trigger poll records/updates client identity
	st, _, ok = test_http_call_with_client_hdr(
		port,
		"GET",
		"/v1/agents/me/triggers?wait=0",
		builder.token,
		"Codex",
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/agents/%s/profile", builder.actor.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	prof = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &prof, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, prof.client_name, "Codex")

	// DELETE /v1/agents/me/client clears it
	st, _, ok = test_http_call(port, "DELETE", "/v1/agents/me/client", builder.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect_value(t, agent_client_get(&srv.agent_clients, builder.actor.id), "")

	// Re-record via header, then revoking the agent clears its client entry
	st, _, ok = test_http_call_with_client_hdr(
		port,
		"GET",
		"/v1/agents/me/triggers?wait=0",
		builder.token,
		"Claude Code",
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect_value(t, agent_client_get(&srv.agent_clients, builder.actor.id), "Claude Code")

	st, _, ok = test_http_call(
		port,
		"DELETE",
		fmt.tprintf("/v1/workspaces/%s/actors/%s", ws_id, builder.actor.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect_value(t, agent_client_get(&srv.agent_clients, builder.actor.id), "")
}

@(test)
test_agent_client_name_sanitization_and_ws_broadcast :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Unit checks on sanitization (C0 + C1 control chars)
	testing.expect_value(t, sanitize_agent_client_name("  Claude Code \r\n\t "), "Claude Code")
	testing.expect_value(t, sanitize_agent_client_name("\x00\x01\x1f\x7f\u0080\u0085\u009f"), "")
	testing.expect_value(t, sanitize_agent_client_name("Claude\u009b Code"), "Claude Code")
	long_raw := strings.repeat("x", 100, context.temp_allocator)
	testing.expect_value(t, len(sanitize_agent_client_name(long_raw)), MAX_AGENT_CLIENT_NAME_CHARS)

	// Integration check on WS broadcast
	srv := new(Server)
	defer free(srv)

	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"ext-ws","workspace_name":"Ext WS","handle":"bob","display_name":"Bob"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"coder","display_name":"Coder","runtime":"external"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	// Connect human WebSocket
	ws_sock := agent_status_dial_ws(t, port, boot.token)
	defer net.close(ws_sock)

	// Agent reports client via X-Awen-Client header -> WS receives agent.client_updated
	st, _, ok = test_http_call_with_client_hdr(
		port,
		"GET",
		"/v1/agents/me/triggers?wait=0",
		agent.token,
		"Claude Code",
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Read frames until we see agent.client_updated
	got_update := false
	for _ in 0 ..< 5 {
		_ = net.set_option(ws_sock, .Receive_Timeout, 500 * time.Millisecond)
		frame, fok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
		if !fok {
			break
		}
		msg := string(frame.payload)
		if strings.contains(msg, `"type":"agent.client_updated"`) {
			testing.expect(t, strings.contains(msg, agent.actor.id))
			testing.expect(t, strings.contains(msg, `"client_name":"Claude Code"`))
			got_update = true
			break
		}
	}
	testing.expect(t, got_update, "expected agent.client_updated WS ephemeral frame")
}

@(test)
test_agent_client_delete_with_header_does_not_rerecord :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"del-hdr","workspace_name":"Del Hdr","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"coder","display_name":"Coder","runtime":"external"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	ws_sock := agent_status_dial_ws(t, port, boot.token)
	defer net.close(ws_sock)

	// Case 1: DELETE with X-Awen-Client when nothing is recorded -> must NOT record or emit WS update.
	st, _, ok = test_http_call_with_client_hdr(port, "DELETE", "/v1/agents/me/client", agent.token, "SpuriousClient", "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect_value(t, agent_client_get(&srv.agent_clients, agent.actor.id), "")

	saw_spurious := false
	for _ in 0 ..< 3 {
		_ = net.set_option(ws_sock, .Receive_Timeout, 150 * time.Millisecond)
		frame, fok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
		if !fok {
			break
		}
		if strings.contains(string(frame.payload), `"type":"agent.client_updated"`) {
			saw_spurious = true
			break
		}
	}
	testing.expect(t, !saw_spurious, "DELETE with X-Awen-Client on empty state must not emit agent.client_updated")

	// Case 2: Record "Claude Code", drain its WS frame, then DELETE with X-Awen-Client: "OtherClient".
	// Should clear cleanly and NEVER broadcast "OtherClient".
	st, _, ok = test_http_call(port, "POST", "/v1/agents/me/client", agent.token, `{"client_name":"Claude Code"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	for _ in 0 ..< 5 {
		_ = net.set_option(ws_sock, .Receive_Timeout, 300 * time.Millisecond)
		frame, fok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
		if !fok {
			break
		}
		if strings.contains(string(frame.payload), `"client_name":"Claude Code"`) {
			break
		}
	}

	st, _, ok = test_http_call_with_client_hdr(port, "DELETE", "/v1/agents/me/client", agent.token, "OtherClient", "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect_value(t, agent_client_get(&srv.agent_clients, agent.actor.id), "")

	saw_other := false
	saw_clear := false
	for _ in 0 ..< 5 {
		_ = net.set_option(ws_sock, .Receive_Timeout, 250 * time.Millisecond)
		frame, fok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
		if !fok {
			break
		}
		msg := string(frame.payload)
		if strings.contains(msg, `"OtherClient"`) {
			saw_other = true
		}
		if strings.contains(msg, `"type":"agent.client_updated"`) && strings.contains(msg, `"client_name":""`) {
			saw_clear = true
		}
	}
	testing.expect(t, !saw_other, "DELETE with X-Awen-Client must not record or broadcast header value")
	testing.expect(t, saw_clear, "DELETE should still broadcast empty client_name clear")
}

@(test)
test_agent_client_ttl_expiry_on_read_and_sweep :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Unit tests on Agent_Client_Tracker TTL eviction on read
	tracker: Agent_Client_Tracker
	agent_client_tracker_init(&tracker, ttl_secs = 60)
	defer agent_client_tracker_destroy(&tracker)

	info, changed, ok := agent_client_record(&tracker, "agt_1", "ws_1", "Claude Code", now_override = 1000)
	testing.expect(t, ok)
	testing.expect(t, changed)
	testing.expect_value(t, info.connected_at, i64(1000))
	testing.expect_value(t, info.last_seen_at, i64(1000))

	// Still valid before TTL expires
	testing.expect_value(t, agent_client_get(&tracker, "agt_1", context.temp_allocator, now_override = 1059), "Claude Code")
	m_before := agent_client_map_for_workspace(&tracker, "ws_1", context.temp_allocator, now_override = 1059)
	testing.expect_value(t, m_before["agt_1"], "Claude Code")

	// Expired at now = 1060 -> agent_client_get returns "" and evicts
	testing.expect_value(t, agent_client_get(&tracker, "agt_1", context.temp_allocator, now_override = 1060), "")
	testing.expect_value(t, len(tracker.entries), 0)

	// Re-record and verify workspace snapshot evicts stale entries on read
	_, changed, ok = agent_client_record(&tracker, "agt_1", "ws_1", "Codex", now_override = 2000)
	testing.expect(t, ok && changed)
	_, _, ok = agent_client_record(&tracker, "agt_2", "ws_1", "Claude Code", now_override = 2040)
	testing.expect(t, ok)

	m_partial := agent_client_map_for_workspace(&tracker, "ws_1", context.temp_allocator, now_override = 2060)
	testing.expect_value(t, len(m_partial), 1)
	testing.expect_value(t, m_partial["agt_2"], "Claude Code")
	testing.expect_value(t, len(tracker.entries), 1)

	// Re-recording an expired entry before eviction treats it as changed and resets connected_at
	info2, changed2, ok2 := agent_client_record(&tracker, "agt_2", "ws_1", "Claude Code", now_override = 2200)
	testing.expect(t, ok2)
	testing.expect(t, changed2, "re-recording after TTL expiry should report changed=true")
	testing.expect_value(t, info2.connected_at, i64(2200))

	// Integration test: server_expire_stale_agent_clients broadcasts empty client_name over WS
	srv := new(Server)
	defer free(srv)
	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	srv.agent_clients.ttl_secs = 60
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port
	st, body, hok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"ttl-ws","workspace_name":"TTL WS","handle":"bob","display_name":"Bob"}`,
	)
	testing.expect(t, hok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, hok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"watcher","display_name":"Watcher","runtime":"external"}`,
	)
	testing.expect(t, hok && st == 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	ws_sock := agent_status_dial_ws(t, port, boot.token)
	defer net.close(ws_sock)

	_, _, rok := agent_client_record(&srv.agent_clients, agent.actor.id, boot.workspace.id, "Claude Code", now_override = 5000)
	testing.expect(t, rok)

	testing.expect_value(t, server_expire_stale_agent_clients(srv, now_override = 5059), 0)
	testing.expect_value(t, server_expire_stale_agent_clients(srv, now_override = 5060), 1)
	testing.expect_value(t, agent_client_get(&srv.agent_clients, agent.actor.id, context.temp_allocator, now_override = 5060), "")

	got_clear := false
	for _ in 0 ..< 5 {
		_ = net.set_option(ws_sock, .Receive_Timeout, 500 * time.Millisecond)
		frame, fok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
		if !fok {
			break
		}
		msg := string(frame.payload)
		if strings.contains(msg, `"type":"agent.client_updated"`) &&
			strings.contains(msg, agent.actor.id) &&
			strings.contains(msg, `"client_name":""`) {
			got_clear = true
			break
		}
	}
	testing.expect(t, got_clear, "expected server_expire_stale_agent_clients to broadcast empty client_name")
}
