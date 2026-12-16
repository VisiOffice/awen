#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:time"

import "awen:protocol"

@(private)
agent_status_dial_ws :: proc(t: ^testing.T, port: int, token: string) -> net.TCP_Socket {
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
test_agent_live_status_http_ws_and_expiry :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	// 1. Bootstrap workspace + human owner Alice + spawn agent Scout
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"status-co","workspace_name":"Status Co","handle":"alice","display_name":"Alice"}`,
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
		`{"handle":"scout","display_name":"Scout"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	// 2. Non-member agent is rejected even on public #general (channel membership is the boundary)
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/status",
		scout.token,
		fmt.tprintf(`{{"channel_id":"%s","state":"thinking"}}`, boot.channel.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)
	testing.expect(t, strings.contains(body, "not a member"))

	// 3. Human actor is rejected
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/status",
		boot.token,
		fmt.tprintf(`{{"channel_id":"%s","state":"thinking"}}`, boot.channel.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)
	testing.expect(t, strings.contains(body, "only agent actors"))

	// 4. Add Scout to #general and post a root message for thread testing
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"@scout what is our pricing?"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	root_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &root_msg, allocator = context.temp_allocator) == nil)

	// 5. Validation failures for member agent: invalid state, empty channel, missing channel, bad thread_root_id
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/status",
		scout.token,
		fmt.tprintf(`{{"channel_id":"%s","state":"dancing"}}`, boot.channel.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)
	testing.expect(t, strings.contains(body, "invalid state"))

	st, _, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/status",
		scout.token,
		`{"channel_id":"","state":"thinking"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	st, _, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/status",
		scout.token,
		`{"channel_id":"ch_nonexistent","state":"thinking"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	st, _, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/status",
		scout.token,
		fmt.tprintf(`{{"channel_id":"%s","thread_root_id":"msg_missing","state":"searching"}}`, boot.channel.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 6. Connect Alice via WS and subscribe to #general
	alice_ws := agent_status_dial_ws(t, port, boot.token)
	defer net.close(alice_ws)

	Sub_Cmd :: struct {
		op:          string   `json:"op"`,
		channel_ids: []string `json:"channel_ids"`,
	}
	sub_bytes, _ := json.marshal(Sub_Cmd{op = "subscribe", channel_ids = {boot.channel.id}}, allocator = context.temp_allocator)
	sub_frame := protocol.encode_ws_frame(.Text, sub_bytes, [4]byte{1, 2, 3, 4}, context.temp_allocator)
	testing.expect(t, protocol.send_all(alice_ws, sub_frame))
	time.sleep(20 * time.Millisecond)

	seq_before := store_latest_seq(&srv.store)

	// 7. Scout sets live status via HTTP -> Alice receives ephemeral agent.status frame
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/status",
		scout.token,
		fmt.tprintf(
			`{{"channel_id":"%s","thread_root_id":"%s","state":"searching","detail":"Searching messages for 'pricing'…"}}`,
			boot.channel.id,
			root_msg.id,
		),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	resp_status: protocol.Agent_Status
	testing.expect(t, json.unmarshal(transmute([]byte)body, &resp_status, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, resp_status.actor_id, scout.actor.id)
	testing.expect_value(t, resp_status.channel_id, boot.channel.id)
	testing.expect_value(t, resp_status.thread_root_id, root_msg.id)
	testing.expect_value(t, resp_status.state, "searching")
	testing.expect_value(t, resp_status.detail, "Searching messages for 'pricing'…")
	testing.expect_value(t, resp_status.expires_at, resp_status.updated_at + DEFAULT_AGENT_STATUS_TTL_SECS)

	// Ephemeral status must NOT advance the durable event log
	testing.expect_value(t, store_latest_seq(&srv.store), seq_before)

	// Alice receives the ephemeral agent.status WS frame
	ws_frame, wok := protocol.read_ws_frame(alice_ws, context.temp_allocator)
	testing.expect(t, wok, "Alice should receive agent.status WS frame")
	ws_text := string(ws_frame.payload)
	testing.expect(t, strings.contains(ws_text, `"op":"ephemeral"`))
	testing.expect(t, strings.contains(ws_text, `"type":"agent.status"`))
	testing.expect(t, strings.contains(ws_text, scout.actor.id))
	testing.expect(t, strings.contains(ws_text, boot.channel.id))
	testing.expect(t, strings.contains(ws_text, root_msg.id))
	testing.expect(t, strings.contains(ws_text, `"state":"searching"`))
	testing.expect(t, strings.contains(ws_text, "Searching messages for 'pricing'"))

	// GET /v1/channels/:id/agent-statuses returns Scout's active status
	Statuses_Resp :: struct {
		statuses: []protocol.Agent_Status `json:"statuses"`,
	}
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/agent-statuses", boot.channel.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	listed: Statuses_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &listed, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(listed.statuses), 1)
	testing.expect_value(t, listed.statuses[0].state, "searching")

	// 8. Sending state="idle" clears active status and broadcasts idle frame
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/status",
		scout.token,
		fmt.tprintf(`{{"channel_id":"%s","thread_root_id":"%s","state":"idle","detail":"ignored"}}`, boot.channel.id, root_msg.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	idle_resp: protocol.Agent_Status
	testing.expect(t, json.unmarshal(transmute([]byte)body, &idle_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, idle_resp.state, "idle")
	testing.expect_value(t, idle_resp.detail, "")
	testing.expect_value(t, idle_resp.expires_at, i64(0))

	idle_frame, iok := protocol.read_ws_frame(alice_ws, context.temp_allocator)
	testing.expect(t, iok, "Alice should receive idle agent.status WS frame")
	testing.expect(t, strings.contains(string(idle_frame.payload), `"state":"idle"`))

	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/agent-statuses", boot.channel.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect_value(t, body, `{"statuses":[]}`)

	// 9. Automatic expiry after 60s removes stale status and broadcasts idle
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/status",
		scout.token,
		fmt.tprintf(`{{"channel_id":"%s","state":"working","detail":"Building report"}}`, boot.channel.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	working_resp: protocol.Agent_Status
	testing.expect(t, json.unmarshal(transmute([]byte)body, &working_resp, allocator = context.temp_allocator) == nil)
	_, _ = protocol.read_ws_frame(alice_ws, context.temp_allocator) // drain "working" frame

	// Still fresh at +30s
	expired_early := server_expire_stale_agent_statuses(srv, working_resp.updated_at + 30)
	testing.expect_value(t, expired_early, 0)

	// Stale at +61s -> expired & broadcasts idle frame
	expired_late := server_expire_stale_agent_statuses(srv, working_resp.updated_at + 61)
	testing.expect_value(t, expired_late, 1)

	exp_frame, eok := protocol.read_ws_frame(alice_ws, context.temp_allocator)
	testing.expect(t, eok, "Alice should receive idle frame when status expires")
	testing.expect(t, strings.contains(string(exp_frame.payload), `"type":"agent.status"`))
	testing.expect(t, strings.contains(string(exp_frame.payload), `"state":"idle"`))

	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/agent-statuses", boot.channel.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect_value(t, body, `{"statuses":[]}`)
}

@(test)
test_agent_live_status_ws_op_and_private_channel_isolation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	// Bootstrap workspace + human Alice + two agents (Scout = member, Bystander = non-member)
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"status-priv","workspace_name":"Status Priv","handle":"alice","display_name":"Alice"}`,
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
		`{"handle":"scout","display_name":"Scout"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"bystander","display_name":"Bystander"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	bystander: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &bystander, allocator = context.temp_allocator) == nil)

	// Create a private channel and add only Scout (not Bystander)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"name":"secret-ops","kind":"private"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	priv_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_ch, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", priv_ch.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Connect Alice, Scout, and Bystander via WS
	alice_ws := agent_status_dial_ws(t, port, boot.token)
	defer net.close(alice_ws)

	scout_ws := agent_status_dial_ws(t, port, scout.token)
	defer net.close(scout_ws)
	// Drain Scout's presence.updated frame on Alice's socket
	_, _ = protocol.read_ws_frame(alice_ws, context.temp_allocator)

	bystander_ws := agent_status_dial_ws(t, port, bystander.token)
	defer net.close(bystander_ws)
	// Drain Bystander's presence.updated frames on Alice's and Scout's sockets
	_, _ = protocol.read_ws_frame(alice_ws, context.temp_allocator)
	_, _ = protocol.read_ws_frame(scout_ws, context.temp_allocator)

	// 1. Human sends agent.status WS op -> rejected with {"op":"error",...}
	Status_Op :: struct {
		op:         string `json:"op"`,
		channel_id: string `json:"channel_id"`,
		state:      string `json:"state"`,
		detail:     string `json:"detail,omitempty"`,
	}
	human_cmd, _ := json.marshal(
		Status_Op{op = "agent.status", channel_id = priv_ch.id, state = "thinking"},
		allocator = context.temp_allocator,
	)
	testing.expect(t, protocol.send_all(alice_ws, protocol.encode_ws_frame(.Text, human_cmd, [4]byte{1, 2, 3, 4}, context.temp_allocator)))

	err_frame, eok := protocol.read_ws_frame(alice_ws, context.temp_allocator)
	testing.expect(t, eok, "human WS client should receive error frame for agent.status op")
	testing.expect(t, strings.contains(string(err_frame.payload), `"op":"error"`))
	testing.expect(t, strings.contains(string(err_frame.payload), "only agent actors"))

	// 2. Non-member Bystander sends agent.status WS op for private channel -> rejected with error frame
	nonmem_cmd, _ := json.marshal(
		Status_Op{op = "agent.status", channel_id = priv_ch.id, state = "thinking"},
		allocator = context.temp_allocator,
	)
	testing.expect(t, protocol.send_all(bystander_ws, protocol.encode_ws_frame(.Text, nonmem_cmd, [4]byte{5, 6, 7, 8}, context.temp_allocator)))

	bystander_err, beok := protocol.read_ws_frame(bystander_ws, context.temp_allocator)
	testing.expect(t, beok)
	testing.expect(t, strings.contains(string(bystander_err.payload), `"op":"error"`))
	testing.expect(t, strings.contains(string(bystander_err.payload), "not a member"))

	// 3. Member Scout sends agent.status WS op -> Alice receives it; Bystander does NOT
	scout_cmd, _ := json.marshal(
		Status_Op{op = "agent.status", channel_id = priv_ch.id, state = "replying", detail = "Drafting incident summary"},
		allocator = context.temp_allocator,
	)
	testing.expect(t, protocol.send_all(scout_ws, protocol.encode_ws_frame(.Text, scout_cmd, [4]byte{9, 10, 11, 12}, context.temp_allocator)))

	alice_frame, aok := protocol.read_ws_frame(alice_ws, context.temp_allocator)
	testing.expect(t, aok, "private channel member Alice should receive agent.status from WS op")
	testing.expect(t, strings.contains(string(alice_frame.payload), `"type":"agent.status"`))
	testing.expect(t, strings.contains(string(alice_frame.payload), `"state":"replying"`))
	testing.expect(t, strings.contains(string(alice_frame.payload), "Drafting incident summary"))

	// Verify Bystander did NOT receive the private channel status by sending a ping and ensuring pong is the immediate next frame
	Ping_Op :: struct {
		op: string `json:"op"`,
		ts: i64    `json:"ts"`,
	}
	ping_bytes, _ := json.marshal(Ping_Op{op = "ping", ts = 42}, allocator = context.temp_allocator)
	testing.expect(t, protocol.send_all(bystander_ws, protocol.encode_ws_frame(.Text, ping_bytes, [4]byte{2, 2, 2, 2}, context.temp_allocator)))

	pong_frame, pok := protocol.read_ws_frame(bystander_ws, context.temp_allocator)
	testing.expect(t, pok)
	testing.expect(t, strings.contains(string(pong_frame.payload), `"op":"pong"`), "bystander must not receive private channel agent.status before pong")
}
