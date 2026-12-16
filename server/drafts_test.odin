#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

import "awen:pq"
import "awen:protocol"

@(private)
drafts_dial_ws :: proc(t: ^testing.T, port: int, token: string) -> net.TCP_Socket {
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

@(private)
drafts_read_next_ws_event :: proc(t: ^testing.T, sock: net.TCP_Socket) -> protocol.Event {
	Ws_Evt_Env :: struct {
		op:    string         `json:"op"`,
		event: protocol.Event `json:"event"`,
	}
	for _ in 0 ..< 8 {
		f, ok := protocol.read_ws_frame(sock, context.temp_allocator)
		testing.expect(t, ok, "should read ws frame")
		env: Ws_Evt_Env
		testing.expect(t, json.unmarshal(f.payload, &env, allocator = context.temp_allocator) == nil)
		if env.op == "event" {
			return env.event
		}
	}
	testing.expect(t, false, "timed out waiting for event frame")
	return {}
}

@(private)
drafts_add_human :: proc(s: ^Store, workspace_id, handle, display_name: string) -> (actor: protocol.Actor, token: string) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	now := protocol.now_unix()
	actor = protocol.Actor{
		id           = protocol.new_id("act"),
		workspace_id = strings.clone(workspace_id),
		kind         = "human",
		handle       = strings.clone(handle),
		display_name = strings.clone(display_name),
		status       = "active",
		created_at   = now,
	}
	s.actors[actor.id] = actor
	token = issue_token_locked(s, workspace_id, actor.id, "test-human")
	return actor, token
}

@(test)
test_agent_drafts_create_list_send_edited_and_discard :: proc(t: ^testing.T) {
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

	// 1. Bootstrap workspace with human owner Ryan + spawn agent "drafter"
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"drafts-ws","workspace_name":"Drafts Studio","handle":"ryan","display_name":"Ryan"}`,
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
		`{"handle":"drafter","display_name":"Drafter Agent"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	// Humans cannot create agent drafts (403)
	st, _, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		boot.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Human trying to draft"}}`, boot.channel.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Non-member agent cannot create draft even in public #general (403)
	st, _, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Non-member agent draft"}}`, boot.channel.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Add drafter as explicit member of #general
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, agent.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Connect Ryan over WebSocket to observe agent.draft, message.created, and agent.draft_resolved
	ws_sock := drafts_dial_ws(t, port, boot.token)
	defer net.close(ws_sock)

	// 2. Agent creates Draft 1 in #general
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Proposed release summary unicorn_pending_token"}}`, boot.channel.id),
	)
	testing.expect(t, ok)
	testing.expectf(t, st == 201, "expected 201, got %d: %s", st, body)
	draft1: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &draft1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, draft1.state, "pending")
	testing.expect_value(t, draft1.agent_actor_id, agent.actor.id)
	testing.expect_value(t, draft1.channel_id, boot.channel.id)
	testing.expect_value(t, draft1.body, "Proposed release summary unicorn_pending_token")

	// WS must receive agent.draft event
	Ws_Evt_Env :: struct {
		op:    string         `json:"op"`,
		event: protocol.Event `json:"event"`,
	}
	f1, f1_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, f1_ok)
	env1: Ws_Evt_Env
	testing.expect(t, json.unmarshal(f1.payload, &env1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, env1.event.type, "agent.draft")
	testing.expect_value(t, env1.event.channel_id, boot.channel.id)
	testing.expect(t, strings.contains(env1.event.payload_json, draft1.id))

	// 3. Pending draft must be listed in GET /v1/channels/:id/drafts
	Draft_List_Resp :: struct {
		drafts: []protocol.Agent_Draft `json:"drafts"`,
	}
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/drafts", boot.channel.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	dlist: Draft_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &dlist, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(dlist.drafts), 1)
	testing.expect_value(t, dlist.drafts[0].id, draft1.id)

	// 4. Pending draft must NOT appear in search results, messages, or channel unread counts
	Search_Resp :: struct {
		hits: []protocol.Search_Hit `json:"hits"`,
	}
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/search?q=unicorn_pending_token", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	sresp: Search_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sresp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(sresp.hits), 0)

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
	mlist: Msg_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &mlist, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(mlist.messages), 0)

	Ch_List_Resp :: struct {
		channels: []protocol.Channel `json:"channels"`,
	}
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	clist: Ch_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &clist, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(clist.channels), 1)
	testing.expect_value(t, clist.channels[0].unread_count, i32(0))

	// Agent cannot self-approve its own draft (403)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/send", draft1.id), agent.token, `{}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 5. Ryan approves and sends Draft 1 without edits
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/send", draft1.id), boot.token, `{}`)
	testing.expect(t, ok)
	testing.expectf(t, st == 200, "expected 200, got %d: %s", st, body)
	send_res: Draft_Send_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &send_res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, send_res.draft.state, "sent")
	testing.expect_value(t, send_res.draft.resolved_by, boot.actor.id)
	testing.expect(t, send_res.draft.resolved_at > 0)
	testing.expect_value(t, send_res.draft.message_id, send_res.message.id)
	testing.expect_value(t, send_res.message.author_id, agent.actor.id)
	testing.expect_value(t, send_res.message.body, "Proposed release summary unicorn_pending_token")
	app1, has_app1 := send_res.message.approval.?
	testing.expect(t, has_app1, "sent draft message must carry approval metadata")
	testing.expect_value(t, app1.approved_by, boot.actor.id)
	testing.expect_value(t, app1.edited, false)
	testing.expect_value(t, app1.draft_id, draft1.id)

	// Drain message.created and agent.draft_resolved WS frames
	seen_msg_evt := false
	seen_resolved_evt := false
	for _ in 0 ..< 2 {
		f, fok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
		testing.expect(t, fok)
		env: Ws_Evt_Env
		testing.expect(t, json.unmarshal(f.payload, &env, allocator = context.temp_allocator) == nil)
		if env.event.type == "message.created" {
			seen_msg_evt = true
			testing.expect_value(t, env.event.actor_id, agent.actor.id)
			testing.expect(t, strings.contains(env.event.payload_json, `"approved_by"`))
		} else if env.event.type == "agent.draft_resolved" {
			seen_resolved_evt = true
			testing.expect_value(t, env.event.actor_id, boot.actor.id)
			testing.expect(t, strings.contains(env.event.payload_json, `"state":"sent"`))
		}
	}
	testing.expect(t, seen_msg_evt)
	testing.expect(t, seen_resolved_evt)

	// Now sent message appears in channel timeline & search, and draft is no longer pending
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/drafts", boot.channel.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	dlist = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &dlist, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(dlist.drafts), 0)

	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/search?q=unicorn_pending_token", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	sresp = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sresp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(sresp.hits), 1)
	testing.expect_value(t, sresp.hits[0].id, send_res.message.id)

	// 6. Double-resolve must be rejected (409 Conflict)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/send", draft1.id), boot.token, `{}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 409)

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/discard", draft1.id), boot.token, `{}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 409)

	// 7. Thread reply draft + edited send
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		agent.token,
		fmt.tprintf(
			`{{"channel_id":"%s","thread_root_id":"%s","body":"Original thread draft"}}`,
			boot.channel.id,
			send_res.message.id,
		),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	draft2: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &draft2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, draft2.thread_root_id, send_res.message.id)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator) // drain agent.draft

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/drafts/%s/send", draft2.id),
		boot.token,
		`{"body":"Edited thread reply approved by Ryan"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	edited_res: Draft_Send_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &edited_res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, edited_res.draft.state, "edited_sent")
	testing.expect_value(t, edited_res.draft.body, "Original thread draft")
	testing.expect_value(t, edited_res.message.author_id, agent.actor.id)
	testing.expect_value(t, edited_res.message.body, "Edited thread reply approved by Ryan")
	testing.expect_value(t, edited_res.message.thread_root_id, send_res.message.id)
	app2, has_app2 := edited_res.message.approval.?
	testing.expect(t, has_app2)
	testing.expect_value(t, app2.approved_by, boot.actor.id)
	testing.expect_value(t, app2.edited, true)
	testing.expect_value(t, app2.draft_id, draft2.id)

	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator) // drain message.created
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator) // drain agent.draft_resolved

	// Verify thread root reply_count incremented
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	mlist = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &mlist, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(mlist.messages), 1)
	testing.expect_value(t, mlist.messages[0].reply_count, i32(1))

	// 8. Discard draft: emits agent.draft_resolved, disappears from pending list, never enters search/messages
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Do not publish discarded_zebra_phrase"}}`, boot.channel.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	draft3: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &draft3, allocator = context.temp_allocator) == nil)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator) // drain agent.draft

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/discard", draft3.id), boot.token, `{}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	discarded: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &discarded, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, discarded.state, "discarded")
	testing.expect_value(t, discarded.resolved_by, boot.actor.id)
	testing.expect(t, discarded.resolved_at > 0)
	testing.expect_value(t, discarded.message_id, "")

	f_disc, f_disc_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, f_disc_ok)
	env_disc: Ws_Evt_Env
	testing.expect(t, json.unmarshal(f_disc.payload, &env_disc, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, env_disc.event.type, "agent.draft_resolved")
	testing.expect(t, strings.contains(env_disc.event.payload_json, `"state":"discarded"`))

	// Discarded draft must not appear in search or pending list, and double-resolve must fail
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/search?q=discarded_zebra_phrase", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	sresp = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sresp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(sresp.hits), 0)

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/send", draft3.id), boot.token, `{}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 409)

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/discard", draft3.id), boot.token, `{}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 409)
}

@(test)
test_agent_drafts_permissions_and_private_channel_isolation :: proc(t: ^testing.T) {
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

	// Bootstrap workspace with Ryan (agent owner), Alex (channel member), Outsider (non-member)
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"perm-ws","workspace_name":"Perm Studio","handle":"ryan","display_name":"Ryan"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	alex, alex_tok := drafts_add_human(&srv.store, boot.workspace.id, "alex", "Alex")
	_, outsider_tok := drafts_add_human(&srv.store, boot.workspace.id, "outsider", "Outsider")

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"scout","display_name":"Scout Agent"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	// Create private channel #secret-ops (Ryan is owner; Alex added; Outsider is NOT a member)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"name":"secret-ops","kind":"private","topic":"Restricted ops"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	priv_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_ch, allocator = context.temp_allocator) == nil)

	// Agent NOT yet a member of #secret-ops -> cannot create draft (403)
	st, _, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Unauthorized draft"}}`, priv_ch.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Add Alex and Scout to #secret-ops
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", priv_ch.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, alex.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", priv_ch.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, agent.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Connect Alex (member) and Outsider (non-member) over WebSocket to verify private channel broadcast isolation
	alex_ws := drafts_dial_ws(t, port, alex_tok)
	defer net.close(alex_ws)
	outsider_ws := drafts_dial_ws(t, port, outsider_tok)
	defer net.close(outsider_ws)

	// Scout now creates Draft A in #secret-ops
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Private incident update"}}`, priv_ch.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	draft_a: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &draft_a, allocator = context.temp_allocator) == nil)

	// Alex receives agent.draft for #secret-ops over WS
	alex_evt := drafts_read_next_ws_event(t, alex_ws)
	testing.expect_value(t, alex_evt.type, "agent.draft")
	testing.expect_value(t, alex_evt.channel_id, priv_ch.id)

	// Post a sentinel message in public #general; the FIRST event Outsider receives must be that
	// public message, proving Outsider did NOT receive the private #secret-ops agent.draft frame!
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"Public sentinel message"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	out_evt := drafts_read_next_ws_event(t, outsider_ws)
	testing.expect_value(t, out_evt.type, "message.created")
	testing.expect_value(t, out_evt.channel_id, boot.channel.id)

	// Outsider (non-member, non-owner) cannot list, send, or discard Draft A, nor see its event
	st, _, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/drafts", priv_ch.id),
		outsider_tok,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/drafts/%s/send", draft_a.id),
		outsider_tok,
		`{}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/drafts/%s/discard", draft_a.id),
		outsider_tok,
		`{}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	Evt_List_Resp :: struct {
		events: []protocol.Event `json:"events"`,
	}
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/events", boot.workspace.id),
		outsider_tok,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	out_evts: Evt_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &out_evts, allocator = context.temp_allocator) == nil)
	for e in out_evts.events {
		testing.expect(t, e.channel_id != priv_ch.id, "outsider must not receive private channel draft events")
	}

	// Alex (channel member, not agent owner) CAN send Draft A -> message approved_by Alex!
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/drafts/%s/send", draft_a.id),
		alex_tok,
		`{}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	alex_res: Draft_Send_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &alex_res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, alex_res.message.author_id, agent.actor.id)
	app_a, has_app_a := alex_res.message.approval.?
	testing.expect(t, has_app_a)
	testing.expect_value(t, app_a.approved_by, alex.id)
	testing.expect_value(t, app_a.edited, false)

	// Post a second public sentinel message in #general; the FIRST event Outsider receives must be
	// that public message, proving Outsider did NOT receive the private #secret-ops message.created
	// or agent.draft_resolved frames when Draft A was approved and sent!
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"Public sentinel after private draft send"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	out_evt2 := drafts_read_next_ws_event(t, outsider_ws)
	testing.expect_value(t, out_evt2.type, "message.created")
	testing.expect_value(t, out_evt2.channel_id, boot.channel.id)
	testing.expect(t, strings.contains(out_evt2.payload_json, "Public sentinel after private draft send"))

	// Agent owner (Ryan) who is NOT a member of Alex's private channel CANNOT /send a draft into it (403),
	// but CAN /discard it (without leaking private draft body in the response).
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		alex_tok,
		`{"name":"alex-private","kind":"private"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	alex_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &alex_ch, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", alex_ch.id),
		alex_tok,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, agent.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Draft in Alex private channel"}}`, alex_ch.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	draft_b: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &draft_b, allocator = context.temp_allocator) == nil)

	// Ryan (agent owner, NOT a member of alex-private) CANNOT /send Draft B -> 403 Forbidden
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/drafts/%s/send", draft_b.id),
		boot.token,
		`{"body":"Injected by non-member owner"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Ryan (agent owner) discards Draft B -> 200 OK (and body is redacted for non-member)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/drafts/%s/discard", draft_b.id),
		boot.token,
		`{}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	disc_b: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &disc_b, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, disc_b.state, "discarded")
	testing.expect_value(t, disc_b.resolved_by, boot.actor.id)
	testing.expect_value(t, disc_b.body, "")
}

@(test)
test_agent_drafts_guardrails_paused_archived_and_send_revalidation :: proc(t: ^testing.T) {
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

	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"guard-ws","workspace_name":"Guard Studio","handle":"ryan","display_name":"Ryan"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"guardbot","display_name":"Guard Bot"}`,
	)
	testing.expect(t, ok && st == 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	// Create a dedicated public channel #ops
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"name":"ops","kind":"public"}`,
	)
	testing.expect(t, ok && st == 201)
	ops_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ops_ch, allocator = context.temp_allocator) == nil)

	// 1. Agent not yet a member of public #ops cannot create draft (403)
	st, _, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Not a member yet"}}`, ops_ch.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Join agent to #ops and #general
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", ops_ch.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, agent.actor.id),
	)
	testing.expect(t, ok && st == 200)
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, agent.actor.id),
	)
	testing.expect(t, ok && st == 200)

	// 2. Paused agent gets 409 "agent is paused" when creating draft
	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", agent.actor.id),
		boot.token,
		`{"enabled":false}`,
	)
	testing.expect(t, ok && st == 200)

	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Draft while paused"}}`, ops_ch.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 409)
	testing.expect(t, strings.contains(body, "agent is paused"))

	// Unpause agent
	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", agent.actor.id),
		boot.token,
		`{"enabled":true}`,
	)
	testing.expect(t, ok && st == 200)

	// Create a pending draft in #ops BEFORE archiving #ops
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Pending before archive"}}`, ops_ch.id),
	)
	testing.expect(t, ok && st == 201)
	draft_pre_arch: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &draft_pre_arch, allocator = context.temp_allocator) == nil)

	// 3. Archiving #ops blocks BOTH creating new drafts AND sending existing pending drafts (400)
	st, _, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/channels/%s", ops_ch.id), boot.token, `{"archived":true}`)
	testing.expect(t, ok && st == 200)

	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Draft in archived channel"}}`, ops_ch.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)
	testing.expect(t, strings.contains(body, "channel is archived"))

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/drafts/%s/send", draft_pre_arch.id),
		boot.token,
		`{}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)
	testing.expect(t, strings.contains(body, "channel is archived"))

	// 4. Removing agent from a private channel blocks /send on an already-pending draft (403)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"name":"priv-guard","kind":"private"}`,
	)
	testing.expect(t, ok && st == 201)
	priv_guard: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_guard, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", priv_guard.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, agent.actor.id),
	)
	testing.expect(t, ok && st == 200)

	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Pending before removal"}}`, priv_guard.id),
	)
	testing.expect(t, ok && st == 201)
	draft_pre_rm: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &draft_pre_rm, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"DELETE",
		fmt.tprintf("/v1/channels/%s/members/%s", priv_guard.id, agent.actor.id),
		boot.token,
		"",
	)
	testing.expect(t, ok && st == 200)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/drafts/%s/send", draft_pre_rm.id),
		boot.token,
		`{}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Re-add agent, then revoke agent -> /send must fail (400)
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", priv_guard.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, agent.actor.id),
	)
	testing.expect(t, ok && st == 200)

	st, _, ok = test_http_call(
		port,
		"DELETE",
		fmt.tprintf("/v1/workspaces/%s/actors/%s", boot.workspace.id, agent.actor.id),
		boot.token,
		"",
	)
	testing.expect(t, ok && st == 200)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/drafts/%s/send", draft_pre_rm.id),
		boot.token,
		`{}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)
}

@(test)
test_agent_drafts_postgres_persistence :: proc(t: ^testing.T) {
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
	agent: Agent_Result
	pending_draft: protocol.Agent_Draft
	sent_res: Draft_Send_Result

	{
		srv1 := new(Server)
		defer free(srv1)
		err := server_init(srv1, Config{host = "127.0.0.1", port = 0, database_url = db_url})
		testing.expect_value(t, err, "")
		server_start_async(srv1)
		defer server_stop(srv1)
		p := srv1.bound_port

		st, body, ok := test_http_call(
			p,
			"POST",
			"/v1/auth/bootstrap",
			"",
			`{"slug":"pg-drafts","workspace_name":"PG Drafts","handle":"ryan","display_name":"Ryan"}`,
		)
		testing.expect(t, ok && st == 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
			boot.token,
			`{"handle":"pgbot","display_name":"PG Bot"}`,
		)
		testing.expect(t, ok && st == 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

		// Add pgbot as explicit member of #general
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, agent.actor.id),
		)
		testing.expect(t, ok && st == 200)

		// Create 2 drafts: leave one pending, send one edited
		st, body, ok = test_http_call(
			p,
			"POST",
			"/v1/agents/me/drafts",
			agent.token,
			fmt.tprintf(`{{"channel_id":"%s","body":"PG pending draft pg_only_draft_word"}}`, boot.channel.id),
		)
		testing.expect(t, ok && st == 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &pending_draft, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call(
			p,
			"POST",
			"/v1/agents/me/drafts",
			agent.token,
			fmt.tprintf(`{{"channel_id":"%s","body":"Original PG draft"}}`, boot.channel.id),
		)
		testing.expect(t, ok && st == 201)
		d2: protocol.Agent_Draft
		testing.expect(t, json.unmarshal(transmute([]byte)body, &d2, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/drafts/%s/send", d2.id),
			boot.token,
			`{"body":"Edited PG approved message"}`,
		)
		testing.expect(t, ok && st == 200)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &sent_res, allocator = context.temp_allocator) == nil)
	}

	// Restart against Postgres and verify pending draft, approval metadata, search exclusion, and double-resolve rejection
	{
		srv2 := new(Server)
		defer free(srv2)
		err := server_init(srv2, Config{host = "127.0.0.1", port = 0, database_url = db_url})
		testing.expect_value(t, err, "")
		server_start_async(srv2)
		defer server_stop(srv2)
		p := srv2.bound_port

		Draft_List_Resp :: struct {
			drafts: []protocol.Agent_Draft `json:"drafts"`,
		}
		st, body, ok := test_http_call(p, "GET", fmt.tprintf("/v1/channels/%s/drafts", boot.channel.id), boot.token, "")
		testing.expect(t, ok && st == 200)
		dlist: Draft_List_Resp
		testing.expect(t, json.unmarshal(transmute([]byte)body, &dlist, allocator = context.temp_allocator) == nil)
		testing.expect_value(t, len(dlist.drafts), 1)
		testing.expect_value(t, dlist.drafts[0].id, pending_draft.id)

		// Pending draft excluded from Postgres FTS search
		Search_Resp :: struct {
			hits: []protocol.Search_Hit `json:"hits"`,
		}
		st, body, ok = test_http_call(
			p,
			"GET",
			fmt.tprintf("/v1/workspaces/%s/search?q=pg_only_draft_word", boot.workspace.id),
			boot.token,
			"",
		)
		testing.expect(t, ok && st == 200)
		sresp: Search_Resp
		testing.expect(t, json.unmarshal(transmute([]byte)body, &sresp, allocator = context.temp_allocator) == nil)
		testing.expect_value(t, len(sresp.hits), 0)

		// Hydrated message retains approval metadata
		Msg_List_Resp :: struct {
			messages: []protocol.Message `json:"messages"`,
		}
		st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, "")
		testing.expect(t, ok && st == 200)
		mlist: Msg_List_Resp
		testing.expect(t, json.unmarshal(transmute([]byte)body, &mlist, allocator = context.temp_allocator) == nil)
		testing.expect_value(t, len(mlist.messages), 1)
		app, has_app := mlist.messages[0].approval.?
		testing.expect(t, has_app)
		testing.expect_value(t, app.approved_by, boot.actor.id)
		testing.expect_value(t, app.edited, true)
		testing.expect_value(t, app.draft_id, sent_res.draft.id)

		// Already-sent draft cannot be double-resolved after restart
		st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/drafts/%s/send", sent_res.draft.id), boot.token, `{}`)
		testing.expect(t, ok)
		testing.expect_value(t, st, 409)
	}
}
