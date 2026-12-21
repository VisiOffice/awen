#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

import "awen:protocol"

@(private)
typing_read_until_op_type :: proc(
	t: ^testing.T,
	sock: net.TCP_Socket,
	want_op: string,
	want_type: string = "",
	want_actor_id: string = "",
	max_frames := 16,
) -> (
	payload: string,
	found: bool,
) {
	for _ in 0 ..< max_frames {
		f, ok := protocol.read_ws_frame(sock, context.temp_allocator)
		if !ok {
			return "", false
		}
		txt := string(f.payload)
		Probe :: struct {
			op:       string `json:"op"`,
			type:     string `json:"type"`,
			actor_id: string `json:"actor_id"`,
		}
		p: Probe
		if json.unmarshal(f.payload, &p, allocator = context.temp_allocator) == nil {
			if p.op == want_op &&
			   (want_type == "" || p.type == want_type) &&
			   (want_actor_id == "" || p.actor_id == want_actor_id) {
				return txt, true
			}
		}
	}
	return "", false
}

@(private)
typing_send_ws_text :: proc(t: ^testing.T, sock: net.TCP_Socket, text: string) {
	mask := [4]byte{0x12, 0x34, 0x56, 0x78}
	frame := protocol.encode_ws_frame(.Text, transmute([]byte)text, mask, context.temp_allocator)
	testing.expect(t, protocol.send_all(sock, frame), "ws send should succeed")
}

@(test)
test_typing_http_and_ws_thread_root_and_agent_label :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	// 1. Bootstrap workspace + human Alice + external agent VisiComms
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"typing-co","workspace_name":"Typing Co","handle":"alice","display_name":"Alice"}`,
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
		`{"handle":"visicomms","display_name":"VisiComms"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	// Create a second public channel to verify cross-channel thread_root_id rejection
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"name":"other","kind":"public"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	other_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &other_ch, allocator = context.temp_allocator) == nil)

	// Post root messages in #general and #other, plus a deleted message in #general
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"Visitor started chat"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	root_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &root_msg, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"To be deleted"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	del_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &del_msg, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"DELETE",
		fmt.tprintf("/v1/messages/%s", del_msg.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", other_ch.id),
		boot.token,
		`{"body":"In other channel"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	other_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &other_msg, allocator = context.temp_allocator) == nil)

	// Connect Alice and Agent on WebSocket
	alice_ws := agent_status_dial_ws(t, port, boot.token)
	defer net.close(alice_ws)
	agent_ws := agent_status_dial_ws(t, port, agent.token)
	defer net.close(agent_ws)

	// 2. Backwards compatibility: empty HTTP body works as channel-level typing without thread_root_id or label
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/typing", boot.channel.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	ws_txt, got := typing_read_until_op_type(t, agent_ws, "ephemeral", "typing")
	testing.expect(t, got, "agent should receive channel typing frame")
	testing.expect(t, strings.contains(ws_txt, fmt.tprintf(`"channel_id":"%s"`, boot.channel.id)))
	testing.expect(t, strings.contains(ws_txt, fmt.tprintf(`"actor_id":"%s"`, boot.actor.id)))
	testing.expect(t, !strings.contains(ws_txt, `"thread_root_id"`), "empty body must omit thread_root_id")
	testing.expect(t, !strings.contains(ws_txt, `"label"`), "empty body must omit label")

	// Empty JSON object `{}` also works
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/typing", boot.channel.id),
		boot.token,
		"{}",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	ws_txt, got = typing_read_until_op_type(t, agent_ws, "ephemeral", "typing", boot.actor.id)
	testing.expect(t, got)
	testing.expect(t, !strings.contains(ws_txt, `"thread_root_id"`))

	// Invalid JSON body -> 400
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/typing", boot.channel.id),
		boot.token,
		`{not-json`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 3. thread_root_id validation (missing, wrong channel, deleted)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/typing", boot.channel.id),
		agent.token,
		`{"thread_root_id":"msg_nonexistent"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)
	testing.expect(t, strings.contains(body, "thread_root_id"))

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/typing", boot.channel.id),
		agent.token,
		fmt.tprintf(`{{"thread_root_id":"%s"}}`, other_msg.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/typing", boot.channel.id),
		agent.token,
		fmt.tprintf(`{{"thread_root_id":"%s"}}`, del_msg.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 4. Agent thread-scoped typing with label over HTTP -> trimmed, sanitized, broadcast to Alice
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/typing", boot.channel.id),
		agent.token,
		fmt.tprintf(`{{"thread_root_id":"%s","label":"  Visitor\nChat  "}}`, root_msg.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	ws_txt, got = typing_read_until_op_type(t, alice_ws, "ephemeral", "typing", agent.actor.id)
	testing.expect(t, got, "alice should receive agent thread typing frame")
	parsed: protocol.Typing_Ephemeral
	testing.expect(t, json.unmarshal(transmute([]byte)ws_txt, &parsed, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, parsed.channel_id, boot.channel.id)
	testing.expect_value(t, parsed.thread_root_id, root_msg.id)
	testing.expect_value(t, parsed.actor_id, agent.actor.id)
	testing.expect_value(t, parsed.label, "Visitor Chat")
	testing.expect(t, parsed.ts > 0)

	// 5. Agent label over 64 runes is clamped to 64 runes
	long_label := strings.repeat("A", 90, context.temp_allocator)
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/typing", boot.channel.id),
		agent.token,
		fmt.tprintf(`{{"thread_root_id":"%s","label":"%s"}}`, root_msg.id, long_label),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	ws_txt, got = typing_read_until_op_type(t, alice_ws, "ephemeral", "typing", agent.actor.id)
	testing.expect(t, got)
	parsed = {}
	testing.expect(t, json.unmarshal(transmute([]byte)ws_txt, &parsed, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, utf8.rune_count_in_string(parsed.label), protocol.MAX_TYPING_LABEL_CHARS)

	// 6. Human label is ignored (agent-only) over HTTP
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/typing", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"thread_root_id":"%s","label":"Spoofed"}}`, root_msg.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	ws_txt, got = typing_read_until_op_type(t, agent_ws, "ephemeral", "typing", boot.actor.id)
	testing.expect(t, got)
	testing.expect(t, strings.contains(ws_txt, fmt.tprintf(`"thread_root_id":"%s"`, root_msg.id)))
	testing.expect(t, !strings.contains(ws_txt, `"label"`), "human typing must not emit label")

	// 7. WebSocket typing frame with thread_root_id + label (agent) & invalid thread_root_id -> error
	typing_send_ws_text(
		t,
		agent_ws,
		fmt.tprintf(`{{"op":"typing","channel_id":"%s","thread_root_id":"%s","label":"Guest 42"}}`, boot.channel.id, root_msg.id),
	)
	ws_txt, got = typing_read_until_op_type(t, alice_ws, "ephemeral", "typing", agent.actor.id)
	testing.expect(t, got)
	parsed = {}
	testing.expect(t, json.unmarshal(transmute([]byte)ws_txt, &parsed, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, parsed.thread_root_id, root_msg.id)
	testing.expect_value(t, parsed.label, "Guest 42")

	// Human WS typing with label -> label stripped
	typing_send_ws_text(
		t,
		alice_ws,
		fmt.tprintf(`{{"op":"typing","channel_id":"%s","thread_root_id":"%s","label":"Fake"}}`, boot.channel.id, root_msg.id),
	)
	ws_txt, got = typing_read_until_op_type(t, agent_ws, "ephemeral", "typing", boot.actor.id)
	testing.expect(t, got)
	testing.expect(t, strings.contains(ws_txt, fmt.tprintf(`"thread_root_id":"%s"`, root_msg.id)))
	testing.expect(t, !strings.contains(ws_txt, `"label"`), "human WS typing must not emit label")

	// WS typing with invalid thread_root_id returns op:"error"
	typing_send_ws_text(
		t,
		agent_ws,
		fmt.tprintf(`{{"op":"typing","channel_id":"%s","thread_root_id":"%s"}}`, boot.channel.id, del_msg.id),
	)
	err_txt, got_err := typing_read_until_op_type(t, agent_ws, "error")
	testing.expect(t, got_err, "invalid WS thread_root_id should return error frame")
	testing.expect(t, strings.contains(err_txt, "thread_root_id"))
}

@(test)
test_typing_private_channel_membership_enforced_on_send_and_broadcast :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	// Bootstrap workspace + human Alice + two agents (Member = in private channel, Outsider = not in private channel)
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"typing-priv","workspace_name":"Typing Priv","handle":"alice","display_name":"Alice"}`,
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
		`{"handle":"member_bot","display_name":"Member Bot"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	member_bot: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &member_bot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"outsider_bot","display_name":"Outsider Bot"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	outsider_bot: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &outsider_bot, allocator = context.temp_allocator) == nil)

	// Create private channel & add only member_bot (not outsider_bot)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"name":"vip-support","kind":"private"}`,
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
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, member_bot.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Post a thread root in the private channel
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", priv_ch.id),
		boot.token,
		`{"body":"Confidential customer thread"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	priv_root: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_root, allocator = context.temp_allocator) == nil)

	// Connect Alice, Member Bot, and Outsider Bot via WS
	alice_ws := agent_status_dial_ws(t, port, boot.token)
	defer net.close(alice_ws)
	member_ws := agent_status_dial_ws(t, port, member_bot.token)
	defer net.close(member_ws)
	outsider_ws := agent_status_dial_ws(t, port, outsider_bot.token)
	defer net.close(outsider_ws)

	// Even if Outsider explicitly subscribes to the private channel ID, it must NOT receive typing frames!
	typing_send_ws_text(t, outsider_ws, fmt.tprintf(`{{"op":"subscribe","channel_ids":["%s","%s"]}}`, priv_ch.id, boot.channel.id))

	// 1. Outsider cannot send typing to private channel over HTTP
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/typing", priv_ch.id),
		outsider_bot.token,
		fmt.tprintf(`{{"thread_root_id":"%s","label":"Intruder"}}`, priv_root.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	// 2. Outsider cannot send typing to private channel over WS
	typing_send_ws_text(
		t,
		outsider_ws,
		fmt.tprintf(`{{"op":"typing","channel_id":"%s","thread_root_id":"%s","label":"Intruder"}}`, priv_ch.id, priv_root.id),
	)
	err_txt, got_err := typing_read_until_op_type(t, outsider_ws, "error")
	testing.expect(t, got_err, "outsider WS typing to private channel must return error")
	testing.expect(t, strings.contains(err_txt, "channel not found"))

	// 3. Member Bot sends thread-scoped typing with label in private channel over HTTP
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/typing", priv_ch.id),
		member_bot.token,
		fmt.tprintf(`{{"thread_root_id":"%s","label":"VIP Visitor"}}`, priv_root.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Alice (private channel member) receives it
	ws_txt, got := typing_read_until_op_type(t, alice_ws, "ephemeral", "typing")
	testing.expect(t, got, "alice should receive private channel typing frame")
	testing.expect(t, strings.contains(ws_txt, priv_ch.id))
	testing.expect(t, strings.contains(ws_txt, priv_root.id))
	testing.expect(t, strings.contains(ws_txt, "VIP Visitor"))

	// 4. Alice sends WS typing in private channel -> Member Bot receives it
	typing_send_ws_text(
		t,
		alice_ws,
		fmt.tprintf(`{{"op":"typing","channel_id":"%s","thread_root_id":"%s"}}`, priv_ch.id, priv_root.id),
	)
	ws_txt, got = typing_read_until_op_type(t, member_ws, "ephemeral", "typing")
	testing.expect(t, got, "member_bot should receive private channel typing frame")
	// Drain member_bot's own earlier HTTP typing frame if it arrived first
	if strings.contains(ws_txt, member_bot.actor.id) {
		ws_txt, got = typing_read_until_op_type(t, member_ws, "ephemeral", "typing")
		testing.expect(t, got)
	}
	testing.expect(t, strings.contains(ws_txt, boot.actor.id))
	testing.expect(t, strings.contains(ws_txt, priv_root.id))

	// 5. Verify Outsider did NOT receive ANY private channel typing frame by sending a ping
	// and verifying the very next non-presence frame on outsider_ws is the pong (no leaked private typing)!
	typing_send_ws_text(t, outsider_ws, `{"op":"ping","ts":999}`)
	saw_pong := false
	for _ in 0 ..< 10 {
		f, fok := protocol.read_ws_frame(outsider_ws, context.temp_allocator)
		testing.expect(t, fok)
		ftxt := string(f.payload)
		testing.expect(t, !strings.contains(ftxt, priv_ch.id), "private channel typing must NEVER leak to non-member")
		testing.expect(t, !strings.contains(ftxt, "VIP Visitor"), "private channel typing label must NEVER leak to non-member")
		if strings.contains(ftxt, `"op":"pong"`) {
			saw_pong = true
			break
		}
	}
	testing.expect(t, saw_pong, "outsider should receive pong without any leaked private typing frames")
}
