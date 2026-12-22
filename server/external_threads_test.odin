#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"

import "awen:pq"
import "awen:protocol"

@(test)
test_external_threads_and_internal_notes_api :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	// 1. Bootstrap workspace + human + two agents (bridge_agent + other_agent)
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"ext-ws","workspace_name":"Ext Workspace","handle":"ryan","display_name":"Ryan"}`,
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
		`{"handle":"bridge","display_name":"Chat Bridge","runtime":"external","allowed_tools":["external_threads","read_messages","post_message"]}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	bridge: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &bridge, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"helper","display_name":"Helper Agent","runtime":"hosted"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	other_agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &other_agent, allocator = context.temp_allocator) == nil)

	// Regular external agent (not a bridge and without external_threads capability)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"coder","display_name":"Coder Agent","runtime":"external"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	plain_ext_agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &plain_ext_agent, allocator = context.temp_allocator) == nil)

	// Add bridge agent as explicit channel member so it receives thread_reply triggers
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, bridge.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Connect human WebSocket to verify live message.created & message.updated payloads
	ws_sock, ws_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	testing.expect(t, ws_err == nil)
	defer net.close(ws_sock)

	ws_req := fmt.tprintf(
		"GET /v1/ws?token=%s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
		boot.token,
		port,
	)
	testing.expect(t, protocol.send_all(ws_sock, transmute([]byte)ws_req))
	hs_buf := make([dynamic]byte, 0, 256, context.temp_allocator)
	one: [1]byte
	for len(hs_buf) < 1024 {
		n, rerr := net.recv_tcp(ws_sock, one[:])
		testing.expect(t, rerr == nil && n == 1)
		append(&hs_buf, one[0])
		if strings.has_suffix(string(hs_buf[:]), "\r\n\r\n") {
			break
		}
	}
	_, hok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, hok)

	Sub_Cmd :: struct {
		op:          string   `json:"op"`,
		channel_ids: []string `json:"channel_ids"`,
	}
	sub_bytes, _ := json.marshal(Sub_Cmd{op = "subscribe", channel_ids = {boot.channel.id}}, allocator = context.temp_allocator)
	testing.expect(t, protocol.send_all(ws_sock, protocol.encode_ws_frame(.Text, sub_bytes, [4]byte{1, 2, 3, 4}, context.temp_allocator)))

	msg_path := fmt.tprintf("/v1/channels/%s/messages", boot.channel.id)

	// 2. Validation failures on create
	// 2a. Human, hosted agent, and non-bridge external agent cannot attach external_thread (403)
	st, _, ok = test_http_call(
		port,
		"POST",
		msg_path,
		boot.token,
		`{"body":"Visitor hi","external_thread":{"app":"chat","channel":"web","label":"Chat visitor","state":"waiting"}}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	st, _, ok = test_http_call(
		port,
		"POST",
		msg_path,
		other_agent.token,
		`{"body":"Spoofed visitor hi","external_thread":{"app":"chat","channel":"web","label":"Chat visitor","state":"waiting"}}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	st, _, ok = test_http_call(
		port,
		"POST",
		msg_path,
		plain_ext_agent.token,
		`{"body":"Spoofed external agent hi","external_thread":{"app":"chat","channel":"web","label":"Chat visitor","state":"waiting"}}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Non-bridge external agent also cannot PATCH external_thread onto its own root message (403)
	st, body, ok = test_http_call(port, "POST", msg_path, plain_ext_agent.token, `{"body":"Normal external agent root"}`)
	testing.expect(t, ok && st == 201)
	plain_ext_root: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &plain_ext_root, allocator = context.temp_allocator) == nil)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)
	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/messages/%s", plain_ext_root.id),
		plain_ext_agent.token,
		`{"external_thread":{"app":"chat","channel":"web","label":"Spoofed","state":"waiting"}}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 2b. Invalid state (400)
	st, _, ok = test_http_call(
		port,
		"POST",
		msg_path,
		bridge.token,
		`{"body":"Visitor hi","external_thread":{"app":"chat","channel":"web","label":"Chat visitor","state":"pending"}}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 2c. Missing required fields (400)
	st, _, ok = test_http_call(
		port,
		"POST",
		msg_path,
		bridge.token,
		`{"body":"Visitor hi","external_thread":{"app":"","channel":"web","label":"Chat visitor","state":"waiting"}}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 2d. Unsafe URL rejected (400)
	st, _, ok = test_http_call(
		port,
		"POST",
		msg_path,
		bridge.token,
		`{"body":"Visitor hi","external_thread":{"app":"chat","channel":"web","label":"Chat visitor","state":"waiting","url":"javascript:alert(1)"}}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 2e. Internal note on top-level message rejected (400)
	st, _, ok = test_http_call(
		port,
		"POST",
		msg_path,
		boot.token,
		`{"body":"Secret top-level note","internal":true}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 3. Create normal (non-external) root message & verify internal note and external_thread on reply are rejected
	st, body, ok = test_http_call(port, "POST", msg_path, boot.token, `{"body":"Normal team thread"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	normal_root: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &normal_root, allocator = context.temp_allocator) == nil)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	// Agent cannot attach external_thread to a reply
	st, _, ok = test_http_call(
		port,
		"POST",
		msg_path,
		bridge.token,
		fmt.tprintf(`{{"body":"Reply","thread_root_id":"%s","external_thread":{{"app":"chat","channel":"web","label":"Chat visitor","state":"waiting"}}}}`, normal_root.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// Internal note rejected on non-external thread and does not increment reply_count
	st, _, ok = test_http_call(
		port,
		"POST",
		msg_path,
		boot.token,
		fmt.tprintf(`{{"body":"Internal on normal thread","thread_root_id":"%s","internal":true}}`, normal_root.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// Human cannot PATCH external_thread onto their own root message (403)
	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/messages/%s", normal_root.id),
		boot.token,
		`{"external_thread":{"app":"chat","channel":"web","label":"Chat visitor","state":"waiting"}}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 4. Bridge agent creates external thread root message
	st, body, ok = test_http_call(
		port,
		"POST",
		msg_path,
		bridge.token,
		`{"body":"Visitor asks about billing","external_thread":{"app":"chat","channel":"web-widget","label":"Chat visitor","state":"waiting","url":"https://chat.visioffice.app/c/123"}}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	ext_root: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ext_root, allocator = context.temp_allocator) == nil)
	ext_meta, has_ext := ext_root.external_thread.?
	testing.expect(t, has_ext, "created root must contain external_thread")
	testing.expect_value(t, ext_meta.state, "waiting")
	testing.expect_value(t, ext_meta.label, "Chat visitor")
	testing.expect_value(t, ext_meta.url, "https://chat.visioffice.app/c/123")
	testing.expect_value(t, ext_root.edited_at, i64(0))

	Ws_Evt_Frame :: struct {
		op:    string         `json:"op"`,
		event: protocol.Event `json:"event"`,
	}

	// message.created WS event includes external_thread
	f_created, fc_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, fc_ok)
	wf_created: Ws_Evt_Frame
	testing.expect(t, json.unmarshal(f_created.payload, &wf_created, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, wf_created.event.type, "message.created")
	ws_created_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)wf_created.event.payload_json, &ws_created_msg, allocator = context.temp_allocator) == nil)
	ws_c_ext, ws_c_has := ws_created_msg.external_thread.?
	testing.expect(t, ws_c_has)
	testing.expect_value(t, ws_c_ext.state, "waiting")

	// 5. PATCH /v1/messages/:id tests
	// 5a. Another agent cannot patch bridge's message (403)
	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/messages/%s", ext_root.id),
		other_agent.token,
		`{"external_thread":{"app":"chat","channel":"web-widget","label":"Chat visitor","state":"active"}}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 5b. Invalid external_thread state on PATCH (400)
	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/messages/%s", ext_root.id),
		bridge.token,
		`{"external_thread":{"app":"chat","channel":"web-widget","label":"Chat visitor","state":"closed"}}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 5c. Metadata-only PATCH (no body) updates external_thread WITHOUT marking edited_at!
	st, body, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/messages/%s", ext_root.id),
		bridge.token,
		`{"external_thread":{"app":"chat","channel":"web-widget","label":"Chat visitor","state":"active","url":"https://chat.visioffice.app/c/123"}}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	patched_meta: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &patched_meta, allocator = context.temp_allocator) == nil)
	pm_ext, pm_has := patched_meta.external_thread.?
	testing.expect(t, pm_has)
	testing.expect_value(t, pm_ext.state, "active")
	testing.expect_value(t, patched_meta.body, "Visitor asks about billing")
	testing.expect_value(t, patched_meta.edited_at, i64(0))

	// message.updated WS event includes updated external_thread
	f_upd1, fu1_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, fu1_ok)
	wf_upd1: Ws_Evt_Frame
	testing.expect(t, json.unmarshal(f_upd1.payload, &wf_upd1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, wf_upd1.event.type, "message.updated")
	ws_upd1_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)wf_upd1.event.payload_json, &ws_upd1_msg, allocator = context.temp_allocator) == nil)
	ws_u1_ext, ws_u1_has := ws_upd1_msg.external_thread.?
	testing.expect(t, ws_u1_has)
	testing.expect_value(t, ws_u1_ext.state, "active")
	testing.expect_value(t, ws_upd1_msg.edited_at, i64(0))

	// 5d. Body-only PATCH preserves existing external_thread and sets edited_at!
	st, body, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/messages/%s", ext_root.id),
		bridge.token,
		`{"body":"Visitor asks about annual billing"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	patched_body: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &patched_body, allocator = context.temp_allocator) == nil)
	pb_ext, pb_has := patched_body.external_thread.?
	testing.expect(t, pb_has, "body-only PATCH must preserve external_thread")
	testing.expect_value(t, pb_ext.state, "active")
	testing.expect_value(t, patched_body.body, "Visitor asks about annual billing")
	testing.expect(t, patched_body.edited_at > 0, "body edit must set edited_at")

	f_upd2, fu2_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, fu2_ok)
	wf_upd2: Ws_Evt_Frame
	testing.expect(t, json.unmarshal(f_upd2.payload, &wf_upd2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, wf_upd2.event.type, "message.updated")
	ws_upd2_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)wf_upd2.event.payload_json, &ws_upd2_msg, allocator = context.temp_allocator) == nil)
	ws_u2_ext, ws_u2_has := ws_upd2_msg.external_thread.?
	testing.expect(t, ws_u2_has)
	testing.expect_value(t, ws_u2_ext.state, "active")
	testing.expect_value(t, ws_upd2_msg.body, "Visitor asks about annual billing")

	// 6. Internal notes on external thread
	// 6a. Reject also_send_to_channel: true when internal: true (400)
	st, _, ok = test_http_call(
		port,
		"POST",
		msg_path,
		boot.token,
		fmt.tprintf(`{{"body":"Do not leak to channel","thread_root_id":"%s","internal":true,"also_send_to_channel":true}}`, ext_root.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 6b. Post valid internal note
	st, body, ok = test_http_call(
		port,
		"POST",
		msg_path,
		boot.token,
		fmt.tprintf(`{{"body":"Check Stripe account before replying","thread_root_id":"%s","internal":true}}`, ext_root.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	note_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &note_msg, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, note_msg.internal, true)
	testing.expect_value(t, note_msg.also_send_to_channel, false)
	testing.expect_value(t, note_msg.thread_root_id, ext_root.id)

	f_note, fn_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, fn_ok)
	wf_note: Ws_Evt_Frame
	testing.expect(t, json.unmarshal(f_note.payload, &wf_note, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, wf_note.event.type, "message.created")
	ws_note_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)wf_note.event.payload_json, &ws_note_msg, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, ws_note_msg.internal, true)

	// 6c. Agent cannot PATCH external_thread onto a reply message (400)
	st, body, ok = test_http_call(
		port,
		"POST",
		msg_path,
		bridge.token,
		fmt.tprintf(`{{"body":"Visitor follow-up","thread_root_id":"%s"}}`, ext_root.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agent_reply: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent_reply, allocator = context.temp_allocator) == nil)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/messages/%s", agent_reply.id),
		bridge.token,
		`{"external_thread":{"app":"chat","channel":"web-widget","label":"Chat visitor","state":"resolved"}}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 7. Verify Agent_Trigger_Context.message hydrates internal: true for the bridge agent!
	st, body, ok = test_http_call(port, "GET", "/v1/agents/me/triggers?wait=0", bridge.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	deliv: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &deliv, allocator = context.temp_allocator) == nil)
	tr_ctx, has_ctx := deliv.ctx.?
	testing.expect(t, has_ctx, "bridge agent should receive trigger context for thread reply")
	tr_msg, has_tr_msg := tr_ctx.message.?
	testing.expect(t, has_tr_msg, "trigger context must contain message")
	testing.expect_value(t, tr_msg.id, note_msg.id)
	testing.expect_value(t, tr_msg.internal, true)

	// 8. Verify GET /messages, GET /messages?thread_root_id=..., and GET /threads hydration
	st, body, ok = test_http_call(port, "GET", msg_path, boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"external_thread"`))
	testing.expect(t, strings.contains(body, `"state":"active"`))
	testing.expect(t, !strings.contains(body, "Check Stripe account before replying"), "internal note must not appear in channel feed")

	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("%s?thread_root_id=%s", msg_path, ext_root.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, "Check Stripe account before replying"))
	testing.expect(t, strings.contains(body, `"internal":true`))

	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/threads", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"external_thread"`))
	testing.expect(t, strings.contains(body, `"state":"active"`))
	testing.expect(t, strings.contains(body, `"internal":true`))
}

@(test)
test_external_threads_postgres_parity :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	pg_test_lock()
	db_url, has_db := os.lookup_env("AWEN_TEST_DATABASE_URL", context.temp_allocator)
	if !has_db || db_url == "" {
		db_url, has_db = os.lookup_env("AWEN_DATABASE_URL", context.temp_allocator)
	}
	if !has_db || db_url == "" {
		return
	}

	{
		conn, cerr := pq.connect(db_url)
		testing.expect_value(t, cerr, "")
		defer pq.close(conn)
		testing.expect_value(t, pg_run_migrations(conn), "")
		testing.expect_value(t, pq.exec_sql(conn, "TRUNCATE TABLE workspaces CASCADE"), "")
	}

	boot: Bootstrap_Result
	bridge: Agent_Result
	ext_root: protocol.Message
	note_msg: protocol.Message

	// Phase 1: create external thread, patch state, add internal note
	{
		srv1 := new(Server)
		defer free(srv1)
		testing.expect_value(t, server_init(srv1, Config{host = "127.0.0.1", port = 0, database_url = db_url}), "")
		server_start_async(srv1)
		defer server_stop(srv1)

		p := srv1.bound_port
		st, body, ok := test_http_call(
			p,
			"POST",
			"/v1/auth/bootstrap",
			"",
			`{"slug":"ext-pg","workspace_name":"Ext PG","handle":"ryan","display_name":"Ryan"}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
			boot.token,
			`{"handle":"bridge","display_name":"Chat Bridge","runtime":"external","allowed_tools":["external_threads"]}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &bridge, allocator = context.temp_allocator) == nil)

		msg_path := fmt.tprintf("/v1/channels/%s/messages", boot.channel.id)
		st, body, ok = test_http_call(
			p,
			"POST",
			msg_path,
			bridge.token,
			`{"body":"External visitor ping","external_thread":{"app":"chat","channel":"support","label":"Support visitor","state":"waiting","url":"https://chat.visioffice.app/c/99"}}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &ext_root, allocator = context.temp_allocator) == nil)

		// Metadata-only patch transitions waiting -> resolved without setting edited_at
		st, body, ok = test_http_call(
			p,
			"PATCH",
			fmt.tprintf("/v1/messages/%s", ext_root.id),
			bridge.token,
			`{"external_thread":{"app":"chat","channel":"support","label":"Support visitor","state":"resolved","url":"https://chat.visioffice.app/c/99"}}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)

		// Internal note in external thread
		st, body, ok = test_http_call(
			p,
			"POST",
			msg_path,
			boot.token,
			fmt.tprintf(`{{"body":"Internal handoff note","thread_root_id":"%s","internal":true}}`, ext_root.id),
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &note_msg, allocator = context.temp_allocator) == nil)
	}

	// Phase 2: fresh server hydrates from Postgres and verifies persistence
	{
		srv2 := new(Server)
		defer free(srv2)
		testing.expect_value(t, server_init(srv2, Config{host = "127.0.0.1", port = 0, database_url = db_url}), "")
		server_start_async(srv2)
		defer server_stop(srv2)

		p := srv2.bound_port
		msg_path := fmt.tprintf("/v1/channels/%s/messages", boot.channel.id)

		st, body, ok := test_http_call(p, "GET", msg_path, boot.token, "")
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)
		Msgs_Resp :: struct {
			messages: []protocol.Message `json:"messages"`,
		}
		mr: Msgs_Resp
		testing.expect(t, json.unmarshal(transmute([]byte)body, &mr, allocator = context.temp_allocator) == nil)
		found_ext := false
		for m in mr.messages {
			if m.id == ext_root.id {
				found_ext = true
				ext, has_ext := m.external_thread.?
				testing.expect(t, has_ext, "hydrated root must retain external_thread after restart")
				testing.expect_value(t, ext.app, "chat")
				testing.expect_value(t, ext.channel, "support")
				testing.expect_value(t, ext.label, "Support visitor")
				testing.expect_value(t, ext.state, "resolved")
				testing.expect_value(t, ext.url, "https://chat.visioffice.app/c/99")
				testing.expect_value(t, m.edited_at, i64(0))
			}
		}
		testing.expect(t, found_ext)

		st, body, ok = test_http_call(
			p,
			"GET",
			fmt.tprintf("%s?thread_root_id=%s", msg_path, ext_root.id),
			boot.token,
			"",
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)
		tr_resp: Msgs_Resp
		testing.expect(t, json.unmarshal(transmute([]byte)body, &tr_resp, allocator = context.temp_allocator) == nil)
		found_note := false
		for m in tr_resp.messages {
			if m.id == note_msg.id {
				found_note = true
				testing.expect_value(t, m.internal, true)
			}
		}
		testing.expect(t, found_note)
	}
}
