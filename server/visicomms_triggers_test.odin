#+test
package server

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "awen:pq"
import "awen:protocol"

@(private = "file")
visicomms_setup_org_member :: proc(
	t: ^testing.T,
	srv: ^Server,
	issuer: string,
	org_id: string,
	sub: string,
	email: string,
	display_name: string,
	role: string,
	events: ^[dynamic]protocol.Event = nil,
) -> (
	ws_id: string,
	actor: protocol.Actor,
	dev_token: string,
) {
	u, uerr := store_upsert_user(&srv.store, issuer, sub, email, display_name, `{"plan":"bundle"}`)
	testing.expect_value(t, uerr, "")
	_ = store_sync_external_orgs(
		&srv.store,
		u,
		{External_Org_Spec{organisation_id = org_id, name = "VisiComms Org", role = role}},
		events = events,
	)

	ws_list := store_list_user_workspaces(&srv.store, u.id)
	testing.expect(t, len(ws_list) >= 1)
	ws_id = ws_list[0].id

	_, act, _, found := store_get_workspace_member(&srv.store, ws_id, u.id)
	testing.expect(t, found)
	actor = act

	code, cerr := store_create_native_code(&srv.store, u.id, "sid_vc", "awen://auth/callback")
	testing.expect_value(t, cerr, "")
	tok, _, _, ex_err := store_exchange_native_code(&srv.store, code, "test", "vc-test")
	testing.expect_value(t, ex_err, "")
	dev_token = tok
	return
}

@(private = "file")
visicomms_find_general_channel :: proc(t: ^testing.T, port: int, ws_id: string, token: string) -> protocol.Channel {
	st, body, ok := test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/channels", ws_id), token, "")
	testing.expect(t, ok && st == 200)
	Resp :: struct {
		channels: []protocol.Channel `json:"channels"`,
	}
	resp: Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &resp, allocator = context.temp_allocator) == nil)
	for ch in resp.channels {
		if ch.name == "general" {
			return ch
		}
	}
	testing.expect(t, false, "expected #general channel")
	return {}
}

@(private = "file")
visicomms_spawn_agent :: proc(
	t: ^testing.T,
	port: int,
	ws_id: string,
	owner_token: string,
	handle: string,
	display_name: string,
	runtime_mode: string,
) -> Agent_Result {
	Req :: struct {
		handle:       string `json:"handle"`,
		display_name: string `json:"display_name"`,
		runtime:      string `json:"runtime"`,
	}
	req_bytes, _ := json.marshal(
		Req{handle = handle, display_name = display_name, runtime = runtime_mode},
		allocator = context.temp_allocator,
	)
	st, body, ok := test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		owner_token,
		string(req_bytes),
	)
	testing.expect(t, ok && st == 201)
	res: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, res.profile.runtime, runtime_mode)
	return res
}

@(test)
test_actor_accounts_subject_exposure_oidc_vs_agent_and_standalone :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	issuer := "https://accounts.visioffice.test"

	// 1. OIDC-backed human in an external_org_id workspace.
	sync_evts := make([dynamic]protocol.Event, context.temp_allocator)
	ws_id, alice, alice_tok := visicomms_setup_org_member(
		t,
		srv,
		issuer,
		"org_vc_1",
		"sub-alice-001",
		"alice@vc.test",
		"Alice",
		"owner",
		events = &sync_evts,
	)
	testing.expect_value(t, alice.accounts_subject, "sub-alice-001")

	// Verify initial actor.updated event payload includes accounts_subject.
	testing.expect(t, len(sync_evts) >= 1)
	testing.expect_value(t, sync_evts[0].type, "actor.updated")
	evt_actor: protocol.Actor
	testing.expect(t, json.unmarshal(transmute([]byte)sync_evts[0].payload_json, &evt_actor, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, evt_actor.id, alice.id)
	testing.expect_value(t, evt_actor.accounts_subject, "sub-alice-001")

	// Rename Alice via org sync -> actor.updated event still includes accounts_subject.
	rename_evts := make([dynamic]protocol.Event, context.temp_allocator)
	u_renamed, uerr := store_upsert_user(&srv.store, issuer, "sub-alice-001", "alice@vc.test", "Alice Ren", `{"plan":"bundle"}`)
	testing.expect_value(t, uerr, "")
	_ = store_sync_external_orgs(
		&srv.store,
		u_renamed,
		{External_Org_Spec{organisation_id = "org_vc_1", name = "VisiComms Org", role = "owner"}},
		events = &rename_evts,
	)
	testing.expect_value(t, len(rename_evts), 1)
	testing.expect_value(t, rename_evts[0].type, "actor.updated")
	renamed_actor: protocol.Actor
	testing.expect(t, json.unmarshal(transmute([]byte)rename_evts[0].payload_json, &renamed_actor, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, renamed_actor.display_name, "Alice Ren")
	testing.expect_value(t, renamed_actor.accounts_subject, "sub-alice-001")

	// Spawn external agent in the org workspace.
	bridge := visicomms_spawn_agent(t, p, ws_id, alice_tok, "bridge", "VisiComms Bridge", "external")
	testing.expect_value(t, bridge.actor.accounts_subject, "")

	// GET /v1/me for OIDC human includes accounts_subject; for agent omits it.
	Me_Resp :: struct {
		actor: protocol.Actor `json:"actor"`,
	}
	st, body, ok := test_http_call(p, "GET", "/v1/me", alice_tok, "")
	testing.expect(t, ok && st == 200)
	testing.expect(t, strings.contains(body, `"accounts_subject":"sub-alice-001"`))
	me_alice: Me_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &me_alice, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, me_alice.actor.accounts_subject, "sub-alice-001")

	st, body, ok = test_http_call(p, "GET", "/v1/me", bridge.token, "")
	testing.expect(t, ok && st == 200)
	testing.expect(t, !strings.contains(body, "accounts_subject"), "agent /v1/me must omit accounts_subject")

	// GET /v1/workspaces/:ws/actors includes accounts_subject for OIDC human and omits it for agent.
	st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/workspaces/%s/actors", ws_id), bridge.token, "")
	testing.expect(t, ok && st == 200)
	Actors_Resp :: struct {
		actors: []protocol.Actor `json:"actors"`,
	}
	actors_resp: Actors_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &actors_resp, allocator = context.temp_allocator) == nil)
	saw_alice := false
	saw_bridge := false
	for a in actors_resp.actors {
		if a.id == alice.id {
			saw_alice = true
			testing.expect_value(t, a.accounts_subject, "sub-alice-001")
		} else if a.id == bridge.actor.id {
			saw_bridge = true
			testing.expect_value(t, a.accounts_subject, "")
		}
	}
	testing.expect(t, saw_alice && saw_bridge)

	// Unauthenticated request to /actors is rejected (never publicly exposed).
	st, _, ok = test_http_call(p, "GET", fmt.tprintf("/v1/workspaces/%s/actors", ws_id), "", "")
	testing.expect(t, ok && st == 401)

	// Mention trigger delivers context.author with accounts_subject populated.
	gen_ch := visicomms_find_general_channel(t, p, ws_id, alice_tok)
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", gen_ch.id),
		alice_tok,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, bridge.actor.id),
	)
	testing.expect(t, ok && st == 200)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", gen_ch.id),
		alice_tok,
		`{"body":"Hey @bridge check this thread"}`,
	)
	testing.expect(t, ok && st == 201)

	del: protocol.Agent_Trigger_Delivery
	st, del = trigger_poll(t, p, bridge.token, 0)
	testing.expect_value(t, st, 200)
	tr, has_tr := del.trigger.?
	testing.expect(t, has_tr && tr.kind == "mention")
	ctx, has_ctx := del.ctx.?
	testing.expect(t, has_ctx)
	auth, has_auth := ctx.author.?
	testing.expect(t, has_auth)
	testing.expect_value(t, auth.id, alice.id)
	testing.expect_value(t, auth.accounts_subject, "sub-alice-001")
	st, _ = trigger_ack(t, p, bridge.token, tr.id, "done")
	testing.expect_value(t, st, 200)

	// 2. Standalone bootstrap workspace (external_org_id == "") omits accounts_subject everywhere.
	st, body, ok = test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"standalone-co","workspace_name":"Standalone","handle":"local","display_name":"Local User"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, boot.actor.accounts_subject, "")

	local_ag := visicomms_spawn_agent(t, p, boot.workspace.id, boot.token, "localbot", "Local Bot", "external")
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, local_ag.actor.id),
	)
	testing.expect(t, ok && st == 200)

	st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/workspaces/%s/actors", boot.workspace.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	testing.expect(t, !strings.contains(body, "accounts_subject"), "standalone /actors must omit accounts_subject")

	st, body, ok = test_http_call(p, "GET", "/v1/me", boot.token, "")
	testing.expect(t, ok && st == 200)
	testing.expect(t, !strings.contains(body, "accounts_subject"), "standalone /v1/me must omit accounts_subject")

	// Standalone mention trigger context.author also omits accounts_subject.
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"Hello @localbot"}`,
	)
	testing.expect(t, ok && st == 201)

	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", local_ag.token, "")
	testing.expect(t, ok && st == 200)
	testing.expect(t, !strings.contains(body, "accounts_subject"), "standalone trigger context.author must omit accounts_subject")
}

@(test)
test_thread_reaction_triggers_dedup_guardrails_budget_and_long_poll :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	issuer := "https://accounts.visioffice.test"
	ws_id, alice, alice_tok := visicomms_setup_org_member(
		t,
		srv,
		issuer,
		"org_rx_1",
		"sub-alice-rx",
		"alice@rx.test",
		"Alice",
		"owner",
	)
	_, bob, bob_tok := visicomms_setup_org_member(
		t,
		srv,
		issuer,
		"org_rx_1",
		"sub-bob-rx",
		"bob@rx.test",
		"Bob",
		"member",
	)
	gen_ch := visicomms_find_general_channel(t, p, ws_id, alice_tok)

	// Spawn external agent, hosted agent, paused external agent, and non-member external agent.
	ext_ag := visicomms_spawn_agent(t, p, ws_id, alice_tok, "vcbridge", "VC Bridge", "external")
	hosted_ag := visicomms_spawn_agent(t, p, ws_id, alice_tok, "hostedbot", "Hosted Bot", "hosted")
	paused_ag := visicomms_spawn_agent(t, p, ws_id, alice_tok, "pausedext", "Paused Ext", "external")
	nonmem_ag := visicomms_spawn_agent(t, p, ws_id, alice_tok, "nonmemext", "NonMem Ext", "external")

	// Add ext_ag, hosted_ag, paused_ag to #general; leave nonmem_ag out of channel_members.
	for aid in ([]string{ext_ag.actor.id, hosted_ag.actor.id, paused_ag.actor.id}) {
		st, _, ok := test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", gen_ch.id),
			alice_tok,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, aid),
		)
		testing.expect(t, ok && st == 200)
	}

	// Each actor posts a root message in #general.
	post_msg :: proc(t: ^testing.T, port: int, ch_id, token, body, thread_root_id: string) -> protocol.Message {
		Req :: struct {
			body:           string `json:"body"`,
			thread_root_id: string `json:"thread_root_id,omitempty"`,
		}
		pb, _ := json.marshal(Req{body = body, thread_root_id = thread_root_id}, allocator = context.temp_allocator)
		st, resp_body, ok := test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", ch_id), token, string(pb))
		testing.expect(t, ok && st == 201)
		m: protocol.Message
		testing.expect(t, json.unmarshal(transmute([]byte)resp_body, &m, allocator = context.temp_allocator) == nil)
		return m
	}

	ext_root := post_msg(t, p, gen_ch.id, ext_ag.token, "Email card: Customer inquiry #42", "")
	ext_reply := post_msg(t, p, gen_ch.id, ext_ag.token, "Follow-up reply from external agent", ext_root.id)
	hosted_root := post_msg(t, p, gen_ch.id, hosted_ag.token, "Hosted agent root message", "")
	human_root := post_msg(t, p, gen_ch.id, alice_tok, "Human root message", "")
	paused_root := post_msg(t, p, gen_ch.id, paused_ag.token, "Paused agent root message", "")
	nonmem_root := post_msg(t, p, gen_ch.id, nonmem_ag.token, "Soon-to-be non-member root message", "")

	// Pause paused_ag.
	st, _, ok := test_http_call(
		p,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", paused_ag.actor.id),
		alice_tok,
		`{"enabled":false}`,
	)
	testing.expect(t, ok && st == 200)

	// 1. Multiple reactions on the SAME root card (👀 add, ✅ add, 👀 remove, 👀 re-add, Bob ✅ add)
	// must all create separate durable thread_reaction triggers!
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", ext_root.id), alice_tok, `{"emoji":"👀"}`)
	testing.expect(t, ok && st == 201)

	// Duplicate reaction add by Alice for 👀 -> returns 200 and does NOT emit a second trigger or event!
	seq_before_dup := store_latest_seq(&srv.store)
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", ext_root.id), alice_tok, `{"emoji":"👀"}`)
	testing.expect(t, ok && st == 200)
	testing.expect_value(t, store_latest_seq(&srv.store), seq_before_dup)

	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", ext_root.id), alice_tok, `{"emoji":"✅"}`)
	testing.expect(t, ok && st == 201)

	eyes_enc := protocol.form_url_encode("👀", context.temp_allocator)
	st, _, ok = test_http_call(p, "DELETE", fmt.tprintf("/v1/messages/%s/reactions/%s", ext_root.id, eyes_enc), alice_tok, "")
	testing.expect(t, ok && st == 200)

	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", ext_root.id), alice_tok, `{"emoji":"👀"}`)
	testing.expect(t, ok && st == 201)

	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", ext_root.id), bob_tok, `{"emoji":"✅"}`)
	testing.expect(t, ok && st == 201)

	Expected_Rx :: struct {
		emoji:       string,
		action:      string,
		actor_id:    string,
		accounts_sub: string,
	}
	expected := [5]Expected_Rx{
		{emoji = "👀", action = "added", actor_id = alice.id, accounts_sub = "sub-alice-rx"},
		{emoji = "✅", action = "added", actor_id = alice.id, accounts_sub = "sub-alice-rx"},
		{emoji = "👀", action = "removed", actor_id = alice.id, accounts_sub = "sub-alice-rx"},
		{emoji = "👀", action = "added", actor_id = alice.id, accounts_sub = "sub-alice-rx"},
		{emoji = "✅", action = "added", actor_id = bob.id, accounts_sub = "sub-bob-rx"},
	}

	for exp in expected {
		pst, del := trigger_poll(t, p, ext_ag.token, 0)
		testing.expect_value(t, pst, 200)
		tr, has_tr := del.trigger.?
		testing.expect(t, has_tr, "expected thread_reaction trigger")
		testing.expect_value(t, tr.kind, "thread_reaction")
		testing.expect_value(t, tr.channel_id, gen_ch.id)
		testing.expect_value(t, tr.thread_root_id, ext_root.id)
		testing.expect_value(t, tr.message_id, ext_root.id)
		testing.expect_value(t, tr.emoji, exp.emoji)
		testing.expect_value(t, tr.action, exp.action)
		testing.expect_value(t, tr.reaction_actor_id, exp.actor_id)

		ctx, has_ctx := del.ctx.?
		testing.expect(t, has_ctx)
		testing.expect_value(t, ctx.channel_id, gen_ch.id)
		testing.expect_value(t, ctx.thread_root_id, ext_root.id)
		testing.expect_value(t, ctx.message_id, ext_root.id)
		testing.expect_value(t, ctx.emoji, exp.emoji)
		testing.expect_value(t, ctx.action, exp.action)

		ctx_msg, has_msg := ctx.message.?
		testing.expect(t, has_msg)
		testing.expect_value(t, ctx_msg.id, ext_root.id)

		ctx_auth, has_auth := ctx.author.?
		testing.expect(t, has_auth)
		testing.expect_value(t, ctx_auth.id, exp.actor_id)
		testing.expect_value(t, ctx_auth.accounts_subject, exp.accounts_sub)

		ast, _ := trigger_ack(t, p, ext_ag.token, tr.id, "done")
		testing.expect_value(t, ast, 200)
	}

	// Queue must now be empty (no duplicate from repeated 👀 add).
	empty_del: protocol.Agent_Trigger_Delivery
	st, empty_del = trigger_poll(t, p, ext_ag.token, 0)
	testing.expect_value(t, st, 200)
	_, has_extra := empty_del.trigger.?
	testing.expect(t, !has_extra, "duplicate reaction add must not create a second trigger")

	// 2. Negative / guardrail checks: none of these should enqueue any thread_reaction triggers.
	// - Reaction on external agent's non-root thread reply.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", ext_reply.id), alice_tok, `{"emoji":"👍"}`)
	testing.expect(t, ok && st == 201)
	// - Reaction on human-owned root message.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", human_root.id), bob_tok, `{"emoji":"👍"}`)
	testing.expect(t, ok && st == 201)
	// - Reaction by an agent (self and other agent) on external agent's root message.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", ext_root.id), ext_ag.token, `{"emoji":"🤖"}`)
	testing.expect(t, ok && st == 201)
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", ext_root.id), hosted_ag.token, `{"emoji":"🔥"}`)
	testing.expect(t, ok && st == 201)
	// - Reaction on hosted agent's root message.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", hosted_root.id), alice_tok, `{"emoji":"✅"}`)
	testing.expect(t, ok && st == 201)
	// - Reaction on paused external agent's root message.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", paused_root.id), alice_tok, `{"emoji":"✅"}`)
	testing.expect(t, ok && st == 201)
	// - Reaction on non-member external agent's root message.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", nonmem_root.id), alice_tok, `{"emoji":"✅"}`)
	testing.expect(t, ok && st == 201)

	for tok in ([]string{ext_ag.token, hosted_ag.token, paused_ag.token, nonmem_ag.token}) {
		pst, d := trigger_poll(t, p, tok, 0)
		testing.expect_value(t, pst, 200)
		_, has := d.trigger.?
		testing.expect(t, !has, "guardrail reaction must not enqueue thread_reaction trigger")
	}

	// 3. Long-poll wakeup on both reaction add and reaction remove.
	Poll_Arg :: struct {
		port:  int,
		token: string,
		alloc: mem.Allocator,
		st:    int,
		body:  string,
		ok:    bool,
	}
	poll_proc :: proc(raw: rawptr) {
		context = runtime.default_context()
		defer free_all(context.temp_allocator)
		a := cast(^Poll_Arg)raw
		st_r, b_r, ok_r := test_http_call(a.port, "GET", "/v1/agents/me/triggers?wait=5", a.token, "")
		a.st = st_r
		a.body = strings.clone(b_r, a.alloc)
		a.ok = ok_r
	}

	// 3a. Wake on add reaction.
	arg_add := Poll_Arg{port = p, token = ext_ag.token, alloc = context.allocator}
	thr_add := thread.create_and_start_with_data(&arg_add, poll_proc)
	time.sleep(80 * time.Millisecond)
	t0 := time.now()
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", ext_root.id), alice_tok, `{"emoji":"🎉"}`)
	testing.expect(t, ok && st == 201)
	thread.join(thr_add)
	thread.destroy(thr_add)
	defer delete(arg_add.body)
	testing.expect(t, time.diff(t0, time.now()) < 2 * time.Second, "long-poll must wake immediately on reaction.added")
	testing.expect(t, arg_add.ok && arg_add.st == 200)
	del_add: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)arg_add.body, &del_add, allocator = context.temp_allocator) == nil)
	tr_add, has_tr_add := del_add.trigger.?
	testing.expect(t, has_tr_add && tr_add.kind == "thread_reaction" && tr_add.emoji == "🎉" && tr_add.action == "added")
	st, _ = trigger_ack(t, p, ext_ag.token, tr_add.id, "done")
	testing.expect_value(t, st, 200)

	// 3b. Wake on remove reaction.
	arg_rem := Poll_Arg{port = p, token = ext_ag.token, alloc = context.allocator}
	thr_rem := thread.create_and_start_with_data(&arg_rem, poll_proc)
	time.sleep(80 * time.Millisecond)
	t1 := time.now()
	party_enc := protocol.form_url_encode("🎉", context.temp_allocator)
	st, _, ok = test_http_call(p, "DELETE", fmt.tprintf("/v1/messages/%s/reactions/%s", ext_root.id, party_enc), alice_tok, "")
	testing.expect(t, ok && st == 200)
	thread.join(thr_rem)
	thread.destroy(thr_rem)
	defer delete(arg_rem.body)
	testing.expect(t, time.diff(t1, time.now()) < 2 * time.Second, "long-poll must wake immediately on reaction.removed")
	testing.expect(t, arg_rem.ok && arg_rem.st == 200)
	del_rem: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)arg_rem.body, &del_rem, allocator = context.temp_allocator) == nil)
	tr_rem, has_tr_rem := del_rem.trigger.?
	testing.expect(t, has_tr_rem && tr_rem.kind == "thread_reaction" && tr_rem.emoji == "🎉" && tr_rem.action == "removed")
	st, _ = trigger_ack(t, p, ext_ag.token, tr_rem.id, "done")
	testing.expect_value(t, st, 200)

	// 4. thread_reaction triggers draw from their own daily pool (same size as daily_turn_budget):
	//    they are capped, but never consume the budget for normal turns.
	budget_ag := visicomms_spawn_agent(t, p, ws_id, alice_tok, "budgetext", "Budget Ext", "external")
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", gen_ch.id),
		alice_tok,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, budget_ag.actor.id),
	)
	testing.expect(t, ok && st == 200)
	st, _, ok = test_http_call(
		p,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", budget_ag.actor.id),
		alice_tok,
		`{"daily_turn_budget":1}`,
	)
	testing.expect(t, ok && st == 200)

	budget_root := post_msg(t, p, gen_ch.id, budget_ag.token, "Budget root card", "")
	for em in ([]string{"👀", "✅", "🚀"}) {
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/messages/%s/reactions", budget_root.id),
			alice_tok,
			fmt.tprintf(`{{"emoji":"%s"}}`, em),
		)
		testing.expect(t, ok && st == 201)
	}

	// Only 1 of the 3 reaction triggers is delivered: the reaction pool is capped at 1 too.
	{
		pst, d := trigger_poll(t, p, budget_ag.token, 0)
		testing.expect_value(t, pst, 200)
		tr, has := d.trigger.?
		testing.expect(t, has && tr.kind == "thread_reaction", "expected the first reaction trigger")
		ast, _ := trigger_ack(t, p, budget_ag.token, tr.id, "done")
		testing.expect_value(t, ast, 200)
		pst2, d2 := trigger_poll(t, p, budget_ag.token, 0)
		testing.expect_value(t, pst2, 200)
		_, has2 := d2.trigger.?
		testing.expect(t, !has2, "reactions past the daily pool must be dropped")
	}

	// After the reaction pool is used up, the agent's budgeted mention turn (budget=1) must STILL fire,
	// while a 2nd mention turn IS dropped by daily_turn_budget=1.
	_ = post_msg(t, p, gen_ch.id, alice_tok, "Hey @budgetext first question", "")
	_ = post_msg(t, p, gen_ch.id, alice_tok, "Hey @budgetext second question", "")

	m1_st, m1_del := trigger_poll(t, p, budget_ag.token, 0)
	testing.expect_value(t, m1_st, 200)
	m1_tr, has_m1 := m1_del.trigger.?
	testing.expect(t, has_m1 && m1_tr.kind == "mention", "reactions must not consume daily_turn_budget for mentions")
	ast, _ := trigger_ack(t, p, budget_ag.token, m1_tr.id, "done")
	testing.expect_value(t, ast, 200)

	m2_st, m2_del := trigger_poll(t, p, budget_ag.token, 0)
	testing.expect_value(t, m2_st, 200)
	_, has_m2 := m2_del.trigger.?
	testing.expect(t, !has_m2, "2nd mention must still be dropped by daily_turn_budget=1")

	// Confirm 2 thread_reaction triggers and exactly 1 mention trigger were dropped.
	rx_dropped := 0
	mention_dropped := 0
	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		for _, tr in srv.store.agent_triggers {
			if tr.agent_actor_id != budget_ag.actor.id || tr.state != "dropped" {
				continue
			}
			if tr.kind == "thread_reaction" {
				rx_dropped += 1
			} else if tr.kind == "mention" {
				mention_dropped += 1
			}
		}
	}
	testing.expect_value(t, rx_dropped, 2)
	testing.expect_value(t, mention_dropped, 1)
}

@(test)
test_edit_message_preserves_hydrated_reactions_and_thread_metadata :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	st, body, ok := test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"edit-hyd","workspace_name":"Edit Hyd","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	bridge := visicomms_spawn_agent(t, p, boot.workspace.id, boot.token, "bridge", "Bridge", "external")
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, bridge.actor.id),
	)
	testing.expect(t, ok && st == 200)

	// Bridge posts a root card.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		bridge.token,
		`{"body":"[Open] Customer ticket #101"}`,
	)
	testing.expect(t, ok && st == 201)
	root: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &root, allocator = context.temp_allocator) == nil)

	// Alice adds two reactions and posts a thread reply.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", root.id), boot.token, `{"emoji":"👀"}`)
	testing.expect(t, ok && st == 201)
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", root.id), boot.token, `{"emoji":"✅"}`)
	testing.expect(t, ok && st == 201)
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"body":"On it!","thread_root_id":"%s"}}`, root.id),
	)
	testing.expect(t, ok && st == 201)

	seq_before_edit := store_latest_seq(&srv.store)

	// Bridge edits the root card in place.
	st, body, ok = test_http_call(
		p,
		"PATCH",
		fmt.tprintf("/v1/messages/%s", root.id),
		bridge.token,
		`{"body":"[Resolved] Customer ticket #101"}`,
	)
	testing.expect(t, ok && st == 200)
	edited: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &edited, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, edited.body, "[Resolved] Customer ticket #101")
	testing.expect(t, edited.edited_at > 0)
	testing.expect_value(t, len(edited.reactions), 2)
	testing.expect_value(t, len(edited.thread_participant_ids), 1)
	testing.expect_value(t, edited.thread_participant_ids[0], boot.actor.id)

	// Verify emitted message.updated event payload also preserves hydrated reactions and thread participants!
	st, body, ok = test_http_call(
		p,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/events?after_seq=%d", boot.workspace.id, seq_before_edit),
		boot.token,
		"",
	)
	testing.expect(t, ok && st == 200)
	Events_Resp :: struct {
		events: []protocol.Event `json:"events"`,
	}
	ev_resp: Events_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ev_resp, allocator = context.temp_allocator) == nil)
	found_updated := false
	for ev in ev_resp.events {
		if ev.type == "message.updated" {
			found_updated = true
			ev_msg: protocol.Message
			testing.expect(t, json.unmarshal(transmute([]byte)ev.payload_json, &ev_msg, allocator = context.temp_allocator) == nil)
			testing.expect_value(t, ev_msg.id, root.id)
			testing.expect_value(t, ev_msg.body, "[Resolved] Customer ticket #101")
			testing.expect_value(t, len(ev_msg.reactions), 2)
			has_eyes := false
			has_check := false
			for r in ev_msg.reactions {
				if r.emoji == "👀" {
					has_eyes = true
				} else if r.emoji == "✅" {
					has_check = true
				}
			}
			testing.expect(t, has_eyes && has_check, "message.updated must preserve both reactions")
			testing.expect_value(t, len(ev_msg.thread_participant_ids), 1)
			testing.expect_value(t, ev_msg.thread_participant_ids[0], boot.actor.id)
		}
	}
	testing.expect(t, found_updated, "expected message.updated event")
}

@(test)
test_postgres_thread_reaction_triggers_and_accounts_subject_restart :: proc(t: ^testing.T) {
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
		testing.expect_value(t, pq.exec_sql(conn, "TRUNCATE TABLE workspaces, users CASCADE"), "")
	}

	ws_id: string
	alice_id: string
	bridge_tok: string
	root_id: string

	// Phase 1: persist OIDC org member, external agent, root card, and multiple reactions on the same card.
	{
		srv1 := new(Server)
		defer free(srv1)
		testing.expect_value(t, server_init(srv1, Config{host = "127.0.0.1", port = 0, database_url = db_url}), "")
		server_start_async(srv1)
		defer server_stop(srv1)
		p := srv1.bound_port

		w_id, alice, alice_tok := visicomms_setup_org_member(
			t,
			srv1,
			"https://accounts.visioffice.test",
			"org_pg_rx",
			"sub-pg-alice",
			"alice@pg.test",
			"Alice PG",
			"owner",
		)
		ws_id = strings.clone(w_id, context.temp_allocator)
		alice_id = strings.clone(alice.id, context.temp_allocator)
		gen_ch := visicomms_find_general_channel(t, p, ws_id, alice_tok)

		bridge := visicomms_spawn_agent(t, p, ws_id, alice_tok, "pgbridge", "PG Bridge", "external")
		bridge_tok = strings.clone(bridge.token, context.temp_allocator)

		st, _, ok := test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", gen_ch.id),
			alice_tok,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, bridge.actor.id),
		)
		testing.expect(t, ok && st == 200)

		body: string
		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/messages", gen_ch.id),
			bridge.token,
			`{"body":"PG Root Card"}`,
		)
		testing.expect(t, ok && st == 201)
		root: protocol.Message
		testing.expect(t, json.unmarshal(transmute([]byte)body, &root, allocator = context.temp_allocator) == nil)
		root_id = strings.clone(root.id, context.temp_allocator)

		// Add 👀, add ✅, remove 👀, re-add 👀 on the SAME root card!
		st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", root.id), alice_tok, `{"emoji":"👀"}`)
		testing.expect(t, ok && st == 201)
		st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", root.id), alice_tok, `{"emoji":"✅"}`)
		testing.expect(t, ok && st == 201)
		eyes_enc := protocol.form_url_encode("👀", context.temp_allocator)
		st, _, ok = test_http_call(p, "DELETE", fmt.tprintf("/v1/messages/%s/reactions/%s", root.id, eyes_enc), alice_tok, "")
		testing.expect(t, ok && st == 200)
		st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/messages/%s/reactions", root.id), alice_tok, `{"emoji":"👀"}`)
		testing.expect(t, ok && st == 201)
	}

	// Phase 2: restart server #2 from Postgres (also re-runs all migrations with 4 thread_reaction rows present!)
	{
		srv2 := new(Server)
		defer free(srv2)
		testing.expect_value(t, server_init(srv2, Config{host = "127.0.0.1", port = 0, database_url = db_url}), "")
		server_start_async(srv2)
		defer server_stop(srv2)
		p := srv2.bound_port

		// /actors still hydrates accounts_subject after restart.
		st, body, ok := test_http_call(p, "GET", fmt.tprintf("/v1/workspaces/%s/actors", ws_id), bridge_tok, "")
		testing.expect(t, ok && st == 200)
		testing.expect(t, strings.contains(body, `"accounts_subject":"sub-pg-alice"`))

		// All 4 thread_reaction triggers survived restart in order with full metadata + author.accounts_subject.
		want := [4][2]string{
			{"👀", "added"},
			{"✅", "added"},
			{"👀", "removed"},
			{"👀", "added"},
		}
		for w in want {
			pst, del := trigger_poll(t, p, bridge_tok, 0)
			testing.expect_value(t, pst, 200)
			tr, has_tr := del.trigger.?
			testing.expect(t, has_tr)
			testing.expect_value(t, tr.kind, "thread_reaction")
			testing.expect_value(t, tr.message_id, root_id)
			testing.expect_value(t, tr.thread_root_id, root_id)
			testing.expect_value(t, tr.emoji, w[0])
			testing.expect_value(t, tr.action, w[1])
			testing.expect_value(t, tr.reaction_actor_id, alice_id)

			ctx, has_ctx := del.ctx.?
			testing.expect(t, has_ctx)
			testing.expect_value(t, ctx.emoji, w[0])
			testing.expect_value(t, ctx.action, w[1])
			auth, has_auth := ctx.author.?
			testing.expect(t, has_auth)
			testing.expect_value(t, auth.id, alice_id)
			testing.expect_value(t, auth.accounts_subject, "sub-pg-alice")

			ast, _ := trigger_ack(t, p, bridge_tok, tr.id, "done")
			testing.expect_value(t, ast, 200)
		}
	}
}
