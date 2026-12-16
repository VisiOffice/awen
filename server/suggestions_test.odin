#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "awen:pq"
import "awen:protocol"

@(test)
test_suggestions_lifecycle_autonomy_override_dismiss_suppression_and_expiry :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(
		srv,
		Config{
			host                    = "127.0.0.1",
			port                    = 0,
			proactive_noise_budget  = 5,
			proactive_debounce_secs = 10,
			suggestion_ttl_secs     = 24 * 60 * 60,
		},
	)
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	// 1. Bootstrap workspace + human owner Alice, add a second human Bob (non-owner, non-admin).
	st, body, ok := test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"sug-ws","workspace_name":"Suggestions WS","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)
	bob, bob_tok := drafts_add_human(&srv.store, boot.workspace.id, "bob", "Bob")

	// Create a second channel #support.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"kind":"public","name":"support","topic":"Customer questions"}`,
	)
	testing.expect(t, ok && st == 201)
	support_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &support_ch, allocator = context.temp_allocator) == nil)

	// Spawn agent @helper with default profile autonomy = "on_request".
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"helper","display_name":"Helper","autonomy":"on_request","send_mode":"direct"}`,
	)
	testing.expect(t, ok && st == 201)
	helper: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &helper, allocator = context.temp_allocator) == nil)

	// 2. Non-member agent cannot create suggestion -> 403.
	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/suggestions",
		helper.token,
		fmt.tprintf(`{{"channel_id":"%s","summary":"Offer help","proposed_action":"Reply with FAQ"}}`, support_ch.id),
	)
	testing.expect(t, ok && st == 403)

	// Add @helper to #general and #support.
	for cid in ([]string{boot.channel.id, support_ch.id}) {
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", cid),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, helper.actor.id),
		)
		testing.expect(t, ok && st == 200)
	}

	// 3. `on_request` agent cannot create suggestions or post with proactive:true -> 403.
	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/suggestions",
		helper.token,
		fmt.tprintf(`{{"channel_id":"%s","summary":"Offer help","proposed_action":"Reply with FAQ"}}`, support_ch.id),
	)
	testing.expect(t, ok && st == 403)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", support_ch.id),
		helper.token,
		`{"body":"Unsolicited post","proactive":true}`,
	)
	testing.expect(t, ok && st == 403)

	// Human cannot create suggestions -> 403.
	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/suggestions",
		boot.token,
		fmt.tprintf(`{{"channel_id":"%s","summary":"Human offer","proposed_action":"Do thing"}}`, support_ch.id),
	)
	testing.expect(t, ok && st == 403)

	// 4. Per-channel autonomy override: non-owner Bob and agent itself are rejected (403); owner Alice succeeds.
	autonomy_path := fmt.tprintf("/v1/agents/%s/channels/%s/autonomy", helper.actor.id, support_ch.id)
	st, _, ok = test_http_call(p, "PUT", autonomy_path, bob_tok, `{"autonomy":"suggest"}`)
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call(p, "PUT", autonomy_path, helper.token, `{"autonomy":"suggest"}`)
	testing.expect(t, ok && st == 403)

	st, body, ok = test_http_call(p, "PUT", autonomy_path, boot.token, `{"autonomy":"suggest"}`)
	testing.expect(t, ok && st == 200)
	auto_resp: Channel_Autonomy_Response
	testing.expect(t, json.unmarshal(transmute([]byte)body, &auto_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, auto_resp.override, "suggest")
	testing.expect_value(t, auto_resp.profile_autonomy, "on_request")
	testing.expect_value(t, auto_resp.effective_autonomy, "suggest")

	// Effective autonomy in #general is still on_request; in #support it is suggest.
	st, body, ok = test_http_call(
		p,
		"GET",
		fmt.tprintf("/v1/agents/me/channels/%s/autonomy", boot.channel.id),
		helper.token,
		"",
	)
	testing.expect(t, ok && st == 200)
	gen_auto: Channel_Autonomy_Response
	testing.expect(t, json.unmarshal(transmute([]byte)body, &gen_auto, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, gen_auto.effective_autonomy, "on_request")

	// Agent still cannot suggest in #general (effective on_request).
	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/suggestions",
		helper.token,
		fmt.tprintf(`{{"channel_id":"%s","summary":"Offer","proposed_action":"Act"}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 403)

	// Seed two threads in #support.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", support_ch.id),
		boot.token,
		`{"body":"Customer asks how to export invoices."}`,
	)
	testing.expect(t, ok && st == 201)
	thread1: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &thread1, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", support_ch.id),
		boot.token,
		`{"body":"Another question about billing cycle."}`,
	)
	testing.expect(t, ok && st == 201)
	thread2: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &thread2, allocator = context.temp_allocator) == nil)

	// 5. In #support (suggest mode): agent cannot post proactive direct message (403), CAN create suggestion (201).
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", support_ch.id),
		helper.token,
		`{"body":"Direct unsolicited in suggest mode","proactive":true}`,
	)
	testing.expect(t, ok && st == 403)

	st, body, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/suggestions",
		helper.token,
		fmt.tprintf(
			`{{"channel_id":"%s","thread_root_id":"%s","summary":"Draft an invoice export guide reply","proposed_action":"Reply in thread with steps to export invoices as CSV from Billing Settings."}}`,
			support_ch.id,
			thread1.id,
		),
	)
	testing.expect(t, ok && st == 201)
	sug1: protocol.Agent_Suggestion
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sug1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, sug1.state, "pending")
	testing.expect_value(t, sug1.thread_root_id, thread1.id)
	testing.expect(t, sug1.expires_at == sug1.created_at + 24 * 60 * 60)

	// GET /v1/channels/:id/suggestions returns pending suggestion.
	List_Resp :: struct {
		suggestions: []protocol.Agent_Suggestion `json:"suggestions"`,
	}
	st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/channels/%s/suggestions", support_ch.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	list_r: List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &list_r, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(list_r.suggestions), 1)
	testing.expect_value(t, list_r.suggestions[0].id, sug1.id)

	// 6. Only humans can resolve suggestions -> agent gets 403.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/suggestions/%s/accept", sug1.id), helper.token, "{}")
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/suggestions/%s/dismiss", sug1.id), helper.token, "{}")
	testing.expect(t, ok && st == 403)

	// 7. Human accepts suggestion -> enqueues `suggestion_accepted` trigger with proposed_action as context.
	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/suggestions/%s/accept", sug1.id), boot.token, "{}")
	testing.expect(t, ok && st == 200)
	acc_resp: Suggestion_Accept_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &acc_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, acc_resp.suggestion.state, "accepted")
	testing.expect_value(t, acc_resp.suggestion.resolved_by, boot.actor.id)
	acc_tr, has_tr := acc_resp.trigger.?
	testing.expect(t, has_tr, "accept must enqueue suggestion_accepted trigger")
	testing.expect_value(t, acc_tr.kind, "suggestion_accepted")
	testing.expect_value(t, acc_tr.suggestion_id, sug1.id)
	testing.expect_value(t, acc_tr.prompt, sug1.proposed_action)
	testing.expect_value(t, acc_tr.thread_root_id, thread1.id)

	// Double accept / dismiss -> 409 Conflict.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/suggestions/%s/accept", sug1.id), boot.token, "{}")
	testing.expect(t, ok && st == 409)
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/suggestions/%s/dismiss", sug1.id), boot.token, "{}")
	testing.expect(t, ok && st == 409)

	// Agent claims the `suggestion_accepted` trigger via GET /v1/agents/me/triggers.
	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", helper.token, "")
	testing.expect(t, ok && st == 200)
	deliv: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &deliv, allocator = context.temp_allocator) == nil)
	claimed_tr, has_claimed := deliv.trigger.?
	claimed_ctx, has_ctx := deliv.ctx.?
	testing.expect(t, has_claimed && has_ctx)
	testing.expect_value(t, claimed_tr.kind, "suggestion_accepted")
	testing.expect_value(t, claimed_ctx.prompt, sug1.proposed_action)
	testing.expect_value(t, claimed_ctx.suggestion_id, sug1.id)
	testing.expect_value(t, claimed_ctx.effective_autonomy, "suggest")

	// 8. Dismissing a suggestion in thread2 suppresses further suggestions in thread2,
	//    while thread1 can still receive new suggestions.
	st, body, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/suggestions",
		helper.token,
		fmt.tprintf(
			`{{"channel_id":"%s","thread_root_id":"%s","summary":"Explain billing cycle","proposed_action":"Post billing cycle docs"}}`,
			support_ch.id,
			thread2.id,
		),
	)
	testing.expect(t, ok && st == 201)
	sug2: protocol.Agent_Suggestion
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sug2, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/suggestions/%s/dismiss", sug2.id), bob_tok, "{}")
	testing.expect(t, ok && st == 200)
	dismissed: protocol.Agent_Suggestion
	testing.expect(t, json.unmarshal(transmute([]byte)body, &dismissed, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, dismissed.state, "dismissed")
	testing.expect_value(t, dismissed.resolved_by, bob.id)

	// Another suggestion in thread2 by @helper is suppressed -> 409 Conflict!
	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/suggestions",
		helper.token,
		fmt.tprintf(
			`{{"channel_id":"%s","thread_root_id":"%s","summary":"Try again","proposed_action":"Retry"}}`,
			support_ch.id,
			thread2.id,
		),
	)
	testing.expect(t, ok && st == 409)

	// Suggestion in thread1 is NOT suppressed -> 201!
	st, body, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/suggestions",
		helper.token,
		fmt.tprintf(
			`{{"channel_id":"%s","thread_root_id":"%s","summary":"Follow up on invoices","proposed_action":"Add tax info"}}`,
			support_ch.id,
			thread1.id,
		),
	)
	testing.expect(t, ok && st == 201)
	sug3: protocol.Agent_Suggestion
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sug3, allocator = context.temp_allocator) == nil)

	// 9. 24h expiry: advancing time past created_at + 24h expires sug3.
	expired_count := server_expire_stale_suggestions(srv, sug3.created_at + 24 * 60 * 60 + 1)
	testing.expect_value(t, expired_count, 1)

	st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/channels/%s/suggestions", support_ch.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	list_after: List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &list_after, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(list_after.suggestions), 0)

	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/suggestions/%s/accept", sug3.id), boot.token, "{}")
	testing.expect(t, ok && st == 409)

	// 10. DELETE autonomy override reverts #support back to profile default ("on_request").
	st, body, ok = test_http_call(p, "DELETE", autonomy_path, boot.token, "")
	testing.expect(t, ok && st == 200)
	cleared: Channel_Autonomy_Response
	testing.expect(t, json.unmarshal(transmute([]byte)body, &cleared, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, cleared.override, "")
	testing.expect_value(t, cleared.effective_autonomy, "on_request")

	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/suggestions",
		helper.token,
		fmt.tprintf(`{{"channel_id":"%s","summary":"Now blocked","proposed_action":"Act"}}`, support_ch.id),
	)
	testing.expect(t, ok && st == 403)
}

@(test)
test_suggestions_private_channel_ws_broadcast_isolation :: proc(t: ^testing.T) {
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
		`{"slug":"sug-priv","workspace_name":"Private Sug","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	outsider, outsider_tok := drafts_add_human(&srv.store, boot.workspace.id, "mallory", "Mallory")
	_ = outsider

	// Private channel #secret (Alice + @scout only; Mallory is NOT a member).
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"kind":"private","name":"secret","topic":"Confidential"}`,
	)
	testing.expect(t, ok && st == 201)
	priv_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_ch, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"scout","display_name":"Scout","autonomy":"suggest"}`,
	)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", priv_ch.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
	)
	testing.expect(t, ok && st == 200)

	alice_ws := drafts_dial_ws(t, p, boot.token)
	defer net.close(alice_ws)
	mallory_ws := drafts_dial_ws(t, p, outsider_tok)
	defer net.close(mallory_ws)

	// Create suggestion in #secret.
	st, body, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/suggestions",
		scout.token,
		fmt.tprintf(`{{"channel_id":"%s","summary":"Secret summary","proposed_action":"Secret action"}}`, priv_ch.id),
	)
	testing.expect(t, ok && st == 201)
	sug: protocol.Agent_Suggestion
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sug, allocator = context.temp_allocator) == nil)

	// Alice receives agent.suggestion over WS.
	alice_evt := drafts_read_next_ws_event(t, alice_ws)
	testing.expect_value(t, alice_evt.type, "agent.suggestion")
	testing.expect_value(t, alice_evt.channel_id, priv_ch.id)

	// Mallory cannot list or resolve suggestions in #secret.
	st, _, ok = test_http_call(p, "GET", fmt.tprintf("/v1/channels/%s/suggestions", priv_ch.id), outsider_tok, "")
	testing.expect(t, ok && st == 404)
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/suggestions/%s/accept", sug.id), outsider_tok, "{}")
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/suggestions/%s/dismiss", sug.id), outsider_tok, "{}")
	testing.expect(t, ok && st == 403)

	// Alice dismisses suggestion -> Alice gets agent.suggestion_resolved.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/suggestions/%s/dismiss", sug.id), boot.token, "{}")
	testing.expect(t, ok && st == 200)
	alice_res_evt := drafts_read_next_ws_event(t, alice_ws)
	testing.expect_value(t, alice_res_evt.type, "agent.suggestion_resolved")

	// Sentinel public message to verify Mallory NEVER received either private suggestion event.
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"Public sentinel"}`,
	)
	testing.expect(t, ok && st == 201)
	mallory_evt := drafts_read_next_ws_event(t, mallory_ws)
	testing.expect_value(t, mallory_evt.type, "message.created")
	testing.expect(t, strings.contains(mallory_evt.payload_json, "Public sentinel"))
}

@(test)
test_proactive_channel_activity_debounce_noise_budget_hops_and_dm_boundary :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host                    = "127.0.0.1",
				port                    = 0,
				proactive_noise_budget  = 3,
				proactive_debounce_secs = 15,
				trigger_max_hops        = 2,
			},
		),
		"",
	)
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	st, body, ok := test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"pro-feed","workspace_name":"Pro Feed","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)
	bob, _ := drafts_add_human(&srv.store, boot.workspace.id, "bob", "Bob")

	// Create second channel #ops and a human-only DM between Alice and Bob.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"kind":"public","name":"ops","topic":"Ops"}`,
	)
	testing.expect(t, ok && st == 201)
	ops_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ops_ch, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/dms", boot.workspace.id),
		boot.token,
		fmt.tprintf(`{{"participant_actor_ids":["%s"]}}`, bob.id),
	)
	testing.expect(t, ok && (st == 200 || st == 201))
	dm_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &dm_ch, allocator = context.temp_allocator) == nil)

	// Spawn 3 agents:
	//  - @watcher (act)
	//  - @quiet (on_request)
	//  - @budgeted (suggest, daily_turn_budget = 1)
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"watcher","display_name":"Watcher","autonomy":"act","send_mode":"direct"}`,
	)
	testing.expect(t, ok && st == 201)
	watcher: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &watcher, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"quiet","display_name":"Quiet","autonomy":"on_request"}`,
	)
	testing.expect(t, ok && st == 201)
	quiet: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &quiet, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"budgeted","display_name":"Budgeted","autonomy":"suggest","daily_turn_budget":1}`,
	)
	testing.expect(t, ok && st == 201)
	budgeted: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &budgeted, allocator = context.temp_allocator) == nil)

	// Add all three to #general, and @watcher to #ops. None are in the Alice-Bob DM.
	for aid in ([]string{watcher.actor.id, quiet.actor.id, budgeted.actor.id}) {
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, aid),
		)
		testing.expect(t, ok && st == 200)
	}
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", ops_ch.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, watcher.actor.id),
	)
	testing.expect(t, ok && st == 200)

	// 1. Human posts 2 messages in #general + 1 message in Alice-Bob DM, and @watcher posts its own message.
	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, `{"body":"First customer issue"}`)
	testing.expect(t, ok && st == 201)
	m1: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &m1, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"body":"More detail on issue","thread_root_id":"%s"}}`, m1.id),
	)
	testing.expect(t, ok && st == 201)
	m2: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &m2, allocator = context.temp_allocator) == nil)

	// DM between Alice and Bob (no agent in it).
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", dm_ch.id), boot.token, `{"body":"Private DM chat"}`)
	testing.expect(t, ok && st == 201)

	// @watcher's own message must NEVER trigger @watcher.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", ops_ch.id), watcher.token, `{"body":"Self post in ops"}`)
	testing.expect(t, ok && st == 201)

	// Before debounce period elapses, nothing is flushed yet!
	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", watcher.token, "")
	testing.expect(t, ok && st == 200)
	empty_d: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &empty_d, allocator = context.temp_allocator) == nil)
	_, has_early := empty_d.trigger.?
	testing.expect(t, !has_early, "channel_activity must be debounced until quiet period elapses")

	// Flush after debounce window (now + 20s).
	flushed := server_flush_proactive_activity(srv, m2.created_at + 20)
	testing.expect_value(t, flushed, 2) // @watcher and @budgeted in #general; NOT @quiet, NOT DM, NOT @watcher's own post in #ops!

	// @quiet (on_request) receives ZERO triggers.
	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", quiet.token, "")
	testing.expect(t, ok && st == 200)
	quiet_d: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &quiet_d, allocator = context.temp_allocator) == nil)
	_, has_quiet := quiet_d.trigger.?
	testing.expect(t, !has_quiet, "on_request agent must never receive channel_activity")

	// @watcher receives ONE debounced channel_activity trigger containing BOTH m1 and m2!
	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", watcher.token, "")
	testing.expect(t, ok && st == 200)
	watch_d: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &watch_d, allocator = context.temp_allocator) == nil)
	wtr, has_wtr := watch_d.trigger.?
	wctx, has_wctx := watch_d.ctx.?
	testing.expect(t, has_wtr && has_wctx)
	testing.expect_value(t, wtr.kind, "channel_activity")
	testing.expect_value(t, wtr.channel_id, boot.channel.id)
	testing.expect_value(t, wtr.thread_root_id, m1.id)
	testing.expect_value(t, len(wtr.message_ids), 2)
	testing.expect_value(t, wtr.message_ids[0], m1.id)
	testing.expect_value(t, wtr.message_ids[1], m2.id)
	testing.expect_value(t, wctx.effective_autonomy, "act")
	testing.expect_value(t, len(wctx.messages), 2)

	// 2. Noise budget (max 3 per agent per channel per day):
	//    While @watcher holds the claimed `channel_activity` trigger in #general:
	//    1) message post (automatically counted as proactive because only claimed trigger is channel_activity) -> 201
	//    2) suggestion -> 201
	//    3) proactive draft -> 201
	//    4) 4th proactive action -> 429 Too Many Requests!
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		watcher.token,
		fmt.tprintf(`{{"body":"Proactive reply 1","thread_root_id":"%s"}}`, m1.id),
	)
	testing.expect(t, ok && st == 201)

	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/suggestions",
		watcher.token,
		fmt.tprintf(`{{"channel_id":"%s","summary":"Proactive sug 2","proposed_action":"Do 2"}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 201)

	st, body, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/drafts",
		watcher.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Proactive draft 3","proactive":true}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 201)
	{
		// Approving a proactive draft yields a message marked proactive.
		pdraft: protocol.Agent_Draft
		testing.expect(t, json.unmarshal(transmute([]byte)body, &pdraft, allocator = context.temp_allocator) == nil)
		sst, sbody, sok := test_http_call(p, "POST", fmt.tprintf("/v1/drafts/%s/send", pdraft.id), boot.token, `{}`)
		testing.expectf(t, sok && sst == 200, "send proactive draft: %d %s", sst, sbody)
		sres: Draft_Send_Result
		testing.expect(t, json.unmarshal(transmute([]byte)sbody, &sres, allocator = context.temp_allocator) == nil)
		testing.expect(t, sres.message.proactive, "message from an approved proactive draft must carry proactive=true")
	}

	// 4th proactive action in #general is blocked by noise budget -> 429!
	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/suggestions",
		watcher.token,
		fmt.tprintf(`{{"channel_id":"%s","summary":"Proactive sug 4","proposed_action":"Blocked"}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 429)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		watcher.token,
		`{"body":"Proactive post 4","proactive":true}`,
	)
	testing.expect(t, ok && st == 429)

	// Separate channel (#ops) has its own independent noise budget -> 201!
	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/suggestions",
		watcher.token,
		fmt.tprintf(`{{"channel_id":"%s","summary":"Ops suggestion 1","proposed_action":"Check ops"}}`, ops_ch.id),
	)
	testing.expect(t, ok && st == 201)

	// Ack channel_activity trigger, then Alice @mentions @watcher in #general -> solicited reply succeeds despite full noise budget!
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/agents/me/triggers/%s/ack", wtr.id), watcher.token, `{"result":"done"}`)
	testing.expect(t, ok && st == 200)

	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, `{"body":"@watcher please reply now"}`)
	testing.expect(t, ok && st == 201)
	mention_m: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &mention_m, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", watcher.token, "")
	testing.expect(t, ok && st == 200)
	mention_d: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &mention_d, allocator = context.temp_allocator) == nil)
	mtr, has_mtr := mention_d.trigger.?
	testing.expect(t, has_mtr && mtr.kind == "mention")

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		watcher.token,
		fmt.tprintf(`{{"body":"Solicited reply","thread_root_id":"%s"}}`, mention_m.id),
	)
	testing.expect(t, ok && st == 201)

	// 3. Daily turn budget enforced on channel_activity triggers:
	//    @budgeted has daily_turn_budget=1 and already used 1 trigger above, so a second batch is dropped!
	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", budgeted.token, "")
	testing.expect(t, ok && st == 200)
	bd1: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &bd1, allocator = context.temp_allocator) == nil)
	btr1, has_b1 := bd1.trigger.?
	testing.expect(t, has_b1 && btr1.kind == "channel_activity")
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/agents/me/triggers/%s/ack", btr1.id), budgeted.token, `{"result":"done"}`)
	testing.expect(t, ok && st == 200)

	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, `{"body":"Another message after budget used"}`)
	testing.expect(t, ok && st == 201)
	m3: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &m3, allocator = context.temp_allocator) == nil)
	_ = server_flush_proactive_activity(srv, m3.created_at + 20)

	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", budgeted.token, "")
	testing.expect(t, ok && st == 200)
	bd2: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &bd2, allocator = context.temp_allocator) == nil)
	_, has_b2 := bd2.trigger.?
	testing.expect(t, !has_b2, "daily_turn_budget must drop over-budget channel_activity triggers")

	// 4. Hop limit stops agent-to-agent proactive chains (`trigger_max_hops = 2`).
	//    Spawn @bot1 and @bot2 with autonomy="act" in #ops.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"bot1","display_name":"Bot 1","autonomy":"act","send_mode":"direct"}`,
	)
	testing.expect(t, ok && st == 201)
	bot1: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &bot1, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"bot2","display_name":"Bot 2","autonomy":"act","send_mode":"direct"}`,
	)
	testing.expect(t, ok && st == 201)
	bot2: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &bot2, allocator = context.temp_allocator) == nil)

	for aid in ([]string{bot1.actor.id, bot2.actor.id}) {
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", ops_ch.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, aid),
		)
		testing.expect(t, ok && st == 200)
	}

	// Human starts a thread in #ops (hop 0).
	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", ops_ch.id), boot.token, `{"body":"Start hop chain"}`)
	testing.expect(t, ok && st == 201)
	hop_root: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &hop_root, allocator = context.temp_allocator) == nil)
	_ = server_flush_proactive_activity(srv, hop_root.created_at + 20)

	// bot1 claims hop 0 channel_activity and replies in thread -> hop 1 for bot2.
	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", bot1.token, "")
	testing.expect(t, ok && st == 200)
	h0: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &h0, allocator = context.temp_allocator) == nil)
	h0_tr, h0_ok := h0.trigger.?
	testing.expect(t, h0_ok && h0_tr.hop_count == 0)

	// Drain bot2's hop 0 trigger first so we only observe hop 1 next.
	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", bot2.token, "")
	testing.expect(t, ok && st == 200)
	h0_b2: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &h0_b2, allocator = context.temp_allocator) == nil)
	if tr_b2, ok_b2 := h0_b2.trigger.?; ok_b2 {
		_, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/agents/me/triggers/%s/ack", tr_b2.id), bot2.token, `{"result":"done"}`)
	}

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", ops_ch.id),
		bot1.token,
		fmt.tprintf(`{{"body":"Bot1 hop 1","thread_root_id":"%s"}}`, hop_root.id),
	)
	testing.expect(t, ok && st == 201)
	hm1: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &hm1, allocator = context.temp_allocator) == nil)
	_, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/agents/me/triggers/%s/ack", h0_tr.id), bot1.token, `{"result":"done"}`)
	_ = server_flush_proactive_activity(srv, hm1.created_at + 20)

	// bot2 claims hop 1 and replies -> hop 2 for bot1.
	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", bot2.token, "")
	testing.expect(t, ok && st == 200)
	h1: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &h1, allocator = context.temp_allocator) == nil)
	h1_tr, h1_ok := h1.trigger.?
	testing.expect(t, h1_ok && h1_tr.hop_count == 1)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", ops_ch.id),
		bot2.token,
		fmt.tprintf(`{{"body":"Bot2 hop 2","thread_root_id":"%s"}}`, hop_root.id),
	)
	testing.expect(t, ok && st == 201)
	hm2: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &hm2, allocator = context.temp_allocator) == nil)
	_, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/agents/me/triggers/%s/ack", h1_tr.id), bot2.token, `{"result":"done"}`)
	_ = server_flush_proactive_activity(srv, hm2.created_at + 20)

	// bot1 claims hop 2 (<= max_hops=2) and replies -> hop 3 (> max_hops=2) -> STOPPED!
	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", bot1.token, "")
	testing.expect(t, ok && st == 200)
	h2: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &h2, allocator = context.temp_allocator) == nil)
	h2_tr, h2_ok := h2.trigger.?
	testing.expect(t, h2_ok && h2_tr.hop_count == 2)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", ops_ch.id),
		bot1.token,
		fmt.tprintf(`{{"body":"Bot1 hop 3","thread_root_id":"%s"}}`, hop_root.id),
	)
	testing.expect(t, ok && st == 201)
	hm3: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &hm3, allocator = context.temp_allocator) == nil)
	_ = server_flush_proactive_activity(srv, hm3.created_at + 20)

	// bot2 must NOT receive a hop 3 trigger!
	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", bot2.token, "")
	testing.expect(t, ok && st == 200)
	h3: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &h3, allocator = context.temp_allocator) == nil)
	_, has_h3 := h3.trigger.?
	testing.expect(t, !has_h3, "proactive agent-to-agent chain must stop after trigger_max_hops")
}

@(test)
test_suggestions_and_channel_autonomy_postgres_persistence :: proc(t: ^testing.T) {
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
	scout: Agent_Result
	t1: protocol.Message
	t2: protocol.Message
	pending_sug: protocol.Agent_Suggestion
	accepted_sug: protocol.Agent_Suggestion
	proactive_msg_id: string

	// Phase 1: Boot server #1 against Postgres and persist autonomy override, suggestions,
	// dismissal suppression, proactive noise post, suggestion_accepted trigger, and channel_activity trigger.
	{
		srv1 := new(Server)
		defer free(srv1)
		testing.expect_value(
			t,
			server_init(
				srv1,
				Config{
					host                    = "127.0.0.1",
					port                    = 0,
					database_url            = db_url,
					proactive_noise_budget  = 4,
					proactive_debounce_secs = 10,
				},
			),
			"",
		)
		server_start_async(srv1)
		defer server_stop(srv1)
		p := srv1.bound_port

		st, body, ok := test_http_call(
			p,
			"POST",
			"/v1/auth/bootstrap",
			"",
			`{"slug":"sug-pg","workspace_name":"Sug PG","handle":"alice","display_name":"Alice"}`,
		)
		testing.expect(t, ok && st == 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
			boot.token,
			`{"handle":"scout","display_name":"Scout","autonomy":"on_request","send_mode":"direct"}`,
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

		// Set per-channel autonomy override to "act" on #general.
		st, _, ok = test_http_call(
			p,
			"PUT",
			fmt.tprintf("/v1/agents/%s/channels/%s/autonomy", scout.actor.id, boot.channel.id),
			boot.token,
			`{"autonomy":"act"}`,
		)
		testing.expect(t, ok && st == 200)

		st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, `{"body":"Thread one"}`)
		testing.expect(t, ok && st == 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &t1, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, `{"body":"Thread two"}`)
		testing.expect(t, ok && st == 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &t2, allocator = context.temp_allocator) == nil)

		// Flush channel_activity trigger (persists message_ids in Postgres).
		flushed := server_flush_proactive_activity(srv1, t2.created_at + 15)
		testing.expect_value(t, flushed, 1)

		// Create 3 suggestions + 1 proactive post = 4 (fills noise budget of 4).
		// Suggestion 1: stays pending.
		st, body, ok = test_http_call(
			p,
			"POST",
			"/v1/agents/me/suggestions",
			scout.token,
			fmt.tprintf(`{{"channel_id":"%s","thread_root_id":"%s","summary":"Pending offer","proposed_action":"Pending action"}}`, boot.channel.id, t1.id),
		)
		testing.expect(t, ok && st == 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &pending_sug, allocator = context.temp_allocator) == nil)

		// Suggestion 2: accepted (persists suggestion_accepted trigger).
		st, body, ok = test_http_call(
			p,
			"POST",
			"/v1/agents/me/suggestions",
			scout.token,
			fmt.tprintf(`{{"channel_id":"%s","thread_root_id":"%s","summary":"Accepted offer","proposed_action":"Execute accepted task"}}`, boot.channel.id, t1.id),
		)
		testing.expect(t, ok && st == 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &accepted_sug, allocator = context.temp_allocator) == nil)
		st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/suggestions/%s/accept", accepted_sug.id), boot.token, "{}")
		testing.expect(t, ok && st == 200)

		// Suggestion 3: dismissed on t2 (persists thread dismissal suppression).
		st, body, ok = test_http_call(
			p,
			"POST",
			"/v1/agents/me/suggestions",
			scout.token,
			fmt.tprintf(`{{"channel_id":"%s","thread_root_id":"%s","summary":"Dismissed offer","proposed_action":"Dismissed action"}}`, boot.channel.id, t2.id),
		)
		testing.expect(t, ok && st == 201)
		d_sug: protocol.Agent_Suggestion
		testing.expect(t, json.unmarshal(transmute([]byte)body, &d_sug, allocator = context.temp_allocator) == nil)
		st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/suggestions/%s/dismiss", d_sug.id), boot.token, "{}")
		testing.expect(t, ok && st == 200)

		// 4th noise item: proactive message post.
		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
			scout.token,
			`{"body":"Proactive post 4","proactive":true}`,
		)
		testing.expect(t, ok && st == 201)
		pro_msg: protocol.Message
		testing.expect(t, json.unmarshal(transmute([]byte)body, &pro_msg, allocator = context.temp_allocator) == nil)
		testing.expect(t, pro_msg.proactive, "proactive post must carry proactive=true")
		proactive_msg_id = pro_msg.id
	}

	// Phase 2: Boot server #2 against Postgres and verify full hydration.
	{
		srv2 := new(Server)
		defer free(srv2)
		testing.expect_value(
			t,
			server_init(
				srv2,
				Config{
					host                    = "127.0.0.1",
					port                    = 0,
					database_url            = db_url,
					proactive_noise_budget  = 4,
					proactive_debounce_secs = 10,
				},
			),
			"",
		)
		server_start_async(srv2)
		defer server_stop(srv2)
		p := srv2.bound_port

		// 0. Proactive flag survived restart.
		{
			Msgs :: struct {
				messages: []protocol.Message `json:"messages"`,
			}
			st0, body0, ok0 := test_http_call(p, "GET", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, "")
			testing.expect(t, ok0 && st0 == 200)
			ms: Msgs
			testing.expect(t, json.unmarshal(transmute([]byte)body0, &ms, allocator = context.temp_allocator) == nil)
			found := false
			for m in ms.messages {
				if m.id == proactive_msg_id {
					found = true
					testing.expect(t, m.proactive, "hydrated proactive message must keep proactive=true")
				} else if m.author_id == boot.actor.id {
					testing.expect(t, !m.proactive, "human messages are never proactive")
				}
			}
			testing.expect(t, found, "proactive message should be listed after restart")
		}

		// 1. Per-channel autonomy override survived restart.
		st, body, ok := test_http_call(
			p,
			"GET",
			fmt.tprintf("/v1/agents/%s/channels/%s/autonomy", scout.actor.id, boot.channel.id),
			boot.token,
			"",
		)
		testing.expect(t, ok && st == 200)
		auto_r: Channel_Autonomy_Response
		testing.expect(t, json.unmarshal(transmute([]byte)body, &auto_r, allocator = context.temp_allocator) == nil)
		testing.expect_value(t, auto_r.override, "act")
		testing.expect_value(t, auto_r.effective_autonomy, "act")

		// 2. Pending suggestion survived restart.
		List_Resp :: struct {
			suggestions: []protocol.Agent_Suggestion `json:"suggestions"`,
		}
		st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/channels/%s/suggestions", boot.channel.id), boot.token, "")
		testing.expect(t, ok && st == 200)
		lr: List_Resp
		testing.expect(t, json.unmarshal(transmute([]byte)body, &lr, allocator = context.temp_allocator) == nil)
		testing.expect_value(t, len(lr.suggestions), 1)
		testing.expect_value(t, lr.suggestions[0].id, pending_sug.id)

		// 3. Dismissed thread suppression survived restart (409).
		st, _, ok = test_http_call(
			p,
			"POST",
			"/v1/agents/me/suggestions",
			scout.token,
			fmt.tprintf(`{{"channel_id":"%s","thread_root_id":"%s","summary":"Retry t2","proposed_action":"Retry"}}`, boot.channel.id, t2.id),
		)
		testing.expect(t, ok && st == 409)

		// 4. Noise budget count (3 suggestions + 1 proactive post = 4) survived restart (429 on 5th).
		st, _, ok = test_http_call(
			p,
			"POST",
			"/v1/agents/me/suggestions",
			scout.token,
			fmt.tprintf(`{{"channel_id":"%s","thread_root_id":"%s","summary":"Over budget","proposed_action":"Act"}}`, boot.channel.id, t1.id),
		)
		testing.expect(t, ok && st == 429)

		// 5. Both triggers (`channel_activity` with `message_ids` and `suggestion_accepted` with `suggestion_id`) survived restart!
		st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", scout.token, "")
		testing.expect(t, ok && st == 200)
		d1: protocol.Agent_Trigger_Delivery
		testing.expect(t, json.unmarshal(transmute([]byte)body, &d1, allocator = context.temp_allocator) == nil)
		tr1, ok1 := d1.trigger.?
		testing.expect(t, ok1)

		st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", scout.token, "")
		testing.expect(t, ok && st == 200)
		d2: protocol.Agent_Trigger_Delivery
		testing.expect(t, json.unmarshal(transmute([]byte)body, &d2, allocator = context.temp_allocator) == nil)
		tr2, ok2 := d2.trigger.?
		testing.expect(t, ok2)

		saw_activity := false
		saw_accepted := false
		for tr in ([]protocol.Agent_Trigger{tr1, tr2}) {
			if tr.kind == "channel_activity" && len(tr.message_ids) == 2 {
				saw_activity = true
			}
			if tr.kind == "suggestion_accepted" && tr.suggestion_id == accepted_sug.id && tr.prompt == "Execute accepted task" {
				saw_accepted = true
			}
		}
		testing.expect(t, saw_activity, "hydrated channel_activity trigger must preserve message_ids")
		testing.expect(t, saw_accepted, "hydrated suggestion_accepted trigger must preserve suggestion_id and prompt")
	}

	_ = time.Second
}

@(test)
test_autonomy_private_channel_isolation_and_owner_revoked_accept :: proc(t: ^testing.T) {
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
		`{"slug":"priv-auto","workspace_name":"Priv Auto","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	bob, bob_tok := drafts_add_human(&srv.store, boot.workspace.id, "bob", "Bob")
	_, eve_tok := drafts_add_human(&srv.store, boot.workspace.id, "eve", "Eve")

	// Alice creates private channel #secret (only Alice is member initially).
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"kind":"private","name":"secret","topic":"Top secret"}`,
	)
	testing.expect(t, ok && st == 201)
	priv_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_ch, allocator = context.temp_allocator) == nil)

	// Bob spawns @bob_bot (owned by Bob).
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		bob_tok,
		`{"handle":"bob_bot","display_name":"Bob Bot","autonomy":"suggest"}`,
	)
	testing.expect(t, ok && st == 201)
	bob_bot: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &bob_bot, allocator = context.temp_allocator) == nil)

	// Alice adds @bob_bot to #secret and #general, and sets overrides on both.
	for cid in ([]string{boot.channel.id, priv_ch.id}) {
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", cid),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, bob_bot.actor.id),
		)
		testing.expect(t, ok && st == 200)
	}
	st, _, ok = test_http_call(
		p,
		"PUT",
		fmt.tprintf("/v1/agents/%s/channels/%s/autonomy", bob_bot.actor.id, boot.channel.id),
		boot.token,
		`{"autonomy":"suggest"}`,
	)
	testing.expect(t, ok && st == 200)
	st, _, ok = test_http_call(
		p,
		"PUT",
		fmt.tprintf("/v1/agents/%s/channels/%s/autonomy", bob_bot.actor.id, priv_ch.id),
		boot.token,
		`{"autonomy":"act"}`,
	)
	testing.expect(t, ok && st == 200)

	// Bob owns @bob_bot but is NOT a member of #secret: GET/PUT/DELETE on #secret must return 404!
	priv_auto_path := fmt.tprintf("/v1/agents/%s/channels/%s/autonomy", bob_bot.actor.id, priv_ch.id)
	st, _, ok = test_http_call(p, "GET", priv_auto_path, bob_tok, "")
	testing.expect_value(t, st, 404)
	st, _, ok = test_http_call(p, "PUT", priv_auto_path, bob_tok, `{"autonomy":"on_request"}`)
	testing.expect_value(t, st, 404)
	st, _, ok = test_http_call(p, "DELETE", priv_auto_path, bob_tok, "")
	testing.expect_value(t, st, 404)

	// Eve (non-member, non-owner) also gets 404 on GET #secret.
	st, _, ok = test_http_call(p, "GET", priv_auto_path, eve_tok, "")
	testing.expect_value(t, st, 404)

	// LIST overrides for Bob & Eve must filter out #secret and only return #general!
	Auto_List_Resp :: struct {
		agent_actor_id:   string                            `json:"agent_actor_id"`,
		profile_autonomy: string                            `json:"profile_autonomy"`,
		overrides:        []protocol.Agent_Channel_Autonomy `json:"overrides"`,
	}
	for tok in ([]string{bob_tok, eve_tok}) {
		st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/agents/%s/autonomy", bob_bot.actor.id), tok, "")
		testing.expect(t, ok && st == 200)
		lr: Auto_List_Resp
		testing.expect(t, json.unmarshal(transmute([]byte)body, &lr, allocator = context.temp_allocator) == nil)
		testing.expect_value(t, len(lr.overrides), 1)
		if len(lr.overrides) == 1 {
			testing.expect_value(t, lr.overrides[0].channel_id, boot.channel.id)
		}
	}

	// Alice (member of #secret) sees both overrides on LIST and succeeds on GET #secret.
	st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/agents/%s/autonomy", bob_bot.actor.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	alice_lr: Auto_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &alice_lr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(alice_lr.overrides), 2)

	// Owner-revoked agent rejects suggestion accept cleanly (409) without stranding suggestion as accepted.
	st, body, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/suggestions",
		bob_bot.token,
		fmt.tprintf(`{{"channel_id":"%s","summary":"Offer help","proposed_action":"Do work"}}`, priv_ch.id),
	)
	testing.expect(t, ok && st == 201)
	sug: protocol.Agent_Suggestion
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sug, allocator = context.temp_allocator) == nil)

	// Revoke Bob (owner of @bob_bot).
	{
		sync.mutex_lock(&srv.store.mu)
		b_actor := srv.store.actors[bob.id]
		b_actor.status = "revoked"
		srv.store.actors[bob.id] = b_actor
		sync.mutex_unlock(&srv.store.mu)
	}

	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/suggestions/%s/accept", sug.id), boot.token, "{}")
	testing.expect_value(t, st, 409)

	// Suggestion must remain pending (not stranded as accepted with no trigger).
	List_Sug_Resp :: struct {
		suggestions: []protocol.Agent_Suggestion `json:"suggestions"`,
	}
	st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/channels/%s/suggestions", priv_ch.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	lsr: List_Sug_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &lsr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(lsr.suggestions), 1)
	if len(lsr.suggestions) == 1 {
		testing.expect_value(t, lsr.suggestions[0].state, "pending")
	}
}

@(test)
test_channel_activity_claim_drops_deleted_downgraded_and_debounce_caps :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host                    = "127.0.0.1",
				port                    = 0,
				proactive_noise_budget  = 10,
				proactive_debounce_secs = 15,
			},
		),
		"",
	)
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	st, body, ok := test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"act-claim","workspace_name":"Act Claim","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	// Create helper channels: #ch_del, #ch_down, #ch_arch, #ch_busy.
	make_ch :: proc(t: ^testing.T, port: int, ws_id, tok, name: string) -> protocol.Channel {
		s, b, o := test_http_call(
			port,
			"POST",
			fmt.tprintf("/v1/workspaces/%s/channels", ws_id),
			tok,
			fmt.tprintf(`{{"kind":"public","name":"%s","topic":"%s"}}`, name, name),
		)
		testing.expect(t, o && s == 201)
		ch: protocol.Channel
		testing.expect(t, json.unmarshal(transmute([]byte)b, &ch, allocator = context.temp_allocator) == nil)
		return ch
	}
	ch_del := make_ch(t, p, boot.workspace.id, boot.token, "ch-del")
	ch_down := make_ch(t, p, boot.workspace.id, boot.token, "ch-down")
	ch_arch := make_ch(t, p, boot.workspace.id, boot.token, "ch-arch")
	ch_busy := make_ch(t, p, boot.workspace.id, boot.token, "ch-busy")

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"watcher","display_name":"Watcher","autonomy":"act","send_mode":"direct"}`,
	)
	testing.expect(t, ok && st == 201)
	watcher: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &watcher, allocator = context.temp_allocator) == nil)

	for cid in ([]string{ch_del.id, ch_down.id, ch_arch.id, ch_busy.id}) {
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", cid),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, watcher.actor.id),
		)
		testing.expect(t, ok && st == 200)
	}

	// 1. Soft-deleted message filtering & dropping on claim:
	//    Post m1 and m2, flush, soft-delete m1 -> claim delivers ONLY m2.
	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", ch_del.id), boot.token, `{"body":"Delete me"}`)
	testing.expect(t, ok && st == 201)
	m1: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &m1, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", ch_del.id), boot.token, `{"body":"Keep me"}`)
	testing.expect(t, ok && st == 201)
	m2: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &m2, allocator = context.temp_allocator) == nil)

	testing.expect_value(t, server_flush_proactive_activity(srv, m2.created_at + 20), 1)
	st, _, ok = test_http_call(p, "DELETE", fmt.tprintf("/v1/messages/%s", m1.id), boot.token, "")
	testing.expect(t, ok && st == 200)

	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", watcher.token, "")
	testing.expect(t, ok && st == 200)
	d1: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &d1, allocator = context.temp_allocator) == nil)
	tr1, ok1 := d1.trigger.?
	ctx1, cok1 := d1.ctx.?
	testing.expect(t, ok1 && cok1)
	testing.expect_value(t, len(ctx1.message_ids), 1)
	testing.expect_value(t, len(ctx1.messages), 1)
	if len(ctx1.message_ids) == 1 {
		testing.expect_value(t, ctx1.message_ids[0], m2.id)
		testing.expect_value(t, ctx1.messages[0].id, m2.id)
	}
	_, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/agents/me/triggers/%s/ack", tr1.id), watcher.token, `{"result":"done"}`)

	// All messages in batch soft-deleted after flush -> trigger is dropped on claim!
	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", ch_del.id), boot.token, `{"body":"Will be deleted"}`)
	testing.expect(t, ok && st == 201)
	m3: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &m3, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, server_flush_proactive_activity(srv, m3.created_at + 20), 1)
	st, _, ok = test_http_call(p, "DELETE", fmt.tprintf("/v1/messages/%s", m3.id), boot.token, "")
	testing.expect(t, ok && st == 200)

	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", watcher.token, "")
	testing.expect(t, ok && st == 200)
	d_empty: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &d_empty, allocator = context.temp_allocator) == nil)
	_, has_del_tr := d_empty.trigger.?
	testing.expect(t, !has_del_tr, "all-deleted channel_activity trigger must be dropped on claim")

	// 2. Autonomy downgraded to on_request after flush -> pending channel_activity trigger dropped on claim!
	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", ch_down.id), boot.token, `{"body":"Before downgrade"}`)
	testing.expect(t, ok && st == 201)
	m4: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &m4, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, server_flush_proactive_activity(srv, m4.created_at + 20), 1)

	st, _, ok = test_http_call(
		p,
		"PUT",
		fmt.tprintf("/v1/agents/%s/channels/%s/autonomy", watcher.actor.id, ch_down.id),
		boot.token,
		`{"autonomy":"on_request"}`,
	)
	testing.expect(t, ok && st == 200)

	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", watcher.token, "")
	testing.expect(t, ok && st == 200)
	d_down: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &d_down, allocator = context.temp_allocator) == nil)
	_, has_down_tr := d_down.trigger.?
	testing.expect(t, !has_down_tr, "downgraded on_request channel_activity trigger must be dropped on claim")

	// 3. Archived channel after flush -> pending channel_activity trigger dropped on claim!
	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", ch_arch.id), boot.token, `{"body":"Before archive"}`)
	testing.expect(t, ok && st == 201)
	m5: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &m5, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, server_flush_proactive_activity(srv, m5.created_at + 20), 1)

	{
		sync.mutex_lock(&srv.store.mu)
		c := srv.store.channels[ch_arch.id]
		c.archived_at = m5.created_at + 25
		srv.store.channels[ch_arch.id] = c
		sync.mutex_unlock(&srv.store.mu)
	}

	st, body, ok = test_http_call(p, "GET", "/v1/agents/me/triggers?wait=0", watcher.token, "")
	testing.expect(t, ok && st == 200)
	d_arch: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &d_arch, allocator = context.temp_allocator) == nil)
	_, has_arch_tr := d_arch.trigger.?
	testing.expect(t, !has_arch_tr, "archived channel_activity trigger must be dropped on claim")

	// 4. Debounce max-wait cap: continuous messages every 10s (< 15s debounce) cannot push flush_at past first_msg_at + 60s.
	{
		sync.mutex_lock(&srv.store.mu)
		ag := srv.store.actors[watcher.actor.id]
		ch := srv.store.channels[ch_busy.id]
		base_ts := i64(1_770_000_000)
		for i := 0; i < 7; i += 1 {
			ts := base_ts + i64(i * 10) // 0, 10, 20, 30, 40, 50, 60
			msg := protocol.Message{
				id           = fmt.aprintf("msg_cap_%d", i),
				seq          = i64(9000 + i),
				workspace_id = strings.clone(ch.workspace_id),
				channel_id   = strings.clone(ch.id),
				author_id    = strings.clone(boot.actor.id),
				body         = strings.clone("steady chatter"),
				created_at   = ts,
			}
			srv.store.messages[msg.id] = msg
			record_proactive_channel_activity_locked(&srv.store, ag, ch, msg, msg.seq, 0)
		}
		key := agent_channel_key(ag.id, ch.id)
		batch, exists := srv.store.proactive_batches[key]
		testing.expect(t, exists)
		testing.expect_value(t, batch.first_msg_at, base_ts)
		testing.expect_value(t, batch.flush_at, base_ts + 60)

		// Flushing at base_ts + 60 emits the batch even though the last message arrived at base_ts + 60!
		emitted := flush_due_proactive_batches_locked(&srv.store, ag.id, base_ts + 60, ch.id, context.temp_allocator)
		testing.expect_value(t, len(emitted), 1)
		if len(emitted) == 1 {
			testing.expect_value(t, len(emitted[0].message_ids), 7)
		}

		// 5. Batch message cap (MAX_PROACTIVE_BATCH_MESSAGES = 50): 50th message flushes immediately.
		for i := 0; i < MAX_PROACTIVE_BATCH_MESSAGES; i += 1 {
			msg := protocol.Message{
				id           = fmt.aprintf("msg_burst_%d", i),
				seq          = i64(9500 + i),
				workspace_id = strings.clone(ch.workspace_id),
				channel_id   = strings.clone(ch.id),
				author_id    = strings.clone(boot.actor.id),
				body         = strings.clone("burst"),
				created_at   = base_ts + 100,
			}
			srv.store.messages[msg.id] = msg
			record_proactive_channel_activity_locked(&srv.store, ag, ch, msg, msg.seq, 0)
		}
		_, still_batched := srv.store.proactive_batches[key]
		testing.expect(t, !still_batched, "batch reaching MAX_PROACTIVE_BATCH_MESSAGES must flush immediately")
		sync.mutex_unlock(&srv.store.mu)
	}
}
