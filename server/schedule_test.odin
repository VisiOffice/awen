#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"

import "awen:protocol"

@(private)
schedule_dial_ws :: proc(t: ^testing.T, port: int, token: string) -> net.TCP_Socket {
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
test_reminders_and_scheduled_messages :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(
		srv,
		Config{
			host               = "127.0.0.1",
			port               = 0,
			livekit_url        = "ws://localhost:7880",
			livekit_api_key    = "awen_test_key",
			livekit_api_secret = "awen_test_secret_32_bytes_minimum!!",
		},
	)
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port
	testing.expect(t, port > 0)

	// 1. Bootstrap workspace with human "ryan" and spawn AI agent "helper"
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"sched-ws","workspace_name":"Schedule Studio","handle":"ryan","display_name":"Ryan"}`,
	)
	testing.expect(t, ok)
	testing.expectf(t, st == 201, "expected 201, got %d: %s", st, body)

	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"helper","display_name":"Helper Agent"}`,
	)
	testing.expect(t, ok)
	testing.expectf(t, st == 201, "expected 201, got %d: %s", st, body)

	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	now := protocol.now_unix()

	// 2. Create two reminders: one due immediately, one far in the future (which we'll cancel)
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/me/reminders",
		boot.token,
		fmt.tprintf(`{{"channel_id":"%s","text":"Check staging deploy","remind_at":%d}}`, boot.channel.id, now - 5),
	)
	testing.expect(t, ok)
	testing.expectf(t, st == 201, "expected 201, got %d: %s", st, body)
	due_rem: protocol.Reminder
	testing.expect(t, json.unmarshal(transmute([]byte)body, &due_rem, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, due_rem.text, "Check staging deploy")
	testing.expect_value(t, due_rem.delivered_at, i64(0))

	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/me/reminders",
		boot.token,
		fmt.tprintf(`{{"channel_id":"%s","text":"Standup tomorrow","remind_at":%d}}`, boot.channel.id, now + 3600),
	)
	testing.expect(t, ok)
	testing.expectf(t, st == 201, "expected 201, got %d: %s", st, body)
	future_rem: protocol.Reminder
	testing.expect(t, json.unmarshal(transmute([]byte)body, &future_rem, allocator = context.temp_allocator) == nil)

	// List reminders for Ryan (must see both sorted earliest first)
	Rem_List_Resp :: struct {
		reminders: []protocol.Reminder `json:"reminders"`,
	}
	st, body, ok = test_http_call(port, "GET", "/v1/me/reminders", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	rem_list: Rem_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &rem_list, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(rem_list.reminders), 2)
	testing.expect_value(t, rem_list.reminders[0].id, due_rem.id)
	testing.expect_value(t, rem_list.reminders[1].id, future_rem.id)

	// Agent must NOT see or delete Ryan's reminders
	st, body, ok = test_http_call(port, "GET", "/v1/me/reminders", agent.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	agent_rems: Rem_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent_rems, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(agent_rems.reminders), 0)

	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/me/reminders/%s", future_rem.id), agent.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	// Ryan deletes/cancels the future reminder
	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/me/reminders/%s", future_rem.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	st, body, ok = test_http_call(port, "GET", "/v1/me/reminders", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	rem_list = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &rem_list, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(rem_list.reminders), 1)
	testing.expect_value(t, rem_list.reminders[0].id, due_rem.id)

	// 3. Create scheduled messages: one due, one due-but-canceled, and one in the future
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/scheduled", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"body":"Scheduled launch announcement!","send_at":%d}}`, now - 2),
	)
	testing.expect(t, ok)
	testing.expectf(t, st == 201, "expected 201, got %d: %s", st, body)
	due_sched: protocol.Scheduled_Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &due_sched, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, due_sched.body, "Scheduled launch announcement!")
	testing.expect_value(t, due_sched.sent_at, i64(0))

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/scheduled", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"body":"Do not send this canceled draft","send_at":%d}}`, now - 1),
	)
	testing.expect(t, ok)
	testing.expectf(t, st == 201, "expected 201, got %d: %s", st, body)
	canceled_sched: protocol.Scheduled_Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &canceled_sched, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/scheduled", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"body":"Tomorrow morning update","send_at":%d}}`, now + 7200),
	)
	testing.expect(t, ok)
	testing.expectf(t, st == 201, "expected 201, got %d: %s", st, body)
	future_sched: protocol.Scheduled_Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &future_sched, allocator = context.temp_allocator) == nil)

	// Cancel the second scheduled message (agent cannot cancel it, Ryan can)
	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/me/scheduled/%s", canceled_sched.id), agent.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/me/scheduled/%s", canceled_sched.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Verify pending scheduled messages list has only due_sched + future_sched
	Sched_List_Resp :: struct {
		scheduled_messages: []protocol.Scheduled_Message `json:"scheduled_messages"`,
	}
	st, body, ok = test_http_call(port, "GET", "/v1/me/scheduled", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	sched_list: Sched_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sched_list, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(sched_list.scheduled_messages), 2)
	testing.expect_value(t, sched_list.scheduled_messages[0].id, due_sched.id)
	testing.expect_value(t, sched_list.scheduled_messages[1].id, future_sched.id)

	// 4. Connect Ryan over WebSocket to verify live reminder.triggered & message.created delivery
	ws_sock := schedule_dial_ws(t, port, boot.token)
	defer net.close(ws_sock)

	// 5. Run server_deliver_due_scheduled directly!
	delivered_msgs, delivered_rems := server_deliver_due_scheduled(srv)
	testing.expect_value(t, delivered_msgs, 1)
	testing.expect_value(t, delivered_rems, 1)

	// Read the two live WS frames: message.created and reminder.triggered
	seen_msg_evt := false
	seen_rem_evt := false
	for _ in 0 ..< 2 {
		f, fok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
		testing.expect(t, fok)
		Ws_Evt_Env :: struct {
			op:    string         `json:"op"`,
			event: protocol.Event `json:"event"`,
		}
		env: Ws_Evt_Env
		testing.expect(t, json.unmarshal(f.payload, &env, allocator = context.temp_allocator) == nil)
		testing.expect_value(t, env.op, "event")
		if env.event.type == "message.created" {
			seen_msg_evt = true
		} else if env.event.type == "reminder.triggered" {
			seen_rem_evt = true
			tr_rem: protocol.Reminder
			testing.expect(t, json.unmarshal(transmute([]byte)env.event.payload_json, &tr_rem, allocator = context.temp_allocator) == nil)
			testing.expect_value(t, tr_rem.id, due_rem.id)
			testing.expect_value(t, tr_rem.text, "Check staging deploy")
			testing.expect(t, tr_rem.delivered_at > 0)
		}
	}
	testing.expect(t, seen_msg_evt)
	testing.expect(t, seen_rem_evt)

	// 6. Verify due scheduled message landed in the channel timeline (and canceled/future did NOT)
	Msg_List_Resp :: struct {
		messages: []protocol.Message `json:"messages"`,
	}
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	msgs: Msg_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &msgs, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(msgs.messages), 1)
	testing.expect_value(t, msgs.messages[0].body, "Scheduled launch announcement!")
	testing.expect_value(t, msgs.messages[0].author_id, boot.actor.id)

	// Verify sent_at is marked on the scheduled message and pending list now contains only future_sched
	stored_due, has_due := srv.store.scheduled_messages[due_sched.id]
	testing.expect(t, has_due)
	testing.expect(t, stored_due.sent_at > 0)

	st, body, ok = test_http_call(port, "GET", "/v1/me/scheduled", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	sched_list = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sched_list, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(sched_list.scheduled_messages), 1)
	testing.expect_value(t, sched_list.scheduled_messages[0].id, future_sched.id)

	// Verify delivered reminder is no longer in pending reminders
	st, body, ok = test_http_call(port, "GET", "/v1/me/reminders", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	rem_list = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &rem_list, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(rem_list.reminders), 0)

	// Verify reminder.triggered event is NOT leaked to other actors in /v1/workspaces/:id/events
	Evt_List_Resp :: struct {
		events: []protocol.Event `json:"events"`,
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/events", boot.workspace.id), agent.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	agent_evts: Evt_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent_evts, allocator = context.temp_allocator) == nil)
	for e in agent_evts.events {
		testing.expect(t, e.type != "reminder.triggered")
	}

	// 7. Re-running delivery is idempotent
	dm2, dr2 := server_deliver_due_scheduled(srv)
	testing.expect_value(t, dm2, 0)
	testing.expect_value(t, dr2, 0)
}
