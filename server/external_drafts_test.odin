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
ext_draft_setup_oidc_human :: proc(
	s: ^Store,
	workspace_id: string,
	actor_id: string,
	org_id: string,
	subject: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	if ws, ok := s.workspaces[workspace_id]; ok {
		ws.external_org_id = strings.clone(org_id)
		s.workspaces[workspace_id] = ws
	}
	now := protocol.now_unix()
	user := protocol.User{
		id           = protocol.new_id("usr"),
		issuer       = strings.clone("https://accounts.visioffice.test"),
		subject      = strings.clone(subject),
		email        = strings.clone("ryan@visioffice.test"),
		display_name = strings.clone("Ryan"),
		created_at   = now,
		updated_at   = now,
	}
	s.users[user.id] = user
	if act, ok := s.actors[actor_id]; ok {
		act.user_id = strings.clone(user.id)
		s.actors[actor_id] = act
	}
}

@(test)
test_external_drafts_send_edited_delivery_idempotency_and_subject :: proc(t: ^testing.T) {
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

	// Bootstrap workspace & link human resolver to an Accounts OIDC user + external_org_id
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"ext-draft-ws","workspace_name":"Ext Drafts","handle":"ryan","display_name":"Ryan"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)
	ext_draft_setup_oidc_human(&srv.store, boot.workspace.id, boot.actor.id, "org_visicomms_1", "sub_ryan_accounts_123")

	// Create an external runtime agent and a hosted runtime agent
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"visicomms","display_name":"VisiComms Bridge"}`,
	)
	testing.expect(t, ok && st == 201)
	ext_agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ext_agent, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", ext_agent.actor.id),
		boot.token,
		`{"runtime":"external","enabled":true}`,
	)
	testing.expect(t, ok && st == 200)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"hostedbot","display_name":"Hosted Bot"}`,
	)
	testing.expect(t, ok && st == 201)
	hosted_agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &hosted_agent, allocator = context.temp_allocator) == nil)

	// Add both agents to #general
	for aid in ([]string{ext_agent.actor.id, hosted_agent.actor.id}) {
		st, _, ok = test_http_call(
			port,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, aid),
		)
		testing.expect(t, ok && st == 200)
	}

	// Post a thread root message
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"Customer email thread root"}`,
	)
	testing.expect(t, ok && st == 201)
	root_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &root_msg, allocator = context.temp_allocator) == nil)

	// 1. Hosted agent trying delivery_mode="external" is rejected (403)
	st, _, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		hosted_agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"nope","delivery_mode":"external"}}`, boot.channel.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 2. external_ref > 128 chars is rejected (400)
	long_ref := strings.repeat("a", 129, context.temp_allocator)
	st, _, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		ext_agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"too long ref","delivery_mode":"external","external_ref":"%s"}}`, boot.channel.id, long_ref),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// Connect human WebSocket to observe events
	ws_sock := drafts_dial_ws(t, port, boot.token)
	defer net.close(ws_sock)

	// 3. External agent creates an external-delivery draft in the thread
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		ext_agent.token,
		fmt.tprintf(
			`{{"channel_id":"%s","thread_root_id":"%s","body":"Original email draft","delivery_mode":"external","external_ref":"email_draft_99"}}`,
			boot.channel.id,
			root_msg.id,
		),
	)
	testing.expect(t, ok)
	testing.expectf(t, st == 201, "expected 201, got %d: %s", st, body)
	draft1: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &draft1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, draft1.state, "pending")
	testing.expect_value(t, draft1.delivery_mode, "external")
	testing.expect_value(t, draft1.external_ref, "email_draft_99")

	evt_created := drafts_read_next_ws_event(t, ws_sock)
	testing.expect_value(t, evt_created.type, "agent.draft")

	// 4. Human clicks Send (unedited): transitions pending -> sending, emits agent.draft_updated, does NOT post message yet
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/drafts/%s/send", draft1.id),
		boot.token,
		`{}`,
	)
	testing.expect(t, ok)
	testing.expectf(t, st == 200, "expected 200, got %d: %s", st, body)
	testing.expect(t, !strings.contains(body, `"message"`), "external send must omit message until confirmed")
	send_only: Draft_Only_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &send_only, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, send_only.draft.state, "sending")
	testing.expect_value(t, send_only.draft.edited, false)
	testing.expect_value(t, send_only.draft.resolved_by, boot.actor.id)
	testing.expect(t, send_only.draft.resolved_at > 0)

	evt_updated := drafts_read_next_ws_event(t, ws_sock)
	testing.expect_value(t, evt_updated.type, "agent.draft_updated")

	// Double-resolve while sending must return 409
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/send", draft1.id), boot.token, `{}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 409)

	// No thread reply posted yet
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/messages?thread_root_id=%s", boot.channel.id, root_msg.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	testing.expect(t, !strings.contains(body, "Original email draft"), "message must not be posted before delivery confirmation")

	// GET /v1/channels/:id/drafts must still include the `sending` draft
	Drafts_Wrap :: struct {
		drafts: []protocol.Agent_Draft `json:"drafts"`,
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/drafts", boot.channel.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	dw: Drafts_Wrap
	testing.expect(t, json.unmarshal(transmute([]byte)body, &dw, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(dw.drafts), 1)
	testing.expect_value(t, dw.drafts[0].state, "sending")
	testing.expect_value(t, dw.drafts[0].sending_timed_out, false)

	// Simulate >60s elapsed in sending state -> sending_timed_out becomes true in GET /drafts
	{
		sync.mutex_lock(&srv.store.mu)
		dmut := srv.store.agent_drafts[draft1.id]
		dmut.resolved_at = protocol.now_unix() - 65
		srv.store.agent_drafts[draft1.id] = dmut
		sync.mutex_unlock(&srv.store.mu)
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/drafts", boot.channel.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	dw_to: Drafts_Wrap
	testing.expect(t, json.unmarshal(transmute([]byte)body, &dw_to, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(dw_to.drafts), 1)
	testing.expect_value(t, dw_to.drafts[0].sending_timed_out, true)

	// 5. External agent claims the durable `draft_resolved` trigger
	st, body, ok = test_http_call(port, "GET", "/v1/agents/me/triggers", ext_agent.token, "")
	testing.expect(t, ok && st == 200)
	deliv: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &deliv, allocator = context.temp_allocator) == nil)
	tr, has_tr := deliv.trigger.?
	testing.expect(t, has_tr, "expected draft_resolved trigger")
	testing.expect_value(t, tr.kind, "draft_resolved")
	testing.expect_value(t, tr.draft_id, draft1.id)
	testing.expect_value(t, tr.external_ref, "email_draft_99")
	testing.expect_value(t, tr.decision, "send")
	testing.expect_value(t, tr.body, "Original email draft")
	ed1, has_ed1 := tr.edited.?
	testing.expect(t, has_ed1 && !ed1, "unedited send trigger must have edited=false")
	testing.expect_value(t, tr.resolver_actor_id, boot.actor.id)
	testing.expect_value(t, tr.resolver_accounts_subject, "sub_ryan_accounts_123")

	// Non-owner agent and human cannot call /delivery (403)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/agents/me/drafts/%s/delivery", draft1.id), hosted_agent.token, `{"status":"sent"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/agents/me/drafts/%s/delivery", draft1.id), boot.token, `{"status":"sent"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 6. Owning agent confirms delivery via /v1/agents/:agent_id/drafts/:id/delivery {"status":"sent"}
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/agents/%s/drafts/%s/delivery", ext_agent.actor.id, draft1.id),
		ext_agent.token,
		`{"status":"sent"}`,
	)
	testing.expect(t, ok)
	testing.expectf(t, st == 200, "expected 200, got %d: %s", st, body)
	sent_res: Draft_Send_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sent_res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, sent_res.draft.state, "sent")
	testing.expect_value(t, sent_res.draft.message_id, sent_res.message.id)
	testing.expect_value(t, sent_res.message.author_id, ext_agent.actor.id)
	testing.expect_value(t, sent_res.message.thread_root_id, root_msg.id)
	testing.expect_value(t, sent_res.message.body, "Original email draft")
	app1, has_app1 := sent_res.message.approval.?
	testing.expect(t, has_app1)
	testing.expect_value(t, app1.approved_by, boot.actor.id)
	testing.expect_value(t, app1.edited, false)
	testing.expect_value(t, app1.draft_id, draft1.id)

	// WS must receive message.created and agent.draft_resolved
	saw_msg_evt := false
	saw_res_evt := false
	for _ in 0 ..< 2 {
		ev := drafts_read_next_ws_event(t, ws_sock)
		if ev.type == "message.created" {
			saw_msg_evt = true
		} else if ev.type == "agent.draft_resolved" {
			saw_res_evt = true
		}
	}
	testing.expect(t, saw_msg_evt && saw_res_evt)

	// 7. Idempotent retry of /delivery {"status":"sent"} returns 200 with SAME {draft, message}
	msg_count_before := len(srv.store.messages)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/agents/me/drafts/%s/delivery", draft1.id),
		ext_agent.token,
		`{"status":"sent"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	retry_res: Draft_Send_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &retry_res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, retry_res.draft.state, "sent")
	testing.expect_value(t, retry_res.message.id, sent_res.message.id)
	testing.expect_value(t, len(srv.store.messages), msg_count_before)

	// Ack trigger 1
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/agents/me/triggers/%s/ack", tr.id), ext_agent.token, `{"result":"done"}`)
	testing.expect(t, ok && st == 200)

	// 8. Edited send flow: pending -> sending (edited=true) -> edited_sent
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		ext_agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Draft v1","delivery_mode":"external","external_ref":"email_draft_100"}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 201)
	draft2: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &draft2, allocator = context.temp_allocator) == nil)
	_ = drafts_read_next_ws_event(t, ws_sock) // agent.draft

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/drafts/%s/send", draft2.id),
		boot.token,
		`{"body":"Draft v2 edited by Ryan"}`,
	)
	testing.expect(t, ok && st == 200)
	send2: Draft_Only_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &send2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, send2.draft.state, "sending")
	testing.expect_value(t, send2.draft.edited, true)
	testing.expect_value(t, send2.draft.body, "Draft v2 edited by Ryan")
	_ = drafts_read_next_ws_event(t, ws_sock) // agent.draft_updated

	// Claim trigger 2 and verify edited=true & updated body
	st, body, ok = test_http_call(port, "GET", "/v1/agents/me/triggers", ext_agent.token, "")
	testing.expect(t, ok && st == 200)
	deliv2: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &deliv2, allocator = context.temp_allocator) == nil)
	tr2, has_tr2 := deliv2.trigger.?
	testing.expect(t, has_tr2)
	testing.expect_value(t, tr2.decision, "send")
	testing.expect_value(t, tr2.body, "Draft v2 edited by Ryan")
	ed2, has_ed2 := tr2.edited.?
	testing.expect(t, has_ed2 && ed2)

	// Confirm delivery -> edited_sent with approval.edited == true
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/agents/me/drafts/%s/delivery", draft2.id),
		ext_agent.token,
		`{"status":"sent"}`,
	)
	testing.expect(t, ok && st == 200)
	sent2: Draft_Send_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sent2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, sent2.draft.state, "edited_sent")
	testing.expect_value(t, sent2.message.body, "Draft v2 edited by Ryan")
	app2, has_app2 := sent2.message.approval.?
	testing.expect(t, has_app2 && app2.edited && app2.approved_by == boot.actor.id && app2.draft_id == draft2.id)
}

@(test)
test_external_drafts_failed_discard_void_budget_bypass_and_awen_compat :: proc(t: ^testing.T) {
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
		`{"slug":"ext-fail-ws","workspace_name":"Ext Fail","handle":"ryan","display_name":"Ryan"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	// Create external agent with daily_turn_budget = 0 to prove draft_resolved bypasses daily_turn_budget!
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"bridge","display_name":"Bridge Agent"}`,
	)
	testing.expect(t, ok && st == 201)
	ext_agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ext_agent, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", ext_agent.actor.id),
		boot.token,
		`{"runtime":"external","enabled":true,"daily_turn_budget":0}`,
	)
	testing.expect(t, ok && st == 200)

	// Another agent to verify non-owner void 403
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"otherbot","display_name":"Other Bot"}`,
	)
	testing.expect(t, ok && st == 201)
	other_agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &other_agent, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, ext_agent.actor.id),
	)
	testing.expect(t, ok && st == 200)

	ws_sock := drafts_dial_ws(t, port, boot.token)
	defer net.close(ws_sock)

	// 1. pending -> sending -> failed -> discarded (without re-triggering)
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		ext_agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Will fail delivery","delivery_mode":"external","external_ref":"ref_fail"}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 201)
	d_fail: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &d_fail, allocator = context.temp_allocator) == nil)
	_ = drafts_read_next_ws_event(t, ws_sock) // agent.draft

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/send", d_fail.id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)
	_ = drafts_read_next_ws_event(t, ws_sock) // agent.draft_updated

	// Even though daily_turn_budget == 0, draft_resolved trigger MUST be pending & claimable!
	st, body, ok = test_http_call(port, "GET", "/v1/agents/me/triggers", ext_agent.token, "")
	testing.expect(t, ok && st == 200)
	deliv_f: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &deliv_f, allocator = context.temp_allocator) == nil)
	tr_f, has_tr_f := deliv_f.trigger.?
	testing.expect(t, has_tr_f, "draft_resolved must bypass daily_turn_budget=0")
	testing.expect_value(t, tr_f.kind, "draft_resolved")
	testing.expect_value(t, tr_f.state, "claimed")
	testing.expect_value(t, tr_f.resolver_accounts_subject, "") // local workspace without external_org_id
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/agents/me/triggers/%s/ack", tr_f.id), ext_agent.token, `{"result":"done"}`)
	testing.expect(t, ok && st == 200)

	// Cannot void a `sending` draft -> 409
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/agents/me/drafts/%s/void", d_fail.id), ext_agent.token, `{}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 409)

	// Agent reports delivery failure
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/agents/me/drafts/%s/delivery", d_fail.id),
		ext_agent.token,
		`{"status":"failed","error":"Mailbox quota exceeded"}`,
	)
	testing.expect(t, ok && st == 200)
	fail_res: Draft_Only_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &fail_res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, fail_res.draft.state, "failed")
	testing.expect_value(t, fail_res.draft.delivery_error, "Mailbox quota exceeded")

	// WS must receive agent.draft_updated (NOT agent.draft_resolved)
	evt_fail := drafts_read_next_ws_event(t, ws_sock)
	testing.expect_value(t, evt_fail.type, "agent.draft_updated")

	// GET /v1/channels/:id/drafts must list the failed draft
	Drafts_Wrap :: struct {
		drafts: []protocol.Agent_Draft `json:"drafts"`,
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/drafts", boot.channel.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	dw: Drafts_Wrap
	testing.expect(t, json.unmarshal(transmute([]byte)body, &dw, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(dw.drafts), 1)
	testing.expect_value(t, dw.drafts[0].state, "failed")
	testing.expect_value(t, dw.drafts[0].delivery_error, "Mailbox quota exceeded")

	// Human dismisses/discards the failed draft -> discarded, emits agent.draft_resolved, does NOT enqueue a trigger
	trig_count_before := len(srv.store.agent_triggers)
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/discard", d_fail.id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)
	disc_fail: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &disc_fail, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, disc_fail.state, "discarded")
	evt_disc_fail := drafts_read_next_ws_event(t, ws_sock)
	testing.expect_value(t, evt_disc_fail.type, "agent.draft_resolved")
	testing.expect_value(t, len(srv.store.agent_triggers), trig_count_before)

	// 2. pending -> discarded (external): enqueues draft_resolved trigger with decision="discard"
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		ext_agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Will be discarded","delivery_mode":"external","external_ref":"ref_disc"}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 201)
	d_disc: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &d_disc, allocator = context.temp_allocator) == nil)
	_ = drafts_read_next_ws_event(t, ws_sock) // agent.draft

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/discard", d_disc.id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)
	evt_disc := drafts_read_next_ws_event(t, ws_sock)
	testing.expect_value(t, evt_disc.type, "agent.draft_resolved")

	st, body, ok = test_http_call(port, "GET", "/v1/agents/me/triggers", ext_agent.token, "")
	testing.expect(t, ok && st == 200)
	deliv_d: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &deliv_d, allocator = context.temp_allocator) == nil)
	tr_d, has_tr_d := deliv_d.trigger.?
	testing.expect(t, has_tr_d)
	testing.expect_value(t, tr_d.kind, "draft_resolved")
	testing.expect_value(t, tr_d.decision, "discard")
	testing.expect_value(t, tr_d.draft_id, d_disc.id)
	testing.expect_value(t, tr_d.external_ref, "ref_disc")
	testing.expect_value(t, tr_d.resolver_actor_id, boot.actor.id)

	// Voiding an already-discarded draft returns 409
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/agents/me/drafts/%s/void", d_disc.id), ext_agent.token, `{}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 409)

	// 3. pending -> voided (+ idempotent repeat, non-owner 403)
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		ext_agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Will be voided","delivery_mode":"external","external_ref":"ref_void"}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 201)
	d_void: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &d_void, allocator = context.temp_allocator) == nil)
	_ = drafts_read_next_ws_event(t, ws_sock) // agent.draft

	// Non-owner agent and human cannot void -> 403
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/agents/me/drafts/%s/void", d_void.id), other_agent.token, `{}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/agents/me/drafts/%s/void", d_void.id), boot.token, `{}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Owning agent voids draft
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/agents/me/drafts/%s/void", d_void.id),
		ext_agent.token,
		`{"reason":"Customer already replied externally"}`,
	)
	testing.expect(t, ok && st == 200)
	void_res: Draft_Only_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &void_res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, void_res.draft.state, "voided")
	testing.expect_value(t, void_res.draft.void_reason, "Customer already replied externally")

	evt_void := drafts_read_next_ws_event(t, ws_sock)
	testing.expect_value(t, evt_void.type, "agent.draft_resolved")

	// Idempotent second void returns 200
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/agents/me/drafts/%s/void", d_void.id), ext_agent.token, `{}`)
	testing.expect(t, ok && st == 200)

	// 4. Backwards-compatible "awen" mode unchanged (posts immediately, returns {draft, message}, no draft_resolved trigger)
	tr_count_awen := len(srv.store.agent_triggers)
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/agents/me/drafts",
		ext_agent.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Normal awen draft"}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 201)
	d_awen: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &d_awen, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, d_awen.delivery_mode, "awen")

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/send", d_awen.id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)
	awen_res: Draft_Send_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &awen_res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, awen_res.draft.state, "sent")
	testing.expect(t, awen_res.message.id != "")
	testing.expect_value(t, len(srv.store.agent_triggers), tr_count_awen)
}

@(test)
test_external_drafts_stale_decisions_and_stuck_sending :: proc(t: ^testing.T) {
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

	st, body, ok := test_http_call(port, "POST", "/v1/auth/bootstrap", "", `{"slug":"ext-stale-ws","workspace_name":"Ext Stale","handle":"ryan","display_name":"Ryan"}`)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id), boot.token, `{"handle":"bridge","display_name":"Bridge Agent"}`)
	testing.expect(t, ok && st == 201)
	ext_agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ext_agent, allocator = context.temp_allocator) == nil)
	st, _, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/agents/%s/profile", ext_agent.actor.id), boot.token, `{"runtime":"external","enabled":true}`)
	testing.expect(t, ok && st == 200)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/members", boot.channel.id), boot.token, fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, ext_agent.actor.id))
	testing.expect(t, ok && st == 200)

	// 1. A send decision whose draft was already reported sent is not redelivered after
	//    its claim expires (the bridge crashed after delivering but before acking).
	st, body, ok = test_http_call(port, "POST", "/v1/agents/me/drafts", ext_agent.token, fmt.tprintf(`{{"channel_id":"%s","body":"Hello customer","delivery_mode":"external","external_ref":"ref_once"}}`, boot.channel.id))
	testing.expect(t, ok && st == 201)
	d1: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &d1, allocator = context.temp_allocator) == nil)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/send", d1.id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)
	st, body, ok = test_http_call(port, "GET", "/v1/agents/me/triggers", ext_agent.token, "")
	testing.expect(t, ok && st == 200)
	deliv: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &deliv, allocator = context.temp_allocator) == nil)
	tr1, has_tr1 := deliv.trigger.?
	testing.expect(t, has_tr1)
	testing.expect_value(t, tr1.kind, "draft_resolved")
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/agents/me/drafts/%s/delivery", d1.id), ext_agent.token, `{"status":"sent"}`)
	testing.expect(t, ok && st == 200)

	sync.mutex_lock(&srv.store.mu)
	agent_actor := srv.store.actors[ext_agent.actor.id]
	sync.mutex_unlock(&srv.store.mu)
	later := protocol.now_unix() + 3600
	redeliv, found, cerr := store_claim_next_trigger(&srv.store, agent_actor, now_override = later)
	testing.expect_value(t, cerr, "")
	if tr_again, has_again := redeliv.trigger.?; found && has_again {
		testing.expect(t, tr_again.id != tr1.id, "a send decision for an already-sent draft must not be redelivered")
	}
	sync.mutex_lock(&srv.store.mu)
	testing.expect_value(t, srv.store.agent_triggers[tr1.id].state, "dropped")
	sync.mutex_unlock(&srv.store.mu)

	// 2. A draft stuck in `sending` past the timeout can be discarded by a person.
	st, body, ok = test_http_call(port, "POST", "/v1/agents/me/drafts", ext_agent.token, fmt.tprintf(`{{"channel_id":"%s","body":"Never confirmed","delivery_mode":"external","external_ref":"ref_stuck"}}`, boot.channel.id))
	testing.expect(t, ok && st == 201)
	d2: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &d2, allocator = context.temp_allocator) == nil)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/send", d2.id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/discard", d2.id), boot.token, `{}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 409) // still within the timeout

	sync.mutex_lock(&srv.store.mu)
	stuck := srv.store.agent_drafts[d2.id]
	stuck.resolved_at -= EXTERNAL_DRAFT_SENDING_TIMEOUT_SECS + 1
	srv.store.agent_drafts[d2.id] = stuck
	sync.mutex_unlock(&srv.store.mu)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/discard", d2.id), boot.token, `{}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	sync.mutex_lock(&srv.store.mu)
	testing.expect_value(t, srv.store.agent_drafts[d2.id].state, "discarded")
	sync.mutex_unlock(&srv.store.mu)
}

@(test)
test_external_drafts_postgres_persistence :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	dsn := os.get_env("AWEN_TEST_DATABASE_URL", context.temp_allocator)
	if dsn == "" {
		return
	}

	conn, cerr := pq.connect(dsn)
	testing.expectf(t, cerr == "", "pg connect failed: %s", cerr)
	defer pq.PQfinish(conn)
	_ = pq.exec_sql(conn, "DROP SCHEMA public CASCADE; CREATE SCHEMA public;")

	ws_id, ch_id, agent_id, human_token, agent_token: string
	draft_sending_id, draft_failed_id, draft_voided_id: string

	{
		srv := new(Server)
		defer free(srv)
		err := server_init(
			srv,
			Config{
				host               = "127.0.0.1",
				port               = 0,
				database_url       = dsn,
				livekit_url        = "ws://localhost:7880",
				livekit_api_key    = "awen_test_key",
				livekit_api_secret = "awen_test_secret_32_bytes_minimum!!",
			},
		)
		testing.expect_value(t, err, "")
		server_start_async(srv)
		defer server_stop(srv)
		port := srv.bound_port

		st, body, ok := test_http_call(port, "POST", "/v1/auth/bootstrap", "", `{"slug":"pg-ext-dr","workspace_name":"PG Ext","handle":"ryan","display_name":"Ryan"}`)
		testing.expect(t, ok && st == 201)
		boot: Bootstrap_Result
		testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)
		ws_id = strings.clone(boot.workspace.id)
		ch_id = strings.clone(boot.channel.id)
		human_token = strings.clone(boot.token)

		st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/agents", ws_id), human_token, `{"handle":"extpg","display_name":"Ext PG"}`)
		testing.expect(t, ok && st == 201)
		ag: Agent_Result
		testing.expect(t, json.unmarshal(transmute([]byte)body, &ag, allocator = context.temp_allocator) == nil)
		agent_id = strings.clone(ag.actor.id)
		agent_token = strings.clone(ag.token)

		st, _, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/agents/%s/profile", agent_id), human_token, `{"runtime":"external","enabled":true}`)
		testing.expect(t, ok && st == 200)
		st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/members", ch_id), human_token, fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, agent_id))
		testing.expect(t, ok && st == 200)

		// Sending draft (edited, internal note on external thread)
		st, _, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/agents/%s/profile", agent_id), human_token, `{"allowed_tools":["external_threads"]}`)
		testing.expect(t, ok && st == 200)
		st, body, ok = test_http_call(
			port,
			"POST",
			fmt.tprintf("/v1/channels/%s/messages", ch_id),
			agent_token,
			`{"body":"PG visitor chat","external_thread":{"app":"visicomms","channel":"chat","label":"Website chat","state":"waiting"}}`,
		)
		testing.expect(t, ok && st == 201)
		pg_ext_root: protocol.Message
		testing.expect(t, json.unmarshal(transmute([]byte)body, &pg_ext_root, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call(
			port,
			"POST",
			"/v1/agents/me/drafts",
			agent_token,
			fmt.tprintf(`{{"channel_id":"%s","thread_root_id":"%s","body":"Original","delivery_mode":"external","external_ref":"pg_ref_1","internal":true}}`, ch_id, pg_ext_root.id),
		)
		testing.expect(t, ok && st == 201)
		d1: protocol.Agent_Draft
		testing.expect(t, json.unmarshal(transmute([]byte)body, &d1, allocator = context.temp_allocator) == nil)
		draft_sending_id = strings.clone(d1.id)
		st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/send", draft_sending_id), human_token, `{"body":"Edited PG body"}`)
		testing.expect(t, ok && st == 200)

		// Failed draft
		st, body, ok = test_http_call(port, "POST", "/v1/agents/me/drafts", agent_token, fmt.tprintf(`{{"channel_id":"%s","body":"Fail body","delivery_mode":"external","external_ref":"pg_ref_2"}}`, ch_id))
		testing.expect(t, ok && st == 201)
		d2: protocol.Agent_Draft
		testing.expect(t, json.unmarshal(transmute([]byte)body, &d2, allocator = context.temp_allocator) == nil)
		draft_failed_id = strings.clone(d2.id)
		st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/drafts/%s/send", draft_failed_id), human_token, `{}`)
		testing.expect(t, ok && st == 200)
		st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/agents/me/drafts/%s/delivery", draft_failed_id), agent_token, `{"status":"failed","error":"SMTP down"}`)
		testing.expect(t, ok && st == 200)

		// Voided draft
		st, body, ok = test_http_call(port, "POST", "/v1/agents/me/drafts", agent_token, fmt.tprintf(`{{"channel_id":"%s","body":"Void body","delivery_mode":"external","external_ref":"pg_ref_3"}}`, ch_id))
		testing.expect(t, ok && st == 201)
		d3: protocol.Agent_Draft
		testing.expect(t, json.unmarshal(transmute([]byte)body, &d3, allocator = context.temp_allocator) == nil)
		draft_voided_id = strings.clone(d3.id)
		st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/agents/me/drafts/%s/void", draft_voided_id), agent_token, `{"reason":"superseded"}`)
		testing.expect(t, ok && st == 200)
	}

	// Restart server from Postgres and verify full hydration of drafts & draft_resolved triggers
	{
		srv2 := new(Server)
		defer free(srv2)
		err := server_init(
			srv2,
			Config{
				host               = "127.0.0.1",
				port               = 0,
				database_url       = dsn,
				livekit_url        = "ws://localhost:7880",
				livekit_api_key    = "awen_test_key",
				livekit_api_secret = "awen_test_secret_32_bytes_minimum!!",
			},
		)
		testing.expect_value(t, err, "")
		server_start_async(srv2)
		defer server_stop(srv2)
		port2 := srv2.bound_port

		d_send := srv2.store.agent_drafts[draft_sending_id]
		testing.expect_value(t, d_send.state, "sending")
		testing.expect_value(t, d_send.delivery_mode, "external")
		testing.expect_value(t, d_send.external_ref, "pg_ref_1")
		testing.expect_value(t, d_send.edited, true)
		testing.expect_value(t, d_send.internal, true)
		testing.expect_value(t, d_send.body, "Edited PG body")

		d_fail := srv2.store.agent_drafts[draft_failed_id]
		testing.expect_value(t, d_fail.state, "failed")
		testing.expect_value(t, d_fail.delivery_error, "SMTP down")

		d_void := srv2.store.agent_drafts[draft_voided_id]
		testing.expect_value(t, d_void.state, "voided")
		testing.expect_value(t, d_void.void_reason, "superseded")

		// Claim the hydrated draft_resolved trigger
		st, body, ok := test_http_call(port2, "GET", "/v1/agents/me/triggers", agent_token, "")
		testing.expect(t, ok && st == 200)
		deliv: protocol.Agent_Trigger_Delivery
		testing.expect(t, json.unmarshal(transmute([]byte)body, &deliv, allocator = context.temp_allocator) == nil)
		tr, has_tr := deliv.trigger.?
		testing.expect(t, has_tr)
		testing.expect_value(t, tr.kind, "draft_resolved")
		testing.expect_value(t, tr.draft_id, draft_sending_id)
		testing.expect_value(t, tr.external_ref, "pg_ref_1")
		testing.expect_value(t, tr.decision, "send")
		testing.expect_value(t, tr.body, "Edited PG body")
		ed, has_ed := tr.edited.?
		testing.expect(t, has_ed && ed)
	}
}

@(test)
test_internal_note_agent_drafts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	st, body, ok := test_http_call(p, "POST", "/v1/auth/bootstrap", "", `{"slug":"int-drf","workspace_name":"Int Drafts","handle":"ryan","display_name":"Ryan"}`)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	// Spawn external bridge agent and a hosted helper agent, both members of #general
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"visicomms","display_name":"VisiComms","runtime":"external","allowed_tools":["external_threads"]}`,
	)
	testing.expect(t, ok && st == 201)
	bridge: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &bridge, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"billing","display_name":"Billing Helper","runtime":"hosted"}`,
	)
	testing.expect(t, ok && st == 201)
	hosted: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &hosted, allocator = context.temp_allocator) == nil)

	for aid in ([]string{bridge.actor.id, hosted.actor.id}) {
		st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/members", boot.channel.id), boot.token, fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, aid))
		testing.expect(t, ok && st == 200)
	}

	msg_path := fmt.tprintf("/v1/channels/%s/messages", boot.channel.id)
	// Normal (non-external) root message
	st, body, ok = test_http_call(p, "POST", msg_path, boot.token, `{"body":"Normal team thread"}`)
	testing.expect(t, ok && st == 201)
	normal_root: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &normal_root, allocator = context.temp_allocator) == nil)

	// External customer root message created by bridge
	st, body, ok = test_http_call(
		p,
		"POST",
		msg_path,
		bridge.token,
		`{"body":"Visitor: invoice question","external_thread":{"app":"visicomms","channel":"chat","label":"Website chat","state":"waiting"}}`,
	)
	testing.expect(t, ok && st == 201)
	ext_root: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ext_root, allocator = context.temp_allocator) == nil)

	// 1. Validation failures: internal draft on top-level message or non-external thread -> 400
	st, _, ok = test_http_call(p, "POST", "/v1/agents/me/drafts", hosted.token, fmt.tprintf(`{{"channel_id":"%s","body":"Top-level internal","internal":true}}`, boot.channel.id))
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	st, _, ok = test_http_call(p, "POST", "/v1/agents/me/drafts", hosted.token, fmt.tprintf(`{{"channel_id":"%s","thread_root_id":"%s","body":"Not external","internal":true}}`, boot.channel.id, normal_root.id))
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 2. Hosted agent creates an internal-note draft (`delivery_mode: "awen"`) in the external thread.
	st, body, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/drafts",
		hosted.token,
		fmt.tprintf(`{{"channel_id":"%s","thread_root_id":"%s","body":"Account has $450 balance due","internal":true}}`, boot.channel.id, ext_root.id),
	)
	testing.expect(t, ok && st == 201)
	awen_note_draft: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &awen_note_draft, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, awen_note_draft.internal, true)

	// Approving the draft posts a message with internal: true (so bridge never forwards to visitor).
	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/drafts/%s/send", awen_note_draft.id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)
	awen_send: Draft_Send_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &awen_send, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, awen_send.draft.internal, true)
	testing.expect_value(t, awen_send.message.internal, true)
	testing.expect_value(t, awen_send.message.thread_root_id, ext_root.id)

	// 3. External bridge creates an internal-note draft (`delivery_mode: "external"`).
	st, body, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/drafts",
		bridge.token,
		fmt.tprintf(`{{"channel_id":"%s","thread_root_id":"%s","body":"VIP customer flag","delivery_mode":"external","external_ref":"prop_note_1","internal":true}}`, boot.channel.id, ext_root.id),
	)
	testing.expect(t, ok && st == 201)
	ext_note_draft: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ext_note_draft, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, ext_note_draft.internal, true)

	// Approving moves to `sending` and enqueues `draft_resolved` carrying context.draft.internal == true.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/drafts/%s/send", ext_note_draft.id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)

	// Drain any earlier thread_reply trigger from the hosted agent's note to reach draft_resolved.
	found_draft_trig := false
	for _ in 0 ..< 4 {
		tst, tbody, tok := test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", bridge.token, "")
		testing.expect(t, tok && tst == 200)
		deliv: protocol.Agent_Trigger_Delivery
		testing.expect(t, json.unmarshal(transmute([]byte)tbody, &deliv, allocator = context.temp_allocator) == nil)
		tr, has_tr := deliv.trigger.?
		if !has_tr {
			break
		}
		if tr.kind == "draft_resolved" && tr.draft_id == ext_note_draft.id {
			found_draft_trig = true
			ctx, has_ctx := deliv.ctx.?
			testing.expect(t, has_ctx)
			ctx_d, has_d := ctx.draft.?
			testing.expect(t, has_d && ctx_d.internal)
		}
		_, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/agents/me/triggers/%s/ack", tr.id), bridge.token, `{"result":"done"}`)
	}
	testing.expect(t, found_draft_trig, "expected draft_resolved trigger with internal=true")

	// Confirming delivery posts the final Awen message with internal: true.
	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/agents/me/drafts/%s/delivery", ext_note_draft.id), bridge.token, `{"status":"sent"}`)
	testing.expect(t, ok && st == 200)
	ext_deliv_res: Draft_Send_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ext_deliv_res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, ext_deliv_res.message.internal, true)
	testing.expect_value(t, ext_deliv_res.draft.internal, true)
}
