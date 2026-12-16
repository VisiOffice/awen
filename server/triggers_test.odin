#+test
package server

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "awen:pq"
import "awen:protocol"

@(private)
trigger_dial_ws :: proc(t: ^testing.T, port: int, token: string) -> net.TCP_Socket {
	sock, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	testing.expect(t, derr == nil, "ws dial should succeed")

	req := fmt.tprintf(
		"GET /v1/ws?token=%s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
		token,
		port,
	)
	testing.expect(t, protocol.send_all(sock, transmute([]byte)req))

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
	testing.expect(t, hok)
	testing.expect(t, strings.contains(string(hello.payload), `"op":"hello"`))
	return sock
}

@(private)
trigger_poll :: proc(
	t: ^testing.T,
	port: int,
	token: string,
	wait_secs := 0,
) -> (
	status: int,
	delivery: protocol.Agent_Trigger_Delivery,
) {
	path := fmt.tprintf("/v1/agents/me/triggers?wait=%d", wait_secs)
	st, body, ok := test_http_call(port, "GET", path, token, "")
	testing.expect(t, ok)
	if st == 200 {
		testing.expectf(
			t,
			json.unmarshal(transmute([]byte)body, &delivery, allocator = context.temp_allocator) == nil,
			"failed to unmarshal trigger delivery: %s",
			body,
		)
	}
	return st, delivery
}

@(private)
trigger_ack :: proc(
	t: ^testing.T,
	port: int,
	token: string,
	trigger_id: string,
	result: string,
) -> (
	status: int,
	body: string,
) {
	st, resp_body, ok := test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/agents/me/triggers/%s/ack", trigger_id),
		token,
		fmt.tprintf(`{{"result":"%s"}}`, result),
	)
	testing.expect(t, ok)
	return st, resp_body
}

@(test)
test_trigger_mention_membership_self_dedup_dm_and_thread_reply :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	// Bootstrap workspace + human Alice.
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"trig-co","workspace_name":"Trig Co","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	// Spawn @scout and @builder.
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id), boot.token, `{"handle":"scout","display_name":"Scout"}`)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id), boot.token, `{"handle":"builder","display_name":"Builder"}`)
	testing.expect(t, ok && st == 201)
	builder: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &builder, allocator = context.temp_allocator) == nil)

	// Human cannot consume triggers -> 403.
	st, _ = trigger_poll(t, port, boot.token, 0)
	testing.expect_value(t, st, 403)

	// 1. Non-member @scout in public #general gets ZERO triggers.
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"Hey @scout can you see this?"}`,
	)
	testing.expect(t, ok && st == 201)

	pst, del := trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	_, has_tr := del.trigger.?
	testing.expect(t, !has_tr, "non-member agent must receive no trigger")

	// 2. Add @scout and @builder as explicit members of #general.
	for ag_id in ([]string{scout.actor.id, builder.actor.id}) {
		st, _, ok = test_http_call(
			port,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, ag_id),
		)
		testing.expect(t, ok && st == 200)
	}

	// Mention @scout twice in one message -> EXACTLY ONE trigger with rich context.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"Hey @scout and @Scout, what did we decide about pricing?"}`,
	)
	testing.expect(t, ok && st == 201)
	m_mention: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &m_mention, allocator = context.temp_allocator) == nil)

	pst, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	tr, ok_tr := del.trigger.?
	testing.expect(t, ok_tr, "member @scout must receive a trigger")
	testing.expect_value(t, tr.kind, "mention")
	testing.expect_value(t, tr.state, "claimed")
	testing.expect_value(t, tr.agent_actor_id, scout.actor.id)
	testing.expect_value(t, tr.channel_id, boot.channel.id)
	testing.expect_value(t, tr.message_id, m_mention.id)
	testing.expect_value(t, tr.thread_root_id, m_mention.id)
	testing.expect_value(t, tr.hop_count, i32(0))
	testing.expect_value(t, tr.source_seq, m_mention.seq)

	ctx, ok_ctx := del.ctx.?
	testing.expect(t, ok_ctx)
	testing.expect_value(t, ctx.channel_name, "general")
	testing.expect_value(t, ctx.channel_topic, "Workspace-wide announcements and collaboration")
	testing.expect_value(t, ctx.thread_root_id, m_mention.id)
	ctx_msg, ok_cm := ctx.message.?
	testing.expect(t, ok_cm)
	testing.expect_value(t, ctx_msg.id, m_mention.id)
	ctx_auth, ok_ca := ctx.author.?
	testing.expect(t, ok_ca)
	testing.expect_value(t, ctx_auth.handle, "alice")

	// Second poll returns null (exactly one trigger, no dedup duplicate).
	pst, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	_, has_tr2 := del.trigger.?
	testing.expect(t, !has_tr2, "duplicate mention in same message must not create second trigger")

	// Builder cannot ack Scout's trigger (403); invalid result returns 400; Scout acks done -> 200; double-ack -> 409.
	st, _ = trigger_ack(t, port, builder.token, tr.id, "done")
	testing.expect_value(t, st, 403)

	st, _ = trigger_ack(t, port, scout.token, tr.id, "bogus")
	testing.expect_value(t, st, 400)

	ack_st, ack_body := trigger_ack(t, port, scout.token, tr.id, "done")
	testing.expect_value(t, ack_st, 200)
	acked: protocol.Agent_Trigger
	testing.expect(t, json.unmarshal(transmute([]byte)ack_body, &acked, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, acked.state, "done")
	testing.expect(t, acked.completed_at > 0)

	st, _ = trigger_ack(t, port, scout.token, tr.id, "done")
	testing.expect_value(t, st, 409)

	// 3. No self-triggers: Scout mentions itself -> zero triggers.
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		scout.token,
		`{"body":"@scout talking to myself"}`,
	)
	testing.expect(t, ok && st == 201)

	pst, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	_, has_self := del.trigger.?
	testing.expect(t, !has_self, "agent must never trigger itself")

	// 4. Thread reply triggers:
	// (a) Reply in a thread Scout posted in (without @scout mention) triggers Scout with kind="thread_reply".
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		scout.token,
		fmt.tprintf(`{{"body":"Here is the pricing decision.","thread_root_id":"%s"}}`, m_mention.id),
	)
	testing.expect(t, ok && st == 201)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"body":"Thanks, can you break down enterprise tier?","thread_root_id":"%s"}}`, m_mention.id),
	)
	testing.expect(t, ok && st == 201)
	m_reply: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &m_reply, allocator = context.temp_allocator) == nil)

	pst, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	tr_rep, ok_rep := del.trigger.?
	testing.expect(t, ok_rep, "reply in thread Scout participated in must trigger Scout")
	testing.expect_value(t, tr_rep.kind, "thread_reply")
	testing.expect_value(t, tr_rep.thread_root_id, m_mention.id)
	testing.expect_value(t, tr_rep.message_id, m_reply.id)
	st, _ = trigger_ack(t, port, scout.token, tr_rep.id, "done")
	testing.expect_value(t, st, 200)

	// (b) Reply in a thread Scout started (without @scout mention) also triggers Scout.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		scout.token,
		`{"body":"Daily build report is ready."}`,
	)
	testing.expect(t, ok && st == 201)
	scout_root: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout_root, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"body":"Any flaky tests?","thread_root_id":"%s"}}`, scout_root.id),
	)
	testing.expect(t, ok && st == 201)

	pst, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	tr_started, ok_started := del.trigger.?
	testing.expect(t, ok_started, "reply in thread Scout started must trigger Scout")
	testing.expect_value(t, tr_started.kind, "thread_reply")
	testing.expect_value(t, tr_started.thread_root_id, scout_root.id)
	st, _ = trigger_ack(t, port, scout.token, tr_started.id, "done")
	testing.expect_value(t, st, 200)

	// 5. DM trigger + dedup across DM + mention + thread_reply.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/dms", boot.workspace.id),
		boot.token,
		fmt.tprintf(`{{"participant_actor_ids":["%s"]}}`, scout.actor.id),
	)
	testing.expect(t, ok && (st == 200 || st == 201))
	dm_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &dm_ch, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", dm_ch.id),
		boot.token,
		`{"body":"Can you summarize today's commits?"}`,
	)
	testing.expect(t, ok && st == 201)

	pst, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	tr_dm, ok_dm := del.trigger.?
	testing.expect(t, ok_dm, "DM message must trigger agent")
	testing.expect_value(t, tr_dm.kind, "dm")
	st, _ = trigger_ack(t, port, scout.token, tr_dm.id, "done")
	testing.expect_value(t, st, 200)

	// Scout posts in DM -> no self-trigger, then Alice replies in that DM thread AND mentions @scout -> 1 deduped trigger.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", dm_ch.id),
		scout.token,
		`{"body":"Sure, 3 commits landed."}`,
	)
	testing.expect(t, ok && st == 201)
	dm_root: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &dm_root, allocator = context.temp_allocator) == nil)

	pst, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	_, has_dm_self := del.trigger.?
	testing.expect(t, !has_dm_self, "DM self-message must not self-trigger")

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", dm_ch.id),
		boot.token,
		fmt.tprintf(`{{"body":"@scout thanks!","thread_root_id":"%s"}}`, dm_root.id),
	)
	testing.expect(t, ok && st == 201)

	pst, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	tr_combo, ok_combo := del.trigger.?
	testing.expect(t, ok_combo)
	testing.expect_value(t, tr_combo.kind, "mention")
	st, _ = trigger_ack(t, port, scout.token, tr_combo.id, "done")
	testing.expect_value(t, st, 200)

	pst, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	_, has_combo2 := del.trigger.?
	testing.expect(t, !has_combo2, "mention+dm+thread_reply on same message must dedup to 1 trigger")

	// 6. Approved agent draft triggers another mentioned agent (with hop_count=1) and never self-triggers.
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		scout.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"@builder please deploy release 0.4"}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 201)
	draft: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &draft, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/send", draft.id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)

	pst, del = trigger_poll(t, port, builder.token, 0)
	testing.expect_value(t, pst, 200)
	tr_b, ok_b := del.trigger.?
	testing.expect(t, ok_b, "approved draft mentioning @builder must trigger Builder")
	testing.expect_value(t, tr_b.kind, "mention")
	testing.expect_value(t, tr_b.hop_count, i32(1))
	st, _ = trigger_ack(t, port, builder.token, tr_b.id, "done")
	testing.expect_value(t, st, 200)

	pst, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	_, has_s := del.trigger.?
	testing.expect(t, !has_s, "approved draft must not self-trigger drafting agent")
}

@(test)
test_trigger_hop_limit_stops_at_three_and_human_resets :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	st, body, ok := test_http_call(port, "POST", "/v1/auth/bootstrap", "", `{"slug":"hop-co","handle":"alice"}`)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id), boot.token, `{"handle":"scout"}`)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id), boot.token, `{"handle":"builder"}`)
	testing.expect(t, ok && st == 201)
	builder: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &builder, allocator = context.temp_allocator) == nil)

	for ag_id in ([]string{scout.actor.id, builder.actor.id}) {
		st, _, ok = test_http_call(
			port,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, ag_id),
		)
		testing.expect(t, ok && st == 200)
	}

	// Human starts thread addressing @scout -> hop_count 0.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"@scout please ask builder about the deploy"}`,
	)
	testing.expect(t, ok && st == 201)
	root: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &root, allocator = context.temp_allocator) == nil)

	del: protocol.Agent_Trigger_Delivery
	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	t0, ok0 := del.trigger.?
	testing.expect(t, ok0)
	testing.expect_value(t, t0.hop_count, i32(0))
	st, _ = trigger_ack(t, port, scout.token, t0.id, "done")
	testing.expect_value(t, st, 200)

	// Hop 1: Scout replies @builder -> hop_count 1.
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		scout.token,
		fmt.tprintf(`{{"body":"@builder status?","thread_root_id":"%s"}}`, root.id),
	)
	testing.expect(t, ok && st == 201)

	st, del = trigger_poll(t, port, builder.token, 0)
	testing.expect_value(t, st, 200)
	t1, ok1 := del.trigger.?
	testing.expect(t, ok1)
	testing.expect_value(t, t1.hop_count, i32(1))
	st, _ = trigger_ack(t, port, builder.token, t1.id, "done")
	testing.expect_value(t, st, 200)

	// Hop 2: Builder replies @scout -> hop_count 2.
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		builder.token,
		fmt.tprintf(`{{"body":"@scout build is green","thread_root_id":"%s"}}`, root.id),
	)
	testing.expect(t, ok && st == 201)

	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	t2, ok2 := del.trigger.?
	testing.expect(t, ok2)
	testing.expect_value(t, t2.hop_count, i32(2))
	st, _ = trigger_ack(t, port, scout.token, t2.id, "done")
	testing.expect_value(t, st, 200)

	// Hop 3: Scout replies @builder -> hop_count 3 (final allowed hop).
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		scout.token,
		fmt.tprintf(`{{"body":"@builder verify canary","thread_root_id":"%s"}}`, root.id),
	)
	testing.expect(t, ok && st == 201)

	st, del = trigger_poll(t, port, builder.token, 0)
	testing.expect_value(t, st, 200)
	t3, ok3 := del.trigger.?
	testing.expect(t, ok3)
	testing.expect_value(t, t3.hop_count, i32(3))
	st, _ = trigger_ack(t, port, builder.token, t3.id, "done")
	testing.expect_value(t, st, 200)

	// Hop 4: Builder replies @scout -> STOPPED (exceeds default hop limit 3)!
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		builder.token,
		fmt.tprintf(`{{"body":"@scout canary looks good","thread_root_id":"%s"}}`, root.id),
	)
	testing.expect(t, ok && st == 201)

	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	_, ok4 := del.trigger.?
	testing.expect(t, !ok4, "agent-to-agent chain must stop after hop 3")

	// Human jumps back into thread -> resets hop chain to 0!
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"body":"@scout great, please ask builder about rollback plan","thread_root_id":"%s"}}`, root.id),
	)
	testing.expect(t, ok && st == 201)

	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	t5, ok5 := del.trigger.?
	testing.expect(t, ok5, "human reply must reset hop chain")
	testing.expect_value(t, t5.hop_count, i32(0))
	st, _ = trigger_ack(t, port, scout.token, t5.id, "done")
	testing.expect_value(t, st, 200)

	// Drain Builder's thread_reply trigger from Alice's message (hop 0) before testing Scout -> Builder hop 1.
	st, del = trigger_poll(t, port, builder.token, 0)
	testing.expect_value(t, st, 200)
	if t5b, ok5b := del.trigger.?; ok5b {
		testing.expect_value(t, t5b.hop_count, i32(0))
		st, _ = trigger_ack(t, port, builder.token, t5b.id, "done")
		testing.expect_value(t, st, 200)
	}

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		scout.token,
		fmt.tprintf(`{{"body":"@builder what is the rollback plan?","thread_root_id":"%s"}}`, root.id),
	)
	testing.expect(t, ok && st == 201)

	st, del = trigger_poll(t, port, builder.token, 0)
	testing.expect_value(t, st, 200)
	t6, ok6 := del.trigger.?
	testing.expect(t, ok6)
	testing.expect_value(t, t6.hop_count, i32(1))
}

@(test)
test_trigger_claim_timeout_redelivery_and_no_double_processing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(srv, Config{host = "127.0.0.1", port = 0, trigger_claim_timeout_secs = 10}),
		"",
	)
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	st, body, ok := test_http_call(port, "POST", "/v1/auth/bootstrap", "", `{"slug":"redeliv-co","handle":"alice"}`)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id), boot.token, `{"handle":"scout"}`)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
	)
	testing.expect(t, ok && st == 200)

	// Alice mentions @scout.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"@scout run diagnostics"}`,
	)
	testing.expect(t, ok && st == 201)
	root: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &root, allocator = context.temp_allocator) == nil)

	// Consumer 1 claims trigger, then "crashes" before acking.
	del: protocol.Agent_Trigger_Delivery
	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	tr1, ok1 := del.trigger.?
	testing.expect(t, ok1)
	testing.expect_value(t, tr1.state, "claimed")

	// While claim is fresh, Consumer 2 cannot double-claim it.
	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	_, ok_busy := del.trigger.?
	testing.expect(t, !ok_busy, "in-flight claimed trigger must not be double-claimed")

	// Before timeout expires, requeue does nothing.
	testing.expect_value(t, server_requeue_expired_triggers(srv, tr1.claimed_at + 9), 0)

	// Once claim timeout expires, trigger returns to pending and is redelivered to Consumer 2.
	testing.expect_value(t, server_requeue_expired_triggers(srv, tr1.claimed_at + 10), 1)

	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	tr2, ok2 := del.trigger.?
	testing.expect(t, ok2, "expired claimed trigger must be redelivered")
	testing.expect_value(t, tr2.id, tr1.id)
	testing.expect_value(t, tr2.state, "claimed")

	// Consumer 2 posts idempotent reply (using trigger ID as client_nonce) and acks done.
	reply_payload := fmt.tprintf(
		`{{"body":"Diagnostics all green","thread_root_id":"%s","client_nonce":"%s"}}`,
		root.id,
		tr2.id,
	)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), scout.token, reply_payload)
	testing.expect(t, ok && st == 201)
	// Even if retried with same nonce, reply is posted only once (200 idempotent replay).
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), scout.token, reply_payload)
	testing.expect(t, ok && st == 200)

	st, _ = trigger_ack(t, port, scout.token, tr2.id, "done")
	testing.expect_value(t, st, 200)

	// Stale ack from crashed Consumer 1 is rejected (409).
	st, _ = trigger_ack(t, port, scout.token, tr1.id, "done")
	testing.expect_value(t, st, 409)

	// After done, advancing time never redelivers it again.
	testing.expect_value(t, server_requeue_expired_triggers(srv, tr2.claimed_at + 1000), 0)
	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	_, ok3 := del.trigger.?
	testing.expect(t, !ok3)

	// Verify reply was posted exactly once in the thread.
	Msgs_Resp :: struct {
		messages: []protocol.Message `json:"messages"`,
	}
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/messages?thread_root_id=%s", boot.channel.id, root.id),
		boot.token,
		"",
	)
	testing.expect(t, ok && st == 200)
	mresp: Msgs_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &mresp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(mresp.messages), 1)

	// Also verify ack with result="failed" transitions to terminal "failed" state (no hot crash loop).
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"@scout fail this one"}`,
	)
	testing.expect(t, ok && st == 201)

	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	tr_f, ok_f := del.trigger.?
	testing.expect(t, ok_f)
	fbody: string
	st, fbody = trigger_ack(t, port, scout.token, tr_f.id, "failed")
	testing.expect_value(t, st, 200)
	failed_tr: protocol.Agent_Trigger
	testing.expect(t, json.unmarshal(transmute([]byte)fbody, &failed_tr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, failed_tr.state, "failed")
	testing.expect_value(t, server_requeue_expired_triggers(srv, tr_f.claimed_at + 1000), 0)
}

@(test)
test_trigger_paused_agent_and_daily_turn_budget_dropped :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	st, body, ok := test_http_call(port, "POST", "/v1/auth/bootstrap", "", `{"slug":"budget-co","handle":"alice"}`)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"scout","enabled":false,"daily_turn_budget":2}`,
	)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
	)
	testing.expect(t, ok && st == 200)

	// 1. Paused agent gets NO triggers at all.
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"@scout while paused"}`,
	)
	testing.expect(t, ok && st == 201)

	del: protocol.Agent_Trigger_Delivery
	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	_, ok_p := del.trigger.?
	testing.expect(t, !ok_p, "paused agent must receive no trigger")
	{
		sync.mutex_lock(&srv.store.mu)
		testing.expect_value(t, len(srv.store.agent_triggers), 0)
		sync.mutex_unlock(&srv.store.mu)
	}

	// 2. Resume agent (daily_turn_budget = 2).
	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", scout.actor.id),
		boot.token,
		`{"enabled":true}`,
	)
	testing.expect(t, ok && st == 200)

	// Send 3 mentions: first 2 succeed, 3rd exceeds daily_turn_budget and is recorded as "dropped".
	for i in 1 ..= 3 {
		st, _, ok = test_http_call(
			port,
			"POST",
			fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"body":"@scout task #%d"}}`, i),
		)
		testing.expect(t, ok && st == 201)
	}

	// Claim and ack #1 and #2.
	for i in 1 ..= 2 {
		st, del = trigger_poll(t, port, scout.token, 0)
		testing.expect_value(t, st, 200)
		tr, has := del.trigger.?
		testing.expectf(t, has, "expected trigger #%d within budget", i)
		st, _ = trigger_ack(t, port, scout.token, tr.id, "done")
		testing.expect_value(t, st, 200)
	}

	// #3 must NOT be delivered (it was recorded as "dropped").
	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	_, has3 := del.trigger.?
	testing.expect(t, !has3, "over-budget trigger must not be delivered")

	dropped_count := 0
	done_count := 0
	{
		sync.mutex_lock(&srv.store.mu)
		for _, tr in srv.store.agent_triggers {
			if tr.state == "dropped" {
				dropped_count += 1
			} else if tr.state == "done" {
				done_count += 1
			}
		}
		sync.mutex_unlock(&srv.store.mu)
	}
	testing.expect_value(t, done_count, 2)
	testing.expect_value(t, dropped_count, 1)
}

@(test)
test_trigger_long_poll_ws_agent_only_and_automation_run :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	st, body, ok := test_http_call(port, "POST", "/v1/auth/bootstrap", "", `{"slug":"lp-co","handle":"alice"}`)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id), boot.token, `{"handle":"scout"}`)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id), boot.token, `{"handle":"builder"}`)
	testing.expect(t, ok && st == 201)
	builder: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &builder, allocator = context.temp_allocator) == nil)

	for ag_id in ([]string{scout.actor.id, builder.actor.id}) {
		st, _, ok = test_http_call(
			port,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, ag_id),
		)
		testing.expect(t, ok && st == 200)
	}

	// Connect Alice, Scout, and Builder over WebSocket.
	alice_ws := trigger_dial_ws(t, port, boot.token)
	defer net.close(alice_ws)
	scout_ws := trigger_dial_ws(t, port, scout.token)
	defer net.close(scout_ws)
	_, _ = protocol.read_ws_frame(alice_ws, context.temp_allocator) // drain scout presence
	builder_ws := trigger_dial_ws(t, port, builder.token)
	defer net.close(builder_ws)
	_, _ = protocol.read_ws_frame(alice_ws, context.temp_allocator) // drain builder presence
	_, _ = protocol.read_ws_frame(scout_ws, context.temp_allocator) // drain builder presence

	// Start a blocking HTTP long-poll (`wait=5`) for Scout on a background thread.
	Poll_Arg :: struct {
		port:    int,
		token:   string,
		status:  int,
		body:    string,
		ok:      bool,
		elapsed: time.Duration,
	}
	poll_arg := new(Poll_Arg)
	defer free(poll_arg)
	poll_arg.port = port
	poll_arg.token = strings.clone(scout.token)
	defer delete(poll_arg.token)

	poll_thr := thread.create_and_start_with_poly_data(poll_arg, proc(a: ^Poll_Arg) {
		defer free_all(context.temp_allocator)
		start := time.now()
		st, b, ok := test_http_call(a.port, "GET", "/v1/agents/me/triggers?wait=5", a.token, "")
		a.elapsed = time.since(start)
		a.status = st
		a.body = strings.clone(b)
		a.ok = ok
	})

	// Give the long-poll thread time to enter cond_wait.
	time.sleep(100 * time.Millisecond)

	// Store mutex MUST NOT be held while long-poll is sleeping: Alice's requests complete immediately.
	st, _, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id), boot.token, "")
	testing.expect(t, ok && st == 200)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"@scout wake up immediately"}`,
	)
	testing.expect(t, ok && st == 201)

	thread.join(poll_thr)
	thread.destroy(poll_thr)
	defer delete(poll_arg.body)

	testing.expect(t, poll_arg.ok)
	testing.expect_value(t, poll_arg.status, 200)
	testing.expect(t, poll_arg.elapsed < 3 * time.Second, "long-poll must wake up immediately instead of waiting full timeout")

	del: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)poll_arg.body, &del, allocator = context.temp_allocator) == nil)
	tr, has_tr := del.trigger.?
	testing.expect(t, has_tr)
	testing.expect_value(t, tr.kind, "mention")
	st, _ = trigger_ack(t, port, scout.token, tr.id, "done")
	testing.expect_value(t, st, 200)

	// Verify WebSocket delivery: Scout receives message.created + agent.trigger;
	// Alice and Builder receive ONLY message.created (NO agent.trigger!).
	Ws_Env :: struct {
		op:    string         `json:"op"`,
		event: protocol.Event `json:"event"`,
	}

	saw_scout_trigger := false
	for _ in 0 ..< 2 {
		f, fok := protocol.read_ws_frame(scout_ws, context.temp_allocator)
		testing.expect(t, fok)
		env: Ws_Env
		testing.expect(t, json.unmarshal(f.payload, &env, allocator = context.temp_allocator) == nil)
		if env.event.type == "agent.trigger" {
			saw_scout_trigger = true
			testing.expect_value(t, env.event.actor_id, scout.actor.id)
		}
	}
	testing.expect(t, saw_scout_trigger, "target agent must receive agent.trigger over WebSocket")

	// Drain message.created on Alice and Builder, then send ping and verify next frame is pong (no agent.trigger leaked).
	Ping_Cmd :: struct {
		op: string `json:"op"`,
		ts: i64    `json:"ts"`,
	}
	ping_bytes, _ := json.marshal(Ping_Cmd{op = "ping", ts = 99}, allocator = context.temp_allocator)

	for sock in ([]net.TCP_Socket{alice_ws, builder_ws}) {
		f_msg, fm_ok := protocol.read_ws_frame(sock, context.temp_allocator)
		testing.expect(t, fm_ok)
		testing.expect(t, strings.contains(string(f_msg.payload), `"type":"message.created"`))

		testing.expect(t, protocol.send_all(sock, protocol.encode_ws_frame(.Text, ping_bytes, [4]byte{1, 2, 3, 4}, context.temp_allocator)))
		f_pong, fp_ok := protocol.read_ws_frame(sock, context.temp_allocator)
		testing.expect(t, fp_ok)
		testing.expect(t, strings.contains(string(f_pong.payload), `"op":"pong"`), "agent.trigger must not leak to other actors")
	}

	// Verify automation dispatch creates a durable `automation_run` trigger consumable via GET /v1/agents/me/triggers.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/automations", boot.workspace.id),
		boot.token,
		fmt.tprintf(
			`{{"agent_actor_id":"%s","schedule":"0 9 * * 1","channel_id":"%s","prompt":"Post Monday metrics summary"}}`,
			scout.actor.id,
			boot.channel.id,
		),
	)
	testing.expect(t, ok && st == 201)
	auto: protocol.Agent_Automation
	testing.expect(t, json.unmarshal(transmute([]byte)body, &auto, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/automations/%s/run", auto.id), boot.token, "")
	testing.expect(t, ok && st == 200)

	auto_del: protocol.Agent_Trigger_Delivery
	st, auto_del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	auto_tr, has_auto := auto_del.trigger.?
	testing.expect(t, has_auto, "automation dispatch must create durable automation_run trigger")
	testing.expect_value(t, auto_tr.kind, "automation_run")
	testing.expect_value(t, auto_tr.automation_id, auto.id)
	testing.expect_value(t, auto_tr.prompt, "Post Monday metrics summary")
	auto_ctx, has_actx := auto_del.ctx.?
	testing.expect(t, has_actx)
	testing.expect_value(t, auto_ctx.prompt, "Post Monday metrics summary")
	testing.expect_value(t, auto_ctx.channel_name, "general")
	st, _ = trigger_ack(t, port, scout.token, auto_tr.id, "done")
	testing.expect_value(t, st, 200)
}

@(test)
test_trigger_postgres_persistence_and_restart_redelivery :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	pg_test_lock()
	db_url, has_db := os.lookup_env("AWEN_TEST_DATABASE_URL", context.temp_allocator)
	if !has_db || db_url == "" {
		return
	}

	// Reset test database cleanly.
	{
		conn, cerr := pq.connect(db_url)
		testing.expect_value(t, cerr, "")
		if cerr != "" {
			return
		}
		defer pq.close(conn)
		testing.expect_value(t, pg_run_migrations(conn), "")
		testing.expect_value(t, pq.exec_sql(conn, "TRUNCATE TABLE workspaces CASCADE"), "")
	}

	boot: Bootstrap_Result
	scout: Agent_Result
	tr1_id := ""
	tr2_id := ""
	tr2_claimed_at: i64 = 0

	// Phase 1: Create 3 triggers (budget=2): #1 done, #2 claimed (unacked crash), #3 dropped.
	{
		srv1 := new(Server)
		defer free(srv1)
		testing.expect_value(t, server_init(srv1, Config{host = "127.0.0.1", port = 0, database_url = db_url, trigger_claim_timeout_secs = 10}), "")
		server_start_async(srv1)
		defer server_stop(srv1)
		p := srv1.bound_port

		st, body, ok := test_http_call(p, "POST", "/v1/auth/bootstrap", "", `{"slug":"pg-trig","handle":"owner"}`)
		testing.expect(t, ok && st == 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
			boot.token,
			`{"handle":"pgscout","daily_turn_budget":2}`,
		)
		testing.expect(t, ok && st == 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
		)
		testing.expect(t, ok && st == 200)

		for i in 1 ..= 3 {
			st, _, ok = test_http_call(
				p,
				"POST",
				fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
				boot.token,
				fmt.tprintf(`{{"body":"@pgscout job %d"}}`, i),
			)
			testing.expect(t, ok && st == 201)
		}

		del: protocol.Agent_Trigger_Delivery
		st, del = trigger_poll(t, p, scout.token, 0)
		testing.expect_value(t, st, 200)
		t1, ok1 := del.trigger.?
		testing.expect(t, ok1)
		tr1_id = strings.clone(t1.id, context.temp_allocator)
		st, _ = trigger_ack(t, p, scout.token, t1.id, "done")
		testing.expect_value(t, st, 200)

		// Claim #2 and leave unacked (simulating crash before restart).
		st, del = trigger_poll(t, p, scout.token, 0)
		testing.expect_value(t, st, 200)
		t2, ok2 := del.trigger.?
		testing.expect(t, ok2)
		tr2_id = strings.clone(t2.id, context.temp_allocator)
		tr2_claimed_at = t2.claimed_at
	}

	// Phase 2: Fresh Server #2 hydrates from Postgres -> verify all states, budget, and redelivery!
	{
		srv2 := new(Server)
		defer free(srv2)
		testing.expect_value(t, server_init(srv2, Config{host = "127.0.0.1", port = 0, database_url = db_url, trigger_claim_timeout_secs = 10}), "")
		server_start_async(srv2)
		defer server_stop(srv2)
		p := srv2.bound_port

		{
			sync.mutex_lock(&srv2.store.mu)
			testing.expect_value(t, len(srv2.store.agent_triggers), 3)
			testing.expect_value(t, srv2.store.agent_triggers[tr1_id].state, "done")
			testing.expect_value(t, srv2.store.agent_triggers[tr2_id].state, "claimed")
			dropped := 0
			for _, tr in srv2.store.agent_triggers {
				if tr.state == "dropped" {
					dropped += 1
				}
			}
			testing.expect_value(t, dropped, 1)
			sync.mutex_unlock(&srv2.store.mu)
		}

		// Budget still enforced after restart: 4th mention is also dropped.
		st, _, ok := test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
			boot.token,
			`{"body":"@pgscout job 4 over budget after restart"}`,
		)
		testing.expect(t, ok && st == 201)

		// Requeue expired claim #2 after restart and verify it redelivers and acks cleanly.
		testing.expect_value(t, server_requeue_expired_triggers(srv2, tr2_claimed_at + 11), 1)
		del2: protocol.Agent_Trigger_Delivery
		st, del2 = trigger_poll(t, p, scout.token, 0)
		testing.expect_value(t, st, 200)
		t2, ok2 := del2.trigger.?
		testing.expect(t, ok2, "unacked claimed trigger must redeliver after restart and timeout")
		testing.expect_value(t, t2.id, tr2_id)
		st, _ = trigger_ack(t, p, scout.token, t2.id, "done")
		testing.expect_value(t, st, 200)
	}

	// Phase 3: Fresh Server #3 verifies #2 is now durably "done" and never redelivered.
	{
		srv3 := new(Server)
		defer free(srv3)
		testing.expect_value(t, server_init(srv3, Config{host = "127.0.0.1", port = 0, database_url = db_url, trigger_claim_timeout_secs = 10}), "")
		server_start_async(srv3)
		defer server_stop(srv3)
		p := srv3.bound_port

		{
			sync.mutex_lock(&srv3.store.mu)
			testing.expect_value(t, len(srv3.store.agent_triggers), 4)
			testing.expect_value(t, srv3.store.agent_triggers[tr2_id].state, "done")
			sync.mutex_unlock(&srv3.store.mu)
		}

		st, del := trigger_poll(t, p, scout.token, 0)
		testing.expect_value(t, st, 200)
		_, has := del.trigger.?
		testing.expect(t, !has)
	}
}

@(test)
test_trigger_paused_agent_expired_claim_no_busyspin :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(srv, Config{host = "127.0.0.1", port = 0, trigger_claim_timeout_secs = 2}),
		"",
	)
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	st, body, ok := test_http_call(port, "POST", "/v1/auth/bootstrap", "", `{"slug":"pause-spin","handle":"alice"}`)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"scout"}`,
	)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
	)
	testing.expect(t, ok && st == 200)

	// Create and claim a trigger, then backdate claimed_at so the claim is already expired.
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"@scout expired claim test"}`,
	)
	testing.expect(t, ok && st == 201)

	del: protocol.Agent_Trigger_Delivery
	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	tr_claimed, has_claimed := del.trigger.?
	testing.expect(t, has_claimed)
	expired_claimed_at := protocol.now_unix() - 60
	{
		sync.mutex_lock(&srv.store.mu)
		tr := srv.store.agent_triggers[tr_claimed.id]
		tr.claimed_at = expired_claimed_at
		srv.store.agent_triggers[tr_claimed.id] = tr
		sync.mutex_unlock(&srv.store.mu)
	}

	// While enabled, store_next_claim_expiry reports the expired claim timestamp.
	testing.expect_value(t, store_next_claim_expiry(&srv.store, scout.actor.id, 2), expired_claimed_at + 2)

	// Pause the agent: store_next_claim_expiry MUST return 0 so long-poll never busy-spins.
	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", scout.actor.id),
		boot.token,
		`{"enabled":false}`,
	)
	testing.expect(t, ok && st == 200)
	testing.expect_value(t, store_next_claim_expiry(&srv.store, scout.actor.id, 2), i64(0))

	// Immediate poll while paused returns null cleanly.
	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	_, has_paused := del.trigger.?
	testing.expect(t, !has_paused, "paused agent must not claim expired triggers")

	// Long-poll while paused with expired claim sleeps cleanly and wakes up immediately when re-enabled.
	Poll_Arg :: struct {
		port:    int,
		token:   string,
		alloc:   runtime.Allocator,
		status:  int,
		body:    string,
		ok:      bool,
		elapsed: time.Duration,
	}
	poll_arg := new(Poll_Arg)
	defer free(poll_arg)
	poll_arg.port = port
	poll_arg.token = strings.clone(scout.token)
	poll_arg.alloc = context.allocator
	defer delete(poll_arg.token)

	poll_thr := thread.create_and_start_with_poly_data(poll_arg, proc(a: ^Poll_Arg) {
		defer free_all(context.temp_allocator)
		start := time.now()
		st, b, ok := test_http_call(a.port, "GET", "/v1/agents/me/triggers?wait=4", a.token, "")
		a.elapsed = time.since(start)
		a.status = st
		a.body = strings.clone(b, a.alloc)
		a.ok = ok
	})

	// Give long-poll time to sleep on cond_wait; verify store isn't busy-spun and requests remain fast.
	time.sleep(150 * time.Millisecond)
	st, _, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id), boot.token, "")
	testing.expect(t, ok && st == 200)

	// Re-enable the agent: sleeping long-poll wakes immediately and redelivers the expired claim.
	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", scout.actor.id),
		boot.token,
		`{"enabled":true}`,
	)
	testing.expect(t, ok && st == 200)

	thread.join(poll_thr)
	thread.destroy(poll_thr)
	defer delete(poll_arg.body)

	testing.expect(t, poll_arg.ok)
	testing.expect_value(t, poll_arg.status, 200)
	testing.expect(t, poll_arg.elapsed < 2 * time.Second, "re-enabling paused agent should wake sleeping long-poll")
	woke_del: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)poll_arg.body, &woke_del, allocator = context.temp_allocator) == nil)
	woke_tr, has_woke := woke_del.trigger.?
	testing.expect(t, has_woke, "expired claim should be redelivered once agent is re-enabled")
	testing.expect_value(t, woke_tr.id, tr_claimed.id)
}

@(test)
test_trigger_top_level_channel_hop_limit_and_human_reset :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	st, body, ok := test_http_call(port, "POST", "/v1/auth/bootstrap", "", `{"slug":"tophop-co","handle":"alice"}`)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id), boot.token, `{"handle":"scout"}`)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id), boot.token, `{"handle":"builder"}`)
	testing.expect(t, ok && st == 201)
	builder: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &builder, allocator = context.temp_allocator) == nil)

	for ag_id in ([]string{scout.actor.id, builder.actor.id}) {
		st, _, ok = test_http_call(
			port,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, ag_id),
		)
		testing.expect(t, ok && st == 200)
	}

	// 1. Public channel top-level @mention ping-pong hits the 3-hop cap.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"@scout coordinate top-level with builder"}`,
	)
	testing.expect(t, ok && st == 201)
	root_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &root_msg, allocator = context.temp_allocator) == nil)

	del: protocol.Agent_Trigger_Delivery
	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	t0, ok0 := del.trigger.?
	testing.expect(t, ok0)
	testing.expect_value(t, t0.hop_count, i32(0))
	st, _ = trigger_ack(t, port, scout.token, t0.id, "done")
	testing.expect_value(t, st, 200)

	// Hop 1: Scout -> @builder (top-level).
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), scout.token, `{"body":"@builder top-level hop 1"}`)
	testing.expect(t, ok && st == 201)
	st, del = trigger_poll(t, port, builder.token, 0)
	testing.expect_value(t, st, 200)
	t1, ok1 := del.trigger.?
	testing.expect(t, ok1)
	testing.expect_value(t, t1.hop_count, i32(1))
	st, _ = trigger_ack(t, port, builder.token, t1.id, "done")
	testing.expect_value(t, st, 200)

	// Unrelated human reply inside a thread must NOT reset top-level channel hop count.
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"body":"side note in thread","thread_root_id":"%s"}}`, root_msg.id),
	)
	testing.expect(t, ok && st == 201)

	// Hop 2: Builder -> @scout (top-level).
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), builder.token, `{"body":"@scout top-level hop 2"}`)
	testing.expect(t, ok && st == 201)
	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	t2, ok2 := del.trigger.?
	testing.expect(t, ok2)
	testing.expect_value(t, t2.hop_count, i32(2))
	st, _ = trigger_ack(t, port, scout.token, t2.id, "done")
	testing.expect_value(t, st, 200)

	// Hop 3: Scout -> @builder (top-level, final allowed hop).
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), scout.token, `{"body":"@builder top-level hop 3"}`)
	testing.expect(t, ok && st == 201)
	st, del = trigger_poll(t, port, builder.token, 0)
	testing.expect_value(t, st, 200)
	t3, ok3 := del.trigger.?
	testing.expect(t, ok3)
	testing.expect_value(t, t3.hop_count, i32(3))
	st, _ = trigger_ack(t, port, builder.token, t3.id, "done")
	testing.expect_value(t, st, 200)

	// Hop 4: Builder -> @scout (top-level) MUST BE STOPPED (exceeds max_hops = 3).
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), builder.token, `{"body":"@scout top-level hop 4 should stop"}`)
	testing.expect(t, ok && st == 201)
	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	_, ok4 := del.trigger.?
	testing.expect(t, !ok4, "top-level channel agent-to-agent @mention chain must stop after 3 hops")

	// Human posts a top-level message -> resets top-level hop count to 0.
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, `{"body":"@scout continue after human reset"}`)
	testing.expect(t, ok && st == 201)
	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	t5, ok5 := del.trigger.?
	testing.expect(t, ok5)
	testing.expect_value(t, t5.hop_count, i32(0))
	st, _ = trigger_ack(t, port, scout.token, t5.id, "done")
	testing.expect_value(t, st, 200)

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), scout.token, `{"body":"@builder back to hop 1"}`)
	testing.expect(t, ok && st == 201)
	st, del = trigger_poll(t, port, builder.token, 0)
	testing.expect_value(t, st, 200)
	t6, ok6 := del.trigger.?
	testing.expect(t, ok6)
	testing.expect_value(t, t6.hop_count, i32(1))
	st, _ = trigger_ack(t, port, builder.token, t6.id, "done")
	testing.expect_value(t, st, 200)

	// 2. Private channel agent-initiated top-level @mention chain also stops after 3 hops.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"name":"ops-private","kind":"private"}`,
	)
	testing.expect(t, ok && st == 201)
	priv_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_ch, allocator = context.temp_allocator) == nil)

	for ag_id in ([]string{scout.actor.id, builder.actor.id}) {
		st, _, ok = test_http_call(
			port,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", priv_ch.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, ag_id),
		)
		testing.expect(t, ok && st == 200)
	}

	// Hop 1..3 in private channel succeed; Hop 4 is blocked.
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", priv_ch.id), scout.token, `{"body":"@builder priv hop 1"}`)
	testing.expect(t, ok && st == 201)
	st, del = trigger_poll(t, port, builder.token, 0)
	testing.expect_value(t, st, 200)
	p1, pok1 := del.trigger.?
	testing.expect(t, pok1)
	testing.expect_value(t, p1.hop_count, i32(1))
	st, _ = trigger_ack(t, port, builder.token, p1.id, "done")
	testing.expect_value(t, st, 200)

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", priv_ch.id), builder.token, `{"body":"@scout priv hop 2"}`)
	testing.expect(t, ok && st == 201)
	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	p2, pok2 := del.trigger.?
	testing.expect(t, pok2)
	testing.expect_value(t, p2.hop_count, i32(2))
	st, _ = trigger_ack(t, port, scout.token, p2.id, "done")
	testing.expect_value(t, st, 200)

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", priv_ch.id), scout.token, `{"body":"@builder priv hop 3"}`)
	testing.expect(t, ok && st == 201)
	st, del = trigger_poll(t, port, builder.token, 0)
	testing.expect_value(t, st, 200)
	p3, pok3 := del.trigger.?
	testing.expect(t, pok3)
	testing.expect_value(t, p3.hop_count, i32(3))
	st, _ = trigger_ack(t, port, builder.token, p3.id, "done")
	testing.expect_value(t, st, 200)

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", priv_ch.id), builder.token, `{"body":"@scout priv hop 4 blocked"}`)
	testing.expect(t, ok && st == 201)
	st, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, st, 200)
	_, pok4 := del.trigger.?
	testing.expect(t, !pok4, "private channel top-level agent ping-pong must stop after 3 hops")
}

@(test)
test_trigger_soft_deleted_message_dropped_and_skipped :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	st, body, ok := test_http_call(port, "POST", "/v1/auth/bootstrap", "", `{"slug":"softdel-co","handle":"alice"}`)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id), boot.token, `{"handle":"scout"}`)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
	)
	testing.expect(t, ok && st == 200)

	// Post two mentions: M1 (to be soft-deleted) and M2 (remains live).
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"@scout TOP_SECRET_DELETED_PAYLOAD"}`,
	)
	testing.expect(t, ok && st == 201)
	m1: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &m1, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"@scout safe live task"}`,
	)
	testing.expect(t, ok && st == 201)
	m2: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &m2, allocator = context.temp_allocator) == nil)

	// Soft-delete M1 before Scout polls.
	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/messages/%s", m1.id), boot.token, "")
	testing.expect(t, ok && st == 200)

	// Poll: M1's trigger must be dropped and skipped; M2's trigger is delivered without leaking M1's body.
	raw_body: string
	st, raw_body, ok = test_http_call(port, "GET", "/v1/agents/me/triggers?wait=0", scout.token, "")
	testing.expect(t, ok && st == 200)
	testing.expect(t, !strings.contains(raw_body, "TOP_SECRET_DELETED_PAYLOAD"), "soft-deleted message body must never be leaked")
	del: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)raw_body, &del, allocator = context.temp_allocator) == nil)
	tr, has_tr := del.trigger.?
	testing.expect(t, has_tr, "live follow-up trigger should be claimed after skipping deleted trigger")
	testing.expect_value(t, tr.message_id, m2.id)
	ctx, has_ctx := del.ctx.?
	testing.expect(t, has_ctx)
	ctx_msg, has_cm := ctx.message.?
	testing.expect(t, has_cm)
	testing.expect_value(t, ctx_msg.body, "@scout safe live task")
	st, _ = trigger_ack(t, port, scout.token, tr.id, "done")
	testing.expect_value(t, st, 200)

	// Verify M1's trigger is marked dropped in the store.
	dropped_m1 := false
	{
		sync.mutex_lock(&srv.store.mu)
		for _, item in srv.store.agent_triggers {
			if item.message_id == m1.id {
				testing.expect_value(t, item.state, "dropped")
				dropped_m1 = true
			}
		}
		sync.mutex_unlock(&srv.store.mu)
	}
	testing.expect(t, dropped_m1, "trigger for soft-deleted message must be marked dropped")

	// Also verify when the ONLY pending trigger references a soft-deleted message, poll returns null cleanly.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"@scout SECOND_DELETED_SECRET"}`,
	)
	testing.expect(t, ok && st == 201)
	m3: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &m3, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/messages/%s", m3.id), boot.token, "")
	testing.expect(t, ok && st == 200)

	st, raw_body, ok = test_http_call(port, "GET", "/v1/agents/me/triggers?wait=0", scout.token, "")
	testing.expect(t, ok && st == 200)
	testing.expect(t, !strings.contains(raw_body, "SECOND_DELETED_SECRET"), "deleted message body must not leak")
	del3: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)raw_body, &del3, allocator = context.temp_allocator) == nil)
	_, has_tr3 := del3.trigger.?
	testing.expect(t, !has_tr3, "deleted sole trigger must be dropped and poll must return null")
}
