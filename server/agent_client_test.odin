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

	// Unit checks on sanitization
	testing.expect_value(t, sanitize_agent_client_name("  Claude Code \r\n\t "), "Claude Code")
	testing.expect_value(t, sanitize_agent_client_name("\x00\x01\x1f"), "")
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
