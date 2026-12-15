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

@(private)
presence_http_call :: proc(
	port: int,
	method: string,
	path: string,
	token: string,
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
	req := fmt.tprintf(
		"%s %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n%sContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		method,
		path,
		port,
		auth_hdr,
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

@(private)
presence_dial_ws :: proc(t: ^testing.T, port: int, token: string) -> net.TCP_Socket {
	sock, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	testing.expect(t, err == nil, "ws tcp dial should succeed")

	ws_req := fmt.tprintf(
		"GET /v1/ws?token=%s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
		token,
		port,
	)
	testing.expect(t, protocol.send_all(sock, transmute([]byte)ws_req))

	hs_buf := make([dynamic]byte, 0, 256, context.temp_allocator)
	one: [1]byte
	for len(hs_buf) < 1024 {
		n, rerr := net.recv_tcp(sock, one[:])
		testing.expect(t, rerr == nil && n == 1)
		append(&hs_buf, one[0])
		if strings.has_suffix(string(hs_buf[:]), "\r\n\r\n") {
			break
		}
	}
	testing.expect(t, strings.contains(string(hs_buf[:]), "101 Switching Protocols"))

	hello, hok := protocol.read_ws_frame(sock, context.temp_allocator)
	testing.expect(t, hok, "should read hello frame")
	testing.expect(t, strings.contains(string(hello.payload), `"op":"hello"`))
	return sock
}

@(test)
test_presence_and_custom_status :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	// 1. Bootstrap workspace + human actor + agent actor
	st, body, ok := presence_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"presence-co","workspace_name":"Presence Co","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = presence_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"helper","display_name":"Helper Bot"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	Presence_Resp :: struct {
		online_actor_ids: []string `json:"online_actor_ids"`,
	}

	// 2. Initially no WS connections -> presence is empty JSON array []
	st, body, ok = presence_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/presence", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect_value(t, body, `{"online_actor_ids":[]}`)

	// 3. Connect Alice via WS -> Alice appears in /presence
	alice_ws := presence_dial_ws(t, port, boot.token)
	defer net.close(alice_ws)

	st, body, ok = presence_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/presence", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	pres: Presence_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &pres, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(pres.online_actor_ids), 1)
	testing.expect_value(t, pres.online_actor_ids[0], boot.actor.id)

	// 4. PATCH /v1/me/status persists on /v1/me & /v1/workspaces/:id/actors AND broadcasts actor.status_updated
	st, body, ok = presence_http_call(
		port,
		"PATCH",
		"/v1/me/status",
		boot.token,
		`{"status_text":"Deep focus on Odin","status_emoji":"🎧"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	updated_actor: protocol.Actor
	testing.expect(t, json.unmarshal(transmute([]byte)body, &updated_actor, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, updated_actor.status_text, "Deep focus on Odin")
	testing.expect_value(t, updated_actor.status_emoji, "🎧")

	// Live WS receives actor.status_updated event
	status_evt, seok := protocol.read_ws_frame(alice_ws, context.temp_allocator)
	testing.expect(t, seok, "WS should receive actor.status_updated event")
	testing.expect(t, strings.contains(string(status_evt.payload), `"type":"actor.status_updated"`))
	testing.expect(t, strings.contains(string(status_evt.payload), "Deep focus on Odin"))
	testing.expect(t, strings.contains(string(status_evt.payload), "🎧"))

	// GET /v1/me reflects persisted status
	Me_Resp :: struct {
		actor: protocol.Actor `json:"actor"`,
	}
	st, body, ok = presence_http_call(port, "GET", "/v1/me", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	me_resp: Me_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &me_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, me_resp.actor.status_text, "Deep focus on Odin")
	testing.expect_value(t, me_resp.actor.status_emoji, "🎧")

	// GET /v1/workspaces/:id/actors reflects persisted status
	Actors_Resp :: struct {
		actors: []protocol.Actor `json:"actors"`,
	}
	st, body, ok = presence_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/actors", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	actors_resp: Actors_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &actors_resp, allocator = context.temp_allocator) == nil)
	found_alice := false
	for a in actors_resp.actors {
		if a.id == boot.actor.id {
			found_alice = true
			testing.expect_value(t, a.status_text, "Deep focus on Odin")
			testing.expect_value(t, a.status_emoji, "🎧")
		}
	}
	testing.expect(t, found_alice, "alice must appear in workspace actors list")

	// 5. Status text longer than 80 chars is clamped to 80 chars, and clearing works
	Status_Req :: struct {
		status_text:  string `json:"status_text"`,
		status_emoji: string `json:"status_emoji"`,
	}
	long_status := strings.repeat("a", 105, context.temp_allocator)
	long_body, _ := json.marshal(Status_Req{status_text = long_status, status_emoji = ""}, allocator = context.temp_allocator)
	st, body, ok = presence_http_call(
		port,
		"PATCH",
		"/v1/me/status",
		boot.token,
		string(long_body),
	)
	testing.expect(t, ok)
	testing.expectf(t, st == 200, "expected 200 for long status, got %d body=%s", st, body)
	clamped_actor: protocol.Actor
	testing.expect(t, json.unmarshal(transmute([]byte)body, &clamped_actor, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(clamped_actor.status_text), 80)
	if st == 200 {
		// Drain actor.status_updated frame
		_, _ = protocol.read_ws_frame(alice_ws, context.temp_allocator)
	}

	// Clear status and verify cleared on /v1/me
	st, body, ok = presence_http_call(
		port,
		"PATCH",
		"/v1/me/status",
		boot.token,
		`{"status_text":"","status_emoji":""}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	if st == 200 {
		_, _ = protocol.read_ws_frame(alice_ws, context.temp_allocator)
	}
	st, body, ok = presence_http_call(port, "GET", "/v1/me", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	me_cleared: Me_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &me_cleared, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, me_cleared.actor.status_text, "")
	testing.expect_value(t, me_cleared.actor.status_emoji, "")

	// 6. Agent connects first WS -> Alice receives presence.updated (online: true)
	agent_ws1 := presence_dial_ws(t, port, agent.token)
	pres_on, pon_ok := protocol.read_ws_frame(alice_ws, context.temp_allocator)
	testing.expect(t, pon_ok, "Alice should receive presence.updated online=true for agent")
	testing.expect(t, strings.contains(string(pres_on.payload), `"type":"presence.updated"`))
	testing.expect(t, strings.contains(string(pres_on.payload), agent.actor.id))
	testing.expect(t, strings.contains(string(pres_on.payload), `"online":true`))

	// Agent opens second WS -> presence list remains deduplicated (2 actors total)
	agent_ws2 := presence_dial_ws(t, port, agent.token)
	st, body, ok = presence_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/presence", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	pres2: Presence_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &pres2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(pres2.online_actor_ids), 2)

	// Close agent's FIRST socket -> agent still online because agent_ws2 is still connected
	_ = net.shutdown(agent_ws1, .Both)
	net.close(agent_ws1)
	time.sleep(30 * time.Millisecond)

	st, body, ok = presence_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/presence", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, agent.actor.id), "agent should remain online while 2nd WS is open")

	// Close agent's SECOND (last) socket -> Alice receives presence.updated (online: false) and /presence drops agent
	_ = net.shutdown(agent_ws2, .Both)
	net.close(agent_ws2)

	pres_off, poff_ok := protocol.read_ws_frame(alice_ws, context.temp_allocator)
	testing.expect(t, poff_ok, "Alice should receive presence.updated online=false on last agent disconnect")
	testing.expect(t, strings.contains(string(pres_off.payload), `"type":"presence.updated"`))
	testing.expect(t, strings.contains(string(pres_off.payload), agent.actor.id))
	testing.expect(t, strings.contains(string(pres_off.payload), `"online":false`))

	st, body, ok = presence_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/presence", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, !strings.contains(body, agent.actor.id), "disconnected agent must not appear in /presence")
	testing.expect(t, strings.contains(body, boot.actor.id), "connected alice must still appear in /presence")
}
