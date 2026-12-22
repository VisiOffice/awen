#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

import "awen:protocol"

@(private = "file")
ctx_test_setup_member :: proc(
	t: ^testing.T,
	srv: ^Server,
	org_id: string,
	sub: string,
	email: string,
	display_name: string,
	role: string,
) -> (
	ws_id: string,
	general_id: string,
	actor: protocol.Actor,
	dev_token: string,
) {
	u, uerr := store_upsert_user(&srv.store, "https://accounts.example.test", sub, email, display_name, `{"plan":"bundle"}`)
	testing.expect_value(t, uerr, "")
	_ = store_sync_external_orgs(&srv.store, u, {External_Org_Spec{organisation_id = org_id, name = "Test Org", role = role}})

	ws_list := store_list_user_workspaces(&srv.store, u.id)
	testing.expect(t, len(ws_list) >= 1)
	ws_id = ws_list[0].id

	_, act, _, found := store_get_workspace_member(&srv.store, ws_id, u.id)
	testing.expect(t, found)
	actor = act

	code, cerr := store_create_native_code(&srv.store, u.id, "sid_ctx_test", "awen://auth/callback")
	testing.expect_value(t, cerr, "")
	tok, _, _, ex_err := store_exchange_native_code(&srv.store, code, "test", "test-cli")
	testing.expect_value(t, ex_err, "")
	dev_token = tok

	sync.mutex_lock(&srv.store.mu)
	for _, ch in srv.store.channels {
		if ch.workspace_id == ws_id && ch.name == "general" {
			general_id = strings.clone(ch.id, context.temp_allocator)
			break
		}
	}
	sync.mutex_unlock(&srv.store.mu)
	testing.expect(t, general_id != "")
	return
}

@(private = "file")
ctx_test_post_msg :: proc(
	t: ^testing.T,
	port: int,
	channel_id: string,
	token: string,
	body: string,
	thread_root_id := "",
	internal := false,
	also_send_to_channel := false,
) -> protocol.Message {
	Payload :: struct {
		body:                 string `json:"body"`,
		thread_root_id:       string `json:"thread_root_id,omitempty"`,
		internal:             bool   `json:"internal,omitempty"`,
		also_send_to_channel: bool   `json:"also_send_to_channel,omitempty"`,
	}
	pb, merr := json.marshal(
		Payload{
			body                 = body,
			thread_root_id       = thread_root_id,
			internal             = internal,
			also_send_to_channel = also_send_to_channel,
		},
		allocator = context.temp_allocator,
	)
	testing.expect(t, merr == nil)
	st, resp_body, ok := test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", channel_id),
		token,
		string(pb),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	m: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)resp_body, &m, allocator = context.temp_allocator) == nil)
	return m
}

@(test)
test_trigger_context_long_thread_count_and_byte_caps :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	ws_id, general_id, alice, alice_tok := ctx_test_setup_member(t, srv, "org_ctx_long", "sub_alice", "alice@ex.test", "Alice", "owner")
	_, _, bob, bob_tok := ctx_test_setup_member(t, srv, "org_ctx_long", "sub_bob", "bob@ex.test", "Bob", "member")

	st, body, ok := test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		alice_tok,
		`{"handle":"scout","display_name":"Scout","runtime":"external"}`,
	)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)
	_, merr := store_add_member(&srv.store, alice, general_id, scout.actor.id, "member")
	testing.expect_value(t, merr, "")

	// 1. Long thread (>50 replies): root + 58 live replies + 1 soft-deleted reply + 1 mention reply.
	root := ctx_test_post_msg(t, port, general_id, alice_tok, "Original thread root question")
	reply_ids := make([dynamic]string, 0, 60, context.temp_allocator)
	deleted_reply_id := ""
	for i := 1; i <= 59; i += 1 {
		tok := alice_tok if (i % 2 == 1) else bob_tok
		m := ctx_test_post_msg(t, port, general_id, tok, fmt.tprintf("Reply number %d", i), root.id)
		if i == 55 {
			deleted_reply_id = m.id
		} else {
			append(&reply_ids, m.id)
		}
	}

	// Soft-delete reply 55 before the mention is claimed.
	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/messages/%s", deleted_reply_id), alice_tok, "")
	testing.expect(t, ok && st == 200)

	mention_msg := ctx_test_post_msg(t, port, general_id, bob_tok, "@scout please summarize this long thread", root.id)
	append(&reply_ids, mention_msg.id)

	pst, del := trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	tr, has_tr := del.trigger.?
	testing.expect(t, has_tr)
	testing.expect_value(t, tr.kind, "mention")
	testing.expect_value(t, tr.thread_root_id, root.id)

	ctx, has_ctx := del.ctx.?
	testing.expect(t, has_ctx)
	testing.expect_value(t, len(ctx.recent_messages), 0)
	testing.expect_value(t, len(ctx.thread_messages), TRIGGER_THREAD_CONTEXT_MAX_MESSAGES)

	// Oldest first: index 0 MUST be the thread root even when replies exceed the cap.
	testing.expect_value(t, ctx.thread_messages[0].id, root.id)
	testing.expect_value(t, ctx.thread_messages[0].body, "Original thread root question")

	// Remaining 49 slots must be the newest 49 non-deleted replies in oldest-first order.
	expected_tail := reply_ids[len(reply_ids) - (TRIGGER_THREAD_CONTEXT_MAX_MESSAGES - 1):]
	testing.expect_value(t, len(expected_tail), TRIGGER_THREAD_CONTEXT_MAX_MESSAGES - 1)
	for exp_id, idx in expected_tail {
		got := ctx.thread_messages[idx + 1]
		testing.expect_value(t, got.id, exp_id)
		testing.expect(t, got.id != deleted_reply_id, "soft-deleted reply must be excluded")
	}

	// Authors map includes both Alice and Bob with hydrated handles/display names.
	testing.expect(t, alice.id in ctx.authors, "authors must include root author Alice")
	testing.expect(t, bob.id in ctx.authors, "authors must include reply author Bob")
	testing.expect_value(t, ctx.authors[alice.id].display_name, "Alice")
	testing.expect_value(t, ctx.authors[bob.id].display_name, "Bob")

	st, _ = trigger_ack(t, port, scout.token, tr.id, "done")
	testing.expect_value(t, st, 200)

	// 2. Byte budget cap (32 KiB): root + large replies must always preserve root + newest replies fitting in 32 KiB.
	big_root_body := fmt.tprintf("Byte-cap root %s", strings.repeat("R", 1000, context.temp_allocator))
	big_root := ctx_test_post_msg(t, port, general_id, alice_tok, big_root_body)
	chunk_5k := strings.repeat("A", 5000, context.temp_allocator)
	for i := 1; i <= 8; i += 1 {
		_ = ctx_test_post_msg(t, port, general_id, alice_tok, fmt.tprintf("Big-%d-%s", i, chunk_5k), big_root.id)
	}
	big_mention := ctx_test_post_msg(t, port, general_id, bob_tok, fmt.tprintf("@scout review %s", chunk_5k), big_root.id)

	pst, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	tr_big, has_big := del.trigger.?
	testing.expect(t, has_big)
	ctx_big, has_big_ctx := del.ctx.?
	testing.expect(t, has_big_ctx)

	testing.expect(t, len(ctx_big.thread_messages) >= 2, "must include root plus newest fitting replies")
	testing.expect(t, len(ctx_big.thread_messages) < 10, "byte cap must trim older large replies")
	testing.expect_value(t, ctx_big.thread_messages[0].id, big_root.id)
	testing.expect_value(t, ctx_big.thread_messages[len(ctx_big.thread_messages) - 1].id, big_mention.id)

	total_bytes := 0
	for m, idx in ctx_big.thread_messages {
		total_bytes += len(m.body)
		if idx > 0 {
			testing.expect(t, ctx_big.thread_messages[idx - 1].seq < m.seq, "thread_messages must be oldest-first")
		}
	}
	testing.expect(t, total_bytes <= TRIGGER_THREAD_CONTEXT_MAX_BYTES, "total thread_messages bytes must respect 32 KiB budget")

	st, _ = trigger_ack(t, port, scout.token, tr_big.id, "done")
	testing.expect_value(t, st, 200)
}

@(test)
test_trigger_context_top_level_mention_recent_messages_and_thread_reply :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	ws_id, general_id, alice, alice_tok := ctx_test_setup_member(t, srv, "org_ctx_recent", "sub_alice", "alice@ex.test", "Alice", "owner")
	_, _, bob, bob_tok := ctx_test_setup_member(t, srv, "org_ctx_recent", "sub_bob", "bob@ex.test", "Bob", "member")

	st, body, ok := test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		alice_tok,
		`{"handle":"scout","display_name":"Scout","runtime":"external"}`,
	)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)
	_, merr := store_add_member(&srv.store, alice, general_id, scout.actor.id, "member")
	testing.expect_value(t, merr, "")

	// Post 24 live top-level messages, 1 non-broadcast thread reply, and 1 soft-deleted top-level message.
	live_top_ids := make([dynamic]string, 0, 25, context.temp_allocator)
	deleted_top_id := ""
	hidden_reply_id := ""
	for i := 1; i <= 25; i += 1 {
		tok := alice_tok if (i % 2 == 1) else bob_tok
		m := ctx_test_post_msg(t, port, general_id, tok, fmt.tprintf("Channel update %d", i))
		if i == 10 {
			rep := ctx_test_post_msg(t, port, general_id, bob_tok, "Side thread reply", m.id)
			hidden_reply_id = rep.id
		}
		if i == 22 {
			deleted_top_id = m.id
		} else {
			append(&live_top_ids, m.id)
		}
	}
	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/messages/%s", deleted_top_id), bob_tok, "")
	testing.expect(t, ok && st == 200)

	// Top-level mention: "@scout summarize the above"
	top_mention := ctx_test_post_msg(t, port, general_id, alice_tok, "@scout summarize the above")

	pst, del := trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	tr, has_tr := del.trigger.?
	testing.expect(t, has_tr)
	testing.expect_value(t, tr.kind, "mention")
	testing.expect_value(t, tr.message_id, top_mention.id)

	ctx, has_ctx := del.ctx.?
	testing.expect(t, has_ctx)
	testing.expect_value(t, len(ctx.thread_messages), 0)
	testing.expect_value(t, len(ctx.recent_messages), TRIGGER_RECENT_CONTEXT_MAX_MESSAGES)

	expected_recent := live_top_ids[len(live_top_ids) - TRIGGER_RECENT_CONTEXT_MAX_MESSAGES:]
	for exp_id, idx in expected_recent {
		got := ctx.recent_messages[idx]
		testing.expect_value(t, got.id, exp_id)
		testing.expect(t, got.id != top_mention.id, "recent_messages must exclude triggering mention")
		testing.expect(t, got.id != deleted_top_id, "recent_messages must exclude soft-deleted message")
		testing.expect(t, got.id != hidden_reply_id, "recent_messages must exclude non-broadcast thread reply")
	}

	testing.expect(t, alice.id in ctx.authors)
	testing.expect(t, bob.id in ctx.authors)
	testing.expect_value(t, ctx.authors[alice.id].display_name, "Alice")
	testing.expect_value(t, ctx.authors[bob.id].display_name, "Bob")

	st, _ = trigger_ack(t, port, scout.token, tr.id, "done")
	testing.expect_value(t, st, 200)

	// Thread reply trigger: Scout replies in a thread, then Bob follows up without @scout.
	thread_root := ctx_test_post_msg(t, port, general_id, alice_tok, "Kickoff thread")
	scout_rep := ctx_test_post_msg(t, port, general_id, scout.token, "Initial analysis from Scout", thread_root.id)
	bob_rep := ctx_test_post_msg(t, port, general_id, bob_tok, "Can you double-check item 2?", thread_root.id)

	pst, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	tr_rep, has_rep := del.trigger.?
	testing.expect(t, has_rep)
	testing.expect_value(t, tr_rep.kind, "thread_reply")
	testing.expect_value(t, tr_rep.thread_root_id, thread_root.id)
	testing.expect_value(t, tr_rep.message_id, bob_rep.id)

	ctx_rep, has_rep_ctx := del.ctx.?
	testing.expect(t, has_rep_ctx)
	testing.expect_value(t, len(ctx_rep.recent_messages), 0)
	testing.expect_value(t, len(ctx_rep.thread_messages), 3)
	testing.expect_value(t, ctx_rep.thread_messages[0].id, thread_root.id)
	testing.expect_value(t, ctx_rep.thread_messages[1].id, scout_rep.id)
	testing.expect_value(t, ctx_rep.thread_messages[2].id, bob_rep.id)

	// Authors must contain Alice (root), Scout (prior reply), and Bob (triggering reply).
	testing.expect_value(t, len(ctx_rep.authors), 3)
	testing.expect_value(t, ctx_rep.authors[alice.id].display_name, "Alice")
	testing.expect_value(t, ctx_rep.authors[scout.actor.id].handle, "scout")
	testing.expect_value(t, ctx_rep.authors[bob.id].display_name, "Bob")

	st, _ = trigger_ack(t, port, scout.token, tr_rep.id, "done")
	testing.expect_value(t, st, 200)

	// Top-level mention byte budget (16 KiB): newest prior top-level messages fitting within 16 KiB.
	chunk_4k := strings.repeat("Z", 4000, context.temp_allocator)
	recent_big_ids := make([dynamic]string, 0, 6, context.temp_allocator)
	for i := 1; i <= 6; i += 1 {
		m := ctx_test_post_msg(t, port, general_id, bob_tok, fmt.tprintf("RecentBig-%d-%s", i, chunk_4k))
		append(&recent_big_ids, m.id)
	}
	_ = ctx_test_post_msg(t, port, general_id, alice_tok, "@scout digest recent big updates")

	pst, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	tr_rb, has_rb := del.trigger.?
	testing.expect(t, has_rb)
	ctx_rb, has_rb_ctx := del.ctx.?
	testing.expect(t, has_rb_ctx)
	testing.expect(t, len(ctx_rb.recent_messages) >= 3 && len(ctx_rb.recent_messages) < 6, "recent_messages byte cap must trim older large messages")
	testing.expect_value(t, ctx_rb.recent_messages[len(ctx_rb.recent_messages) - 1].id, recent_big_ids[len(recent_big_ids) - 1])
	rb_bytes := 0
	for m, idx in ctx_rb.recent_messages {
		rb_bytes += len(m.body)
		if idx > 0 {
			testing.expect(t, ctx_rb.recent_messages[idx - 1].seq < m.seq, "recent_messages must be oldest-first")
		}
	}
	testing.expect(t, rb_bytes <= TRIGGER_RECENT_CONTEXT_MAX_BYTES, "recent_messages must respect 16 KiB body byte cap")
	st, _ = trigger_ack(t, port, scout.token, tr_rb.id, "done")
	testing.expect_value(t, st, 200)

	// Soft-deleted thread root is excluded while surviving replies remain.
	del_root := ctx_test_post_msg(t, port, general_id, alice_tok, "Thread root to be deleted")
	surv_rep := ctx_test_post_msg(t, port, general_id, bob_tok, "Surviving reply before mention", del_root.id)
	del_root_mention := ctx_test_post_msg(t, port, general_id, alice_tok, "@scout can you still see this thread?", del_root.id)
	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/messages/%s", del_root.id), alice_tok, "")
	testing.expect(t, ok && st == 200)

	pst, del = trigger_poll(t, port, scout.token, 0)
	testing.expect_value(t, pst, 200)
	tr_dr, has_dr := del.trigger.?
	testing.expect(t, has_dr)
	ctx_dr, has_dr_ctx := del.ctx.?
	testing.expect(t, has_dr_ctx)
	testing.expect_value(t, len(ctx_dr.thread_messages), 2)
	testing.expect_value(t, ctx_dr.thread_messages[0].id, surv_rep.id)
	testing.expect_value(t, ctx_dr.thread_messages[1].id, del_root_mention.id)
	st, _ = trigger_ack(t, port, scout.token, tr_dr.id, "done")
	testing.expect_value(t, st, 200)
}

@(test)
test_trigger_context_internal_notes_visibility :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	ws_id, general_id, alice, alice_tok := ctx_test_setup_member(t, srv, "org_ctx_internal", "sub_alice", "alice@ex.test", "Alice", "owner")
	_, _, carol, carol_tok := ctx_test_setup_member(t, srv, "org_ctx_internal", "sub_carol", "carol@ex.test", "Carol", "member")

	// Spawn 3 agents:
	// 1. bridge: external runtime WITH external_threads capability (bridge agent)
	// 2. helper: hosted runtime agent
	// 3. coder:  external runtime WITHOUT bridge capability (non-bridge external agent)
	st, body, ok := test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		alice_tok,
		`{"handle":"bridge","display_name":"Bridge","runtime":"external","allowed_tools":["external_threads","read_messages","post_message"]}`,
	)
	testing.expect(t, ok && st == 201)
	bridge: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &bridge, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		alice_tok,
		`{"handle":"helper","display_name":"Helper","runtime":"hosted"}`,
	)
	testing.expect(t, ok && st == 201)
	helper: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &helper, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		alice_tok,
		`{"handle":"coder","display_name":"Coder","runtime":"external"}`,
	)
	testing.expect(t, ok && st == 201)
	coder: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &coder, allocator = context.temp_allocator) == nil)

	for ag_id in ([]string{bridge.actor.id, helper.actor.id, coder.actor.id}) {
		_, merr := store_add_member(&srv.store, alice, general_id, ag_id, "member")
		testing.expect_value(t, merr, "")
	}

	// Bridge creates an external thread root.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", general_id),
		bridge.token,
		`{"body":"Customer asks about invoice #42","external_thread":{"app":"chat","channel":"web","label":"Visitor","state":"waiting"}}`,
	)
	testing.expect(t, ok && st == 201)
	ext_root: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ext_root, allocator = context.temp_allocator) == nil)

	// Alice posts a normal reply.
	normal_rep := ctx_test_post_msg(t, port, general_id, alice_tok, "Looking into invoice #42 now.", ext_root.id)
	pst, del_n := trigger_poll(t, port, bridge.token, 0)
	testing.expect_value(t, pst, 200)
	if tr_n, ok_n := del_n.trigger.?; ok_n {
		st, _ = trigger_ack(t, port, bridge.token, tr_n.id, "done")
		testing.expect_value(t, st, 200)
	}

	// Carol posts an internal team note inside the external thread.
	internal_note := ctx_test_post_msg(t, port, general_id, carol_tok, "Internal: verify billing tier before refunding", ext_root.id, internal = true)
	pst_int, del_int := trigger_poll(t, port, bridge.token, 0)
	testing.expect_value(t, pst_int, 200)
	tr_int, ok_int := del_int.trigger.?
	testing.expect(t, ok_int, "bridge must receive thread_reply trigger for internal note")
	ctx_int, ok_ctx_int := del_int.ctx.?
	testing.expect(t, ok_ctx_int)
	testing.expect_value(t, len(ctx_int.thread_messages), 3)
	testing.expect_value(t, ctx_int.thread_messages[2].id, internal_note.id)
	testing.expect_value(t, ctx_int.thread_messages[2].internal, true)
	testing.expect(t, carol.id in ctx_int.authors)
	st, _ = trigger_ack(t, port, bridge.token, tr_int.id, "done")
	testing.expect_value(t, st, 200)

	// Alice posts a normal reply mentioning @bridge, @helper, and @coder.
	mention_all := ctx_test_post_msg(t, port, general_id, alice_tok, "@bridge @helper @coder please assist", ext_root.id)

	// (a) Bridge agent (external + external_threads): MUST see internal note in thread_messages.
	pst_b, del_bridge := trigger_poll(t, port, bridge.token, 0)
	testing.expect_value(t, pst_b, 200)
	ctx_b, ok_b := del_bridge.ctx.?
	testing.expect(t, ok_b)
	testing.expect_value(t, len(ctx_b.thread_messages), 4)
	testing.expect_value(t, ctx_b.thread_messages[0].id, ext_root.id)
	testing.expect_value(t, ctx_b.thread_messages[1].id, normal_rep.id)
	testing.expect_value(t, ctx_b.thread_messages[2].id, internal_note.id)
	testing.expect_value(t, ctx_b.thread_messages[2].internal, true)
	testing.expect_value(t, ctx_b.thread_messages[3].id, mention_all.id)
	testing.expect(t, carol.id in ctx_b.authors, "bridge authors must include Carol")

	// (b) Hosted agent (@helper): MUST see internal note in thread_messages.
	pst_h, del_helper := trigger_poll(t, port, helper.token, 0)
	testing.expect_value(t, pst_h, 200)
	ctx_h, ok_h := del_helper.ctx.?
	testing.expect(t, ok_h)
	testing.expect_value(t, len(ctx_h.thread_messages), 4)
	testing.expect_value(t, ctx_h.thread_messages[2].id, internal_note.id)
	testing.expect_value(t, ctx_h.thread_messages[2].internal, true)
	testing.expect(t, carol.id in ctx_h.authors, "hosted agent authors must include Carol")

	// (c) Non-bridge external agent (@coder): MUST NOT see internal note in thread_messages or Carol in authors.
	pst_c, del_coder := trigger_poll(t, port, coder.token, 0)
	testing.expect_value(t, pst_c, 200)
	ctx_c, ok_c := del_coder.ctx.?
	testing.expect(t, ok_c)
	testing.expect_value(t, len(ctx_c.thread_messages), 3)
	testing.expect_value(t, ctx_c.thread_messages[0].id, ext_root.id)
	testing.expect_value(t, ctx_c.thread_messages[1].id, normal_rep.id)
	testing.expect_value(t, ctx_c.thread_messages[2].id, mention_all.id)
	for m in ctx_c.thread_messages {
		testing.expect(t, !m.internal, "non-bridge external agent must not receive internal notes in thread_messages")
	}
	carol_in_coder_authors := carol.id in ctx_c.authors
	testing.expect(t, !carol_in_coder_authors, "author of excluded internal note must not leak into authors")
	testing.expect(t, bridge.actor.id in ctx_c.authors)
	testing.expect(t, alice.id in ctx_c.authors)
}
