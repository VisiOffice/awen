#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:unicode/utf8"

import "awen:pq"
import "awen:protocol"

@(private = "file")
sync_test_dial_ws :: proc(t: ^testing.T, port: int, token: string) -> net.TCP_Socket {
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

@(private = "file")
sync_test_poll_trigger :: proc(t: ^testing.T, port: int, agent_token: string) -> (delivery: protocol.Agent_Trigger_Delivery, st: int) {
	body: string
	ok: bool
	st, body, ok = test_http_call(port, "GET", "/v1/agents/me/triggers?wait=0", agent_token, "")
	testing.expect(t, ok, "poll trigger http call should succeed")
	if st == 200 {
		testing.expect(t, json.unmarshal(transmute([]byte)body, &delivery, allocator = context.temp_allocator) == nil)
	}
	return delivery, st
}

@(test)
test_sync_agent_name_matching :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	scout := protocol.Actor{handle = "scout", display_name = "Scout Bot"}
	don := protocol.Actor{handle = "don", display_name = "Don"}

	// Positive cases: handle, display name, punctuation, case-insensitivity, multiple occurrences.
	testing.expect(t, transcript_addresses_agent("Scout, what was our Q3 churn?", scout))
	testing.expect(t, transcript_addresses_agent("hey scout can you look that up?", scout))
	testing.expect(t, transcript_addresses_agent("HEY SCOUT!", scout))
	testing.expect(t, transcript_addresses_agent("Can @scout pull the numbers?", scout))
	testing.expect(t, transcript_addresses_agent("Ask Scout Bot to check Q3 churn.", scout))
	testing.expect(t, transcript_addresses_agent("Ask   scout   bot please", scout))
	testing.expect(t, transcript_addresses_agent("The scoutmaster asked scout to check.", scout))
	testing.expect(t, transcript_addresses_agent("hey 'scout' check this", scout))

	// Negative cases: partial words, underscore prefixes, possessives, contractions, empty.
	testing.expect(t, !transcript_addresses_agent("The scoutmaster led the hike.", scout))
	testing.expect(t, !transcript_addresses_agent("Check my_scout metrics.", scout))
	testing.expect(t, !transcript_addresses_agent("We are rescouting the market.", scout))
	testing.expect(t, !transcript_addresses_agent("I liked scout's summary yesterday.", scout))
	testing.expect(t, !transcript_addresses_agent("We don't have Q3 numbers yet.", don))
	testing.expect(t, !transcript_addresses_agent("", scout))
	testing.expect(t, !transcript_addresses_agent("Let's review the roadmap.", scout))
}

@(test)
test_sync_mention_trigger_rules_folding_dedupe_and_guardrails :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_sync_mention_test_secret_123456"
	lk_secret := "awen_sync_mention_lk_secret_32bytes!"

	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host               = "127.0.0.1",
				port               = 0,
				runtime_secret     = secret,
				livekit_url        = "ws://127.0.0.1:7880",
				livekit_api_key    = "awen_dev_key",
				livekit_api_secret = lk_secret,
			},
		),
		"",
	)
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	// Bootstrap workspace + Alice.
	st, body, ok := test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"sync-mention-ws","workspace_name":"Sync Mention WS","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	// Spawn 3 agents:
	// - scout (enabled member)
	// - outsider (enabled non-member)
	// - paused_bot (paused member)
	// - budgeted (enabled member with daily_turn_budget = 1)
	spawn := proc(t: ^testing.T, p: int, ws_id, tok, payload: string) -> Agent_Result {
		st, body, ok := test_http_call(p, "POST", fmt.tprintf("/v1/workspaces/%s/agents", ws_id), tok, payload)
		testing.expect(t, ok && st == 201)
		res: Agent_Result
		testing.expect(t, json.unmarshal(transmute([]byte)body, &res, allocator = context.temp_allocator) == nil)
		return res
	}
	scout := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"scout","display_name":"Scout"}`)
	outsider := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"outsider","display_name":"Outsider"}`)
	paused_bot := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"pausedbot","display_name":"Paused Bot","enabled":false}`)
	budgeted := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"budgeted","display_name":"Budgeted","daily_turn_budget":1}`)

	// Add scout, paused_bot, and budgeted to #general (NOT outsider).
	for aid in ([]string{scout.actor.id, paused_bot.actor.id, budgeted.actor.id}) {
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, aid),
		)
		testing.expect(t, ok && st == 200)
	}

	// Start a Sync in #general.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
		boot.token,
		`{"title":"Q3 Review"}`,
	)
	testing.expect(t, ok && st == 201)
	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}
	jr: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)
	jam_id := jr.jam.id

	// 1. Interim segment mentioning Scout, Outsider, Paused Bot -> NEVER triggers!
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Scout, Outsider, Paused Bot, check churn","start_ms":100,"end_ms":900,"is_final":false}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 200)
	d, dst := sync_test_poll_trigger(t, p, scout.token)
	testing.expect_value(t, dst, 200)
	_, has_tr := d.trigger.?
	testing.expect(t, !has_tr, "interim segment must never create a sync_mention trigger")

	// 2. Final background segment + non-matching partial word ("scoutmaster") -> no trigger.
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Our scoutmaster reviewed Q3 pipeline numbers.","start_ms":1000,"end_ms":2500,"is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 201)
	d, dst = sync_test_poll_trigger(t, p, scout.token)
	testing.expect_value(t, dst, 200)
	_, has_tr = d.trigger.?
	testing.expect(t, !has_tr, "partial word 'scoutmaster' must not trigger scout")

	// 3. Final segment addressing Scout, Outsider (non-member), and Paused Bot (paused).
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Scout, what was our Q3 churn? Outsider and Paused Bot ignore.","start_ms":3000,"end_ms":4500,"is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 201)

	// 4. Immediate follow-up final segment from the SAME speaker within fold window (before Scout claims):
	//    must fold into Scout's pending trigger rather than creating a second trigger!
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Specifically break it down by enterprise tier.","start_ms":4600,"end_ms":5500,"is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 201)

	// Non-member outsider gets nothing; paused_bot gets nothing.
	d_out, _ := sync_test_poll_trigger(t, p, outsider.token)
	_, has_out := d_out.trigger.?
	testing.expect(t, !has_out, "non-member agent must never receive sync_mention")

	d_paused, _ := sync_test_poll_trigger(t, p, paused_bot.token)
	_, has_paused := d_paused.trigger.?
	testing.expect(t, !has_paused, "paused agent must never receive sync_mention")

	// Scout claims the single sync_mention trigger with folded follow-up & hydrated Sync context!
	d_scout, s_st := sync_test_poll_trigger(t, p, scout.token)
	testing.expect_value(t, s_st, 200)
	tr_scout, has_scout := d_scout.trigger.?
	testing.expect(t, has_scout, "enabled member Scout must receive sync_mention trigger")
	testing.expect_value(t, tr_scout.kind, "sync_mention")
	testing.expect_value(t, tr_scout.jam_id, jam_id)
	testing.expect(t, tr_scout.transcript_id != "", "transcript_id must be set")
	testing.expect(t, strings.contains(tr_scout.prompt, "what was our Q3 churn?"), "prompt must include matching segment")
	testing.expect(t, strings.contains(tr_scout.prompt, "enterprise tier"), "prompt must include folded follow-up segment")

	ctx_scout, has_ctx := d_scout.ctx.?
	testing.expect(t, has_ctx, "sync_mention must include hydrated context")
	testing.expect_value(t, ctx_scout.jam_id, jam_id)
	j_ctx, has_jctx := ctx_scout.jam.?
	testing.expect(t, has_jctx && j_ctx.id == jam_id)
	seg_ctx, has_seg := ctx_scout.transcript_segment.?
	testing.expect(t, has_seg && strings.contains(seg_ctx.text, "Q3 churn"))
	testing.expect(t, len(ctx_scout.recent_transcripts) >= 3, "recent_transcripts should include background + matching + follow-up segments")
	auth_ctx, has_auth := ctx_scout.author.?
	testing.expect(t, has_auth && auth_ctx.id == boot.actor.id, "author should be populated from speaker_actor_id")

	// Ack Scout's trigger, then immediately address Scout again within the 15s dedupe window -> NO second trigger.
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/agents/me/triggers/%s/ack", tr_scout.id),
		scout.token,
		`{"result":"done"}`,
	)
	testing.expect(t, ok && st == 200)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Scout, are you still there?","start_ms":6000,"end_ms":7000,"is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 201)

	d_dup, _ := sync_test_poll_trigger(t, p, scout.token)
	_, has_dup := d_dup.trigger.?
	testing.expect(t, !has_dup, "second sync_mention within 15s dedupe window must be suppressed")

	// 5. Simulate dedupe window expiry by backdating window + trigger timestamps by 20s -> next mention triggers!
	{
		sync.mutex_lock(&srv.store.mu)
		wk := sync_agent_jam_key(scout.actor.id, jam_id)
		if win, wok := srv.store.sync_mention_windows[wk]; wok {
			win.created_at -= 20
			win.last_segment_at -= 20
			srv.store.sync_mention_windows[wk] = win
		}
		if existing, eok := srv.store.agent_triggers[tr_scout.id]; eok {
			existing.created_at -= 20
			srv.store.agent_triggers[tr_scout.id] = existing
		}
		sync.mutex_unlock(&srv.store.mu)
	}

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Scout, now check Q4 forecast.","start_ms":26000,"end_ms":27500,"is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 201)

	d_after, _ := sync_test_poll_trigger(t, p, scout.token)
	tr_after, has_after := d_after.trigger.?
	testing.expect(t, has_after && tr_after.kind == "sync_mention", "sync_mention after dedupe window must succeed")
	testing.expect(t, tr_after.id != tr_scout.id)

	// 6. Daily turn budget enforcement: budgeted agent (budget=1) gets first sync_mention, second is dropped.
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Budgeted, first question.","start_ms":28000,"end_ms":29000,"is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 201)

	d_b1, _ := sync_test_poll_trigger(t, p, budgeted.token)
	tr_b1, has_b1 := d_b1.trigger.?
	testing.expect(t, has_b1 && tr_b1.kind == "sync_mention")

	// Backdate dedupe window for budgeted so dedupe doesn't mask budget check.
	{
		sync.mutex_lock(&srv.store.mu)
		wk := sync_agent_jam_key(budgeted.actor.id, jam_id)
		if win, wok := srv.store.sync_mention_windows[wk]; wok {
			win.created_at -= 20
			win.last_segment_at -= 20
			srv.store.sync_mention_windows[wk] = win
		}
		if existing, eok := srv.store.agent_triggers[tr_b1.id]; eok {
			existing.created_at -= 20
			srv.store.agent_triggers[tr_b1.id] = existing
		}
		sync.mutex_unlock(&srv.store.mu)
	}

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Budgeted, second question over budget.","start_ms":49000,"end_ms":50000,"is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 201)

	d_b2, _ := sync_test_poll_trigger(t, p, budgeted.token)
	_, has_b2 := d_b2.trigger.?
	testing.expect(t, !has_b2, "over-budget sync_mention must be dropped and not delivered")
}

@(test)
test_typed_mention_during_active_sync_includes_context :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_typed_mention_sync_secret_12345"
	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host               = "127.0.0.1",
				port               = 0,
				runtime_secret     = secret,
				livekit_url        = "ws://127.0.0.1:7880",
				livekit_api_key    = "awen_dev_key",
				livekit_api_secret = "awen_typed_mention_lk_secret_32bytes",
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
		`{"slug":"sync-typed-ws","workspace_name":"Sync Typed WS","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"scout","display_name":"Scout"}`,
	)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
	)
	testing.expect(t, ok && st == 200)

	// Start Sync and post a final transcript segment (not mentioning Scout).
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
		boot.token,
		`{"title":"Incident Triage"}`,
	)
	testing.expect(t, ok && st == 201)
	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}
	jr: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Latency spiked on eu-west-1 at 14:05 UTC.","start_ms":1000,"end_ms":3000,"is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 201)

	// Now Alice types @scout in the channel while the Sync is active.
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"@scout can you check the deploy log for eu-west-1?"}`,
	)
	testing.expect(t, ok && st == 201)

	d, dst := sync_test_poll_trigger(t, p, scout.token)
	testing.expect_value(t, dst, 200)
	tr, has_tr := d.trigger.?
	testing.expect(t, has_tr)
	testing.expect_value(t, tr.kind, "mention")
	testing.expect_value(t, tr.jam_id, jr.jam.id)

	ctx, has_ctx := d.ctx.?
	testing.expect(t, has_ctx)
	testing.expect_value(t, ctx.jam_id, jr.jam.id)
	j_ctx, has_jctx := ctx.jam.?
	testing.expect(t, has_jctx && j_ctx.title == "Incident Triage")
	testing.expect_value(t, len(ctx.recent_transcripts), 1)
	testing.expect(t, strings.contains(ctx.recent_transcripts[0].text, "eu-west-1"))
}

@(test)
test_sync_ended_triggers_autonomy_empty_and_noise_budget :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_sync_ended_test_secret_123456"
	lk_secret := "awen_sync_ended_lk_secret_32bytes!!"

	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host               = "127.0.0.1",
				port               = 0,
				runtime_secret     = secret,
				livekit_url        = "ws://127.0.0.1:7880",
				livekit_api_key    = "awen_dev_key",
				livekit_api_secret = lk_secret,
			},
		),
		"",
	)
	srv.store.proactive_noise_budget = 1
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	st, body, ok := test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"sync-ended-ws","workspace_name":"Sync Ended WS","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	spawn := proc(t: ^testing.T, p: int, ws_id, tok, payload: string) -> Agent_Result {
		st, body, ok := test_http_call(p, "POST", fmt.tprintf("/v1/workspaces/%s/agents", ws_id), tok, payload)
		testing.expect(t, ok && st == 201)
		res: Agent_Result
		testing.expect(t, json.unmarshal(transmute([]byte)body, &res, allocator = context.temp_allocator) == nil)
		return res
	}

	ag_onreq := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"onreq","display_name":"OnReq","autonomy":"on_request"}`)
	ag_suggest := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"sugbot","display_name":"SugBot","autonomy":"on_request"}`)
	ag_act := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"actbot","display_name":"ActBot","autonomy":"act","send_mode":"direct"}`)
	ag_nonmem := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"nonmem","display_name":"NonMem","autonomy":"act"}`)
	ag_paused := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"pausedact","display_name":"PausedAct","autonomy":"act","enabled":false}`)

	for aid in ([]string{ag_onreq.actor.id, ag_suggest.actor.id, ag_act.actor.id, ag_paused.actor.id}) {
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, aid),
		)
		testing.expect(t, ok && st == 200)
	}

	// Set per-channel override on ag_suggest to "suggest" (verifies effective channel autonomy is used!).
	st, _, ok = test_http_call(
		p,
		"PUT",
		fmt.tprintf("/v1/agents/%s/channels/%s/autonomy", ag_suggest.actor.id, boot.channel.id),
		boot.token,
		`{"autonomy":"suggest"}`,
	)
	testing.expect(t, ok && st == 200)

	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}

	// 1. Sync with NO final transcript -> ending it must enqueue ZERO sync_ended triggers.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
		boot.token,
		`{"title":"Empty Sync"}`,
	)
	testing.expect(t, ok && st == 201)
	jr_empty: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr_empty, allocator = context.temp_allocator) == nil)

	// Post only an interim transcript (not persisted).
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr_empty.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"testing mic","start_ms":100,"end_ms":500,"is_final":false}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 200)

	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/jams/%s/end", jr_empty.jam.id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)

	d_empty, _ := sync_test_poll_trigger(t, p, ag_act.token)
	_, has_empty := d_empty.trigger.?
	testing.expect(t, !has_empty, "Sync with no final transcript must not enqueue sync_ended")

	// 2. Sync WITH final transcript -> ending it enqueues sync_ended ONLY for enabled member suggest/act agents.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
		boot.token,
		`{"title":"Weekly Planning"}`,
	)
	testing.expect(t, ok && st == 201)
	jr: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Decision: ship v2 on Friday. Action item: Alice to publish release notes.","start_ms":1000,"end_ms":4000,"is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 201)

	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/jams/%s/end", jr.jam.id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)

	// Calling /end a second time must NOT enqueue duplicate triggers.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/jams/%s/end", jr.jam.id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)

	// on_request, non-member, and paused agents receive NOTHING.
	for tok in ([]string{ag_onreq.token, ag_nonmem.token, ag_paused.token}) {
		d_no, _ := sync_test_poll_trigger(t, p, tok)
		_, has_no := d_no.trigger.?
		testing.expect(t, !has_no, "ineligible agent must not receive sync_ended")
	}

	// ag_suggest receives sync_ended: direct message is blocked (403), draft succeeds (201) and consumes noise budget (second draft -> 429).
	d_sug, _ := sync_test_poll_trigger(t, p, ag_suggest.token)
	tr_sug, has_sug := d_sug.trigger.?
	testing.expect(t, has_sug && tr_sug.kind == "sync_ended")
	testing.expect_value(t, tr_sug.jam_id, jr.jam.id)
	testing.expect(t, strings.contains(tr_sug.prompt, fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id)))
	ctx_sug, has_ctx_sug := d_sug.ctx.?
	testing.expect(t, has_ctx_sug && ctx_sug.effective_autonomy == "suggest" && len(ctx_sug.recent_transcripts) == 1)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		ag_suggest.token,
		`{"body":"Unsolicited direct summary"}`,
	)
	testing.expect(t, ok && st == 403, "suggest-mode agent must not post direct summary without draft approval")

	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/drafts",
		ag_suggest.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Summary draft: ship v2 Friday"}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 201, "suggest-mode agent must be able to create summary draft on sync_ended")

	// Noise budget is 1: a second proactive draft in the same channel hits 429!
	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/drafts",
		ag_suggest.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Second summary draft over budget"}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 429, "sync_ended summary must count against daily noise budget")

	// ag_act receives sync_ended: direct message succeeds (201) and consumes noise budget (second message -> 429).
	d_act, _ := sync_test_poll_trigger(t, p, ag_act.token)
	tr_act, has_act := d_act.trigger.?
	testing.expect(t, has_act && tr_act.kind == "sync_ended")
	testing.expect_value(t, tr_act.jam_id, jr.jam.id)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		ag_act.token,
		`{"body":"Sync summary: ship v2 Friday; Alice to publish release notes."}`,
	)
	testing.expect(t, ok && st == 201)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		ag_act.token,
		`{"body":"Extra unsolicited post over noise budget"}`,
	)
	testing.expect(t, ok && st == 429, "act-mode sync_ended summary must count against daily noise budget")

	// Confirm no duplicate sync_ended trigger was enqueued from the second /end call.
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/agents/me/triggers/%s/ack", tr_act.id),
		ag_act.token,
		`{"result":"done"}`,
	)
	testing.expect(t, ok && st == 200)
	d_act2, _ := sync_test_poll_trigger(t, p, ag_act.token)
	_, has_act2 := d_act2.trigger.?
	testing.expect(t, !has_act2, "duplicate /end must not create a second sync_ended trigger")
}

@(test)
test_sync_listening_agent_ids_presence :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_sync_listening_secret_1234567"
	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host               = "127.0.0.1",
				port               = 0,
				runtime_secret     = secret,
				livekit_url        = "ws://127.0.0.1:7880",
				livekit_api_key    = "awen_dev_key",
				livekit_api_secret = "awen_listening_lk_secret_32bytes!",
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
		`{"slug":"sync-listen-ws","workspace_name":"Sync Listen WS","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	spawn := proc(t: ^testing.T, p: int, ws_id, tok, payload: string) -> Agent_Result {
		st, body, ok := test_http_call(p, "POST", fmt.tprintf("/v1/workspaces/%s/agents", ws_id), tok, payload)
		testing.expect(t, ok && st == 201)
		res: Agent_Result
		testing.expect(t, json.unmarshal(transmute([]byte)body, &res, allocator = context.temp_allocator) == nil)
		return res
	}

	ag1 := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"scout","display_name":"Scout"}`)
	ag2 := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"helper","display_name":"Helper"}`)
	ag_paused := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"paused","display_name":"Paused","enabled":false}`)
	ag_outsider := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"outsider","display_name":"Outsider"}`)

	for aid in ([]string{ag1.actor.id, ag2.actor.id, ag_paused.actor.id}) {
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, aid),
		)
		testing.expect(t, ok && st == 200)
	}

	// Open WebSocket as Alice to verify jam.transcribing frame carries listening_agent_ids.
	ws := sync_test_dial_ws(t, p, boot.token)
	defer net.close(ws)

	// Start Sync: transcribing is false -> listening_agent_ids must be empty.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
		boot.token,
		`{"title":"Design Sync"}`,
	)
	testing.expect(t, ok && st == 201)
	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}
	jr: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(jr.jam.listening_agent_ids), 0)

	// Drain jam.started WS frame.
	f_start, fok := protocol.read_ws_frame(ws, context.temp_allocator)
	testing.expect(t, fok && strings.contains(string(f_start.payload), `"jam.started"`))

	// Enable transcription -> listening_agent_ids must contain ag1 and ag2 (NOT paused or outsider).
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/runtime/jams/%s/transcribing", jr.jam.id),
		secret,
		`{"transcribing":true}`,
	)
	testing.expect(t, ok && st == 200)
	j_tr: protocol.Jam
	testing.expect(t, json.unmarshal(transmute([]byte)body, &j_tr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(j_tr.listening_agent_ids), 2)
	for id in j_tr.listening_agent_ids {
		testing.expect(t, id == ag1.actor.id || id == ag2.actor.id)
		testing.expect(t, id != ag_paused.actor.id && id != ag_outsider.actor.id)
	}

	// Verify WS jam.transcribing frame carries listening_agent_ids.
	f_tr, ftok := protocol.read_ws_frame(ws, context.temp_allocator)
	testing.expect(t, ftok)
	testing.expect(t, strings.contains(string(f_tr.payload), `"jam.transcribing"`))
	testing.expect(t, strings.contains(string(f_tr.payload), ag1.actor.id))
	testing.expect(t, strings.contains(string(f_tr.payload), ag2.actor.id))
	testing.expect(t, !strings.contains(string(f_tr.payload), ag_paused.actor.id))
	testing.expect(t, !strings.contains(string(f_tr.payload), ag_outsider.actor.id))

	// GET /v1/channels/:id/jams also returns listening_agent_ids.
	st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/channels/%s/jams", boot.channel.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	Active_Resp :: struct {
		active: bool         `json:"active"`,
		jam:    protocol.Jam `json:"jam"`,
	}
	ar: Active_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ar, allocator = context.temp_allocator) == nil)
	testing.expect(t, ar.active)
	testing.expect_value(t, len(ar.jam.listening_agent_ids), 2)

	// Pause ag2 -> listening_agent_ids immediately drops to [ag1].
	st, _, ok = test_http_call(
		p,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", ag2.actor.id),
		boot.token,
		`{"enabled":false}`,
	)
	testing.expect(t, ok && st == 200)

	st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/channels/%s/jams", boot.channel.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	ar2: Active_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ar2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(ar2.jam.listening_agent_ids), 1)
	testing.expect_value(t, ar2.jam.listening_agent_ids[0], ag1.actor.id)

	// End Sync -> listening_agent_ids cleared.
	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/jams/%s/end", jr.jam.id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)
	j_end: protocol.Jam
	testing.expect(t, json.unmarshal(transmute([]byte)body, &j_end, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(j_end.listening_agent_ids), 0)
}

@(test)
test_sync_agent_triggers_postgres_persistence :: proc(t: ^testing.T) {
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

	secret := "rt_sync_pg_persistence_secret_1234"
	scout_token := ""
	jam_id := ""

	// Phase 1: Create sync_mention (with folded follow-up) and sync_ended triggers, then shut down before claiming.
	{
		srv1 := new(Server)
		defer free(srv1)
		testing.expect_value(
			t,
			server_init(
				srv1,
				Config{
					host               = "127.0.0.1",
					port               = 0,
					database_url       = db_url,
					runtime_secret     = secret,
					livekit_url        = "ws://127.0.0.1:7880",
					livekit_api_key    = "awen_dev_key",
					livekit_api_secret = "awen_pg_sync_lk_secret_32_bytes!!",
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
			`{"slug":"pg-sync-ws","workspace_name":"PG Sync WS","handle":"alice","display_name":"Alice"}`,
		)
		testing.expect(t, ok && st == 201)
		boot: Bootstrap_Result
		testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
			boot.token,
			`{"handle":"scout","display_name":"Scout","autonomy":"act","send_mode":"direct"}`,
		)
		testing.expect(t, ok && st == 201)
		scout: Agent_Result
		testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)
		scout_token = strings.clone(scout.token)

		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
		)
		testing.expect(t, ok && st == 200)

		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
			boot.token,
			`{"title":"PG Persistence Sync"}`,
		)
		testing.expect(t, ok && st == 201)
		Jam_Resp :: struct {
			jam: protocol.Jam `json:"jam"`,
		}
		jr: Jam_Resp
		testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)
		jam_id = strings.clone(jr.jam.id)

		// Spoken address + folded follow-up.
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
			secret,
			fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Scout, what was Q3 churn?","start_ms":1000,"end_ms":2000,"is_final":true}}`, boot.actor.id),
		)
		testing.expect(t, ok && st == 201)
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
			secret,
			fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Include SMB and enterprise.","start_ms":2100,"end_ms":3000,"is_final":true}}`, boot.actor.id),
		)
		testing.expect(t, ok && st == 201)

		// End Sync -> also persists sync_ended trigger.
		st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/jams/%s/end", jam_id), boot.token, `{}`)
		testing.expect(t, ok && st == 200)
	}

	// Phase 2: Fresh Server #2 hydrates from Postgres -> both sync_mention (with folded prompt) and sync_ended claim cleanly!
	{
		srv2 := new(Server)
		defer free(srv2)
		testing.expect_value(
			t,
			server_init(
				srv2,
				Config{
					host               = "127.0.0.1",
					port               = 0,
					database_url       = db_url,
					runtime_secret     = secret,
					livekit_url        = "ws://127.0.0.1:7880",
					livekit_api_key    = "awen_dev_key",
					livekit_api_secret = "awen_pg_sync_lk_secret_32_bytes!!",
				},
			),
			"",
		)
		server_start_async(srv2)
		defer server_stop(srv2)
		p := srv2.bound_port

		d1, st1 := sync_test_poll_trigger(t, p, scout_token)
		testing.expect_value(t, st1, 200)
		tr1, ok1 := d1.trigger.?
		testing.expect(t, ok1)
		testing.expect_value(t, tr1.kind, "sync_mention")
		testing.expect_value(t, tr1.jam_id, jam_id)
		testing.expect(t, tr1.transcript_id != "")
		testing.expect(t, strings.contains(tr1.prompt, "Include SMB and enterprise."), "folded follow-up must persist in Postgres")
		ctx1, has_ctx1 := d1.ctx.?
		testing.expect(t, has_ctx1 && ctx1.jam_id == jam_id && len(ctx1.recent_transcripts) == 2)

		d2, st2 := sync_test_poll_trigger(t, p, scout_token)
		testing.expect_value(t, st2, 200)
		tr2, ok2 := d2.trigger.?
		testing.expect(t, ok2)
		testing.expect_value(t, tr2.kind, "sync_ended")
		testing.expect_value(t, tr2.jam_id, jam_id)
		ctx2, has_ctx2 := d2.ctx.?
		testing.expect(t, has_ctx2 && ctx2.jam_id == jam_id && len(ctx2.recent_transcripts) == 2)
	}
}

@(test)
test_sync_empty_speaker_self_trigger_and_hop_limit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host               = "127.0.0.1",
				port               = 0,
				livekit_url        = "ws://127.0.0.1:7880",
				livekit_api_key    = "awen_dev_key",
				livekit_api_secret = "awen_hop_limit_lk_secret_32bytes!",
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
		`{"slug":"sync-hop-ws","workspace_name":"Sync Hop WS","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	spawn := proc(t: ^testing.T, p: int, ws_id, tok, payload: string) -> Agent_Result {
		st, body, ok := test_http_call(p, "POST", fmt.tprintf("/v1/workspaces/%s/agents", ws_id), tok, payload)
		testing.expect(t, ok && st == 201)
		res: Agent_Result
		testing.expect(t, json.unmarshal(transmute([]byte)body, &res, allocator = context.temp_allocator) == nil)
		return res
	}
	alpha := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"alpha","display_name":"Alpha"}`)
	beta := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"beta","display_name":"Beta"}`)

	for aid in ([]string{alpha.actor.id, beta.actor.id}) {
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, aid),
		)
		testing.expect(t, ok && st == 200)
	}

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
		boot.token,
		`{"title":"Hop Limit Sync"}`,
	)
	testing.expect(t, ok && st == 201)
	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}
	jr: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)
	jam_id := jr.jam.id

	// 1. Agent Alpha posts a transcript with EMPTY speaker_actor_id mentioning its own name ->
	//    speaker_actor_id defaults to alpha.actor.id and Alpha MUST NOT self-trigger!
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		alpha.token,
		`{"text":"Alpha, please answer yourself","start_ms":100,"end_ms":500,"is_final":true}`,
	)
	testing.expect(t, ok && st == 201)
	tr_self: protocol.Jam_Transcript
	testing.expect(t, json.unmarshal(transmute([]byte)body, &tr_self, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, tr_self.speaker_actor_id, alpha.actor.id)

	d_self, _ := sync_test_poll_trigger(t, p, alpha.token)
	_, has_self := d_self.trigger.?
	testing.expect(t, !has_self, "agent posting transcript with empty speaker_actor_id must not self-trigger")

	// 2. Agent-to-agent ping-pong with empty speaker_actor_id MUST enforce DEFAULT_TRIGGER_MAX_HOPS (3).
	// Disable dedupe window so hop limit (not dedupe) is tested cleanly.
	{
		sync.mutex_lock(&srv.store.mu)
		srv.store.sync_mention_dedupe_secs = 0
		sync.mutex_unlock(&srv.store.mu)
	}
	// Note: effective_sync_mention_dedupe_secs_locked treats 0 as default, so backdate between hops instead.
	backdate_all := proc(srv: ^Server) {
		sync.mutex_lock(&srv.store.mu)
		for k, &win in srv.store.sync_mention_windows {
			win.created_at -= 60
			win.last_segment_at -= 60
			_ = k
		}
		for tid, &tr in srv.store.agent_triggers {
			tr.created_at -= 60
			_ = tid
		}
		sync.mutex_unlock(&srv.store.mu)
	}

	// Hop 1: Alpha -> Beta (hop_count = 1 <= 3) -> enqueued.
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		alpha.token,
		`{"text":"Beta, hop 1","is_final":true}`,
	)
	testing.expect(t, ok && st == 201)
	d1, _ := sync_test_poll_trigger(t, p, beta.token)
	tr1, ok1 := d1.trigger.?
	testing.expect(t, ok1 && tr1.hop_count == 1)
	backdate_all(srv)

	// Hop 2: Beta -> Alpha (hop_count = 2 <= 3) -> enqueued.
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		beta.token,
		`{"text":"Alpha, hop 2","is_final":true}`,
	)
	testing.expect(t, ok && st == 201)
	d2, _ := sync_test_poll_trigger(t, p, alpha.token)
	tr2, ok2 := d2.trigger.?
	testing.expect(t, ok2 && tr2.hop_count == 2)
	backdate_all(srv)

	// Hop 3: Alpha -> Beta (hop_count = 3 <= 3) -> enqueued.
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		alpha.token,
		`{"text":"Beta, hop 3","is_final":true}`,
	)
	testing.expect(t, ok && st == 201)
	d3, _ := sync_test_poll_trigger(t, p, beta.token)
	tr3, ok3 := d3.trigger.?
	testing.expect(t, ok3 && tr3.hop_count == 3)
	backdate_all(srv)

	// Hop 4: Beta -> Alpha (hop_count = 4 > DEFAULT_TRIGGER_MAX_HOPS) -> BLOCKED!
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		beta.token,
		`{"text":"Alpha, hop 4 should be dropped","is_final":true}`,
	)
	testing.expect(t, ok && st == 201)
	d4, _ := sync_test_poll_trigger(t, p, alpha.token)
	_, ok4 := d4.trigger.?
	testing.expect(t, !ok4, "4th agent-to-agent transcript hop must be blocked by DEFAULT_TRIGGER_MAX_HOPS")
}

@(test)
test_sync_non_member_agent_blocked_from_public_transcripts_and_active_jam :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_sync_non_member_secret_123456"
	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host               = "127.0.0.1",
				port               = 0,
				runtime_secret     = secret,
				livekit_url        = "ws://127.0.0.1:7880",
				livekit_api_key    = "awen_dev_key",
				livekit_api_secret = "awen_nonmem_lk_secret_32_bytes!!",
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
		`{"slug":"sync-nonmem-ws","workspace_name":"Sync NonMem WS","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	spawn := proc(t: ^testing.T, p: int, ws_id, tok, payload: string) -> Agent_Result {
		st, body, ok := test_http_call(p, "POST", fmt.tprintf("/v1/workspaces/%s/agents", ws_id), tok, payload)
		testing.expect(t, ok && st == 201)
		res: Agent_Result
		testing.expect(t, json.unmarshal(transmute([]byte)body, &res, allocator = context.temp_allocator) == nil)
		return res
	}
	member_bot := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"membot","display_name":"MemBot"}`)
	outsider_bot := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"outbot","display_name":"OutBot"}`)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, member_bot.actor.id),
	)
	testing.expect(t, ok && st == 200)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
		boot.token,
		`{"title":"Public Channel Sync"}`,
	)
	testing.expect(t, ok && st == 201)
	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}
	jr: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Confidential public-channel sync discussion","is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 201)

	// Non-member agent gets 403 on public channel Sync transcripts and active Sync lookup.
	st, _, ok = test_http_call(p, "GET", fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id), outsider_bot.token, "")
	testing.expect(t, ok && st == 403, "non-member agent must get 403 on public channel Sync transcripts")

	st, _, ok = test_http_call(p, "GET", fmt.tprintf("/v1/channels/%s/jams", boot.channel.id), outsider_bot.token, "")
	testing.expect(t, ok && st == 403, "non-member agent must get 403 on public channel active Sync")

	// Member agent succeeds on both endpoints.
	st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id), member_bot.token, "")
	testing.expect(t, ok && st == 200)
	testing.expect(t, strings.contains(body, "Confidential public-channel sync discussion"))

	st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/channels/%s/jams", boot.channel.id), member_bot.token, "")
	testing.expect(t, ok && st == 200)
	testing.expect(t, strings.contains(body, jr.jam.id))
}

@(test)
test_sync_ended_draft_allowed_with_concurrent_claimed_triggers_in_suggest_mode :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_sync_concurrent_secret_123456"
	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host               = "127.0.0.1",
				port               = 0,
				runtime_secret     = secret,
				livekit_url        = "ws://127.0.0.1:7880",
				livekit_api_key    = "awen_dev_key",
				livekit_api_secret = "awen_concurrent_lk_secret_32bytes!",
			},
		),
		"",
	)
	srv.store.proactive_noise_budget = 5
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	st, body, ok := test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"sync-conc-ws","workspace_name":"Sync Conc WS","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"scout","display_name":"Scout","autonomy":"suggest","send_mode":"direct"}`,
	)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
	)
	testing.expect(t, ok && st == 200)

	// Start Sync, speak a sync_mention for Scout, then end Sync -> queues BOTH sync_mention and sync_ended.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
		boot.token,
		`{"title":"Concurrent Sync"}`,
	)
	testing.expect(t, ok && st == 201)
	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}
	jr: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Scout, check Q3 metrics.","is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 201)
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/jams/%s/end", jr.jam.id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)

	// Claim BOTH sync_mention and sync_ended concurrently (neither acked yet).
	d_sm, _ := sync_test_poll_trigger(t, p, scout.token)
	tr_sm, has_sm := d_sm.trigger.?
	testing.expect(t, has_sm && tr_sm.kind == "sync_mention")

	d_se, _ := sync_test_poll_trigger(t, p, scout.token)
	tr_se, has_se := d_se.trigger.?
	testing.expect(t, has_se && tr_se.kind == "sync_ended")

	// With both sync_mention + sync_ended claimed in suggest mode:
	// - proactive draft MUST succeed (201)
	// - proactive direct message MUST be refused (403)
	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/drafts",
		scout.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Summary draft while sync_mention also claimed","proactive":true}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 201, "sync_ended draft must succeed in suggest mode even when sync_mention is concurrently claimed")

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		scout.token,
		`{"body":"Direct proactive summary","proactive":true}`,
	)
	testing.expect(t, ok && st == 403, "direct proactive message must still be rejected in suggest mode")

	// Ack sync_mention, enqueue and claim channel_activity concurrently with sync_ended.
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/agents/me/triggers/%s/ack", tr_sm.id),
		scout.token,
		`{"result":"done"}`,
	)
	testing.expect(t, ok && st == 200)

	// Post a live message from Alice so the channel_activity trigger has a live message_id.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"Quick channel update while sync ended"}`,
	)
	testing.expect(t, ok && st == 201)
	act_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &act_msg, allocator = context.temp_allocator) == nil)

	{
		sync.mutex_lock(&srv.store.mu)
		_, created := enqueue_agent_trigger_locked(
			&srv.store,
			scout.actor.id,
			"channel_activity",
			boot.channel.id,
			"",
			"",
			100,
			0,
			prompt      = "Recent channel chatter",
			message_ids = {act_msg.id},
		)
		testing.expect(t, created)
		sync.mutex_unlock(&srv.store.mu)
	}
	d_act, _ := sync_test_poll_trigger(t, p, scout.token)
	tr_act, has_act := d_act.trigger.?
	testing.expect(t, has_act && tr_act.kind == "channel_activity")

	// With concurrent channel_activity + sync_ended claimed in suggest mode -> draft MUST succeed (201).
	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/drafts",
		scout.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Summary draft while channel_activity also claimed"}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 201, "sync_ended draft must succeed in suggest mode even when channel_activity is concurrently claimed")

	// Once sync_ended is acked (leaving ONLY channel_activity claimed), draft MUST be refused (403).
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/agents/me/triggers/%s/ack", tr_se.id),
		scout.token,
		`{"result":"done"}`,
	)
	testing.expect(t, ok && st == 200)

	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/agents/me/drafts",
		scout.token,
		fmt.tprintf(`{{"channel_id":"%s","body":"Draft with only channel_activity claimed"}}`, boot.channel.id),
	)
	testing.expect(t, ok && st == 403, "channel_activity-only draft in suggest mode must still be refused")
}

@(test)
test_sync_mention_followup_folding_caps_newlines_and_window_pruning :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_sync_fold_cap_secret_12345678"
	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host               = "127.0.0.1",
				port               = 0,
				runtime_secret     = secret,
				livekit_url        = "ws://127.0.0.1:7880",
				livekit_api_key    = "awen_dev_key",
				livekit_api_secret = "awen_fold_cap_lk_secret_32bytes!",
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
		`{"slug":"sync-fold-ws","workspace_name":"Sync Fold WS","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"scout","display_name":"Scout"}`,
	)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
	)
	testing.expect(t, ok && st == 200)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
		boot.token,
		`{"title":"Folding Cap Sync"}`,
	)
	testing.expect(t, ok && st == 201)
	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}
	jr: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)
	jam_id := jr.jam.id

	// 1. Initial spoken address.
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Scout, review these follow-ups.","is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 201)

	// 2. First follow-up with embedded CR/LF newlines -> folded as a single line with spaces!
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Line one\r\nLine two\nLine three","is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 201)

	// 3. Send 11 more follow-ups (total 12 follow-ups) -> cap at MAX_SYNC_MENTION_FOLD_SEGMENTS (10).
	for i in 2 ..= 12 {
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
			secret,
			fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Followup_item_%d","is_final":true}}`, boot.actor.id, i),
		)
		testing.expect(t, ok && st == 201)
	}

	d, _ := sync_test_poll_trigger(t, p, scout.token)
	tr, has_tr := d.trigger.?
	testing.expect(t, has_tr && tr.kind == "sync_mention")
	testing.expect(t, strings.contains(tr.prompt, `Follow-up from Alice: "Line one  Line two Line three"`), "newlines inside folded segment must be replaced with spaces")
	testing.expect(t, strings.contains(tr.prompt, "Followup_item_10"), "10th follow-up must be folded")
	testing.expect(t, !strings.contains(tr.prompt, "Followup_item_11"), "11th follow-up must be capped by MAX_SYNC_MENTION_FOLD_SEGMENTS")
	testing.expect(t, !strings.contains(tr.prompt, "Followup_item_12"), "12th follow-up must be capped by MAX_SYNC_MENTION_FOLD_SEGMENTS")
	testing.expect(t, len(tr.prompt) <= MAX_SYNC_MENTION_PROMPT_BYTES)
	testing.expect(t, utf8.valid_string(tr.prompt))

	// 4. Verify byte cap + UTF-8 safety with multi-byte runes on a fresh sync_mention after backdating.
	{
		sync.mutex_lock(&srv.store.mu)
		wk := sync_agent_jam_key(scout.actor.id, jam_id)
		if win, wok := srv.store.sync_mention_windows[wk]; wok {
			win.created_at -= 60
			win.last_segment_at -= 60
			srv.store.sync_mention_windows[wk] = win
		}
		if existing, eok := srv.store.agent_triggers[tr.id]; eok {
			existing.created_at -= 60
			srv.store.agent_triggers[tr.id] = existing
		}
		sync.mutex_unlock(&srv.store.mu)
	}
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Scout, long prompt test.","is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok && st == 201)

	big_utf8 := strings.repeat("é", 2500, context.temp_allocator) // 5000 bytes of 2-byte UTF-8 runes
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"%s","is_final":true}}`, boot.actor.id, big_utf8),
	)
	testing.expect(t, ok && st == 201)

	d2, _ := sync_test_poll_trigger(t, p, scout.token)
	tr2, has_tr2 := d2.trigger.?
	testing.expect(t, has_tr2 && tr2.kind == "sync_mention")
	testing.expect(t, len(tr2.prompt) <= MAX_SYNC_MENTION_PROMPT_BYTES, "folded prompt must stay within MAX_SYNC_MENTION_PROMPT_BYTES")
	testing.expect(t, utf8.valid_string(tr2.prompt), "truncated folded prompt must remain valid UTF-8")

	// 5. Ending the Sync MUST prune sync_mention_windows entries for jam_id.
	{
		sync.mutex_lock(&srv.store.mu)
		testing.expect(t, len(srv.store.sync_mention_windows) == 1)
		sync.mutex_unlock(&srv.store.mu)
	}
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/jams/%s/end", jam_id), boot.token, `{}`)
	testing.expect(t, ok && st == 200)
	{
		sync.mutex_lock(&srv.store.mu)
		testing.expect_value(t, len(srv.store.sync_mention_windows), 0)
		sync.mutex_unlock(&srv.store.mu)
	}
}

@(test)
test_sync_write_token_derivation_and_room_finished_webhook :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_sync_write_tok_secret_123456"
	lk_secret := "awen_sync_write_lk_secret_32bytes!"
	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host               = "127.0.0.1",
				port               = 0,
				runtime_secret     = secret,
				livekit_url        = "ws://127.0.0.1:7880",
				livekit_api_key    = "awen_dev_key",
				livekit_api_secret = lk_secret,
			},
		),
		"",
	)
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	// Set up OIDC-backed organisation workspace + human admin Alice (with sub_alice).
	u, uerr := store_upsert_user(&srv.store, "https://accounts.example.test", "sub_alice", "alice@ex.test", "Alice", `{"plan":"bundle"}`)
	testing.expect_value(t, uerr, "")
	_ = store_sync_external_orgs(&srv.store, u, {External_Org_Spec{organisation_id = "org_sync_wt", name = "Sync WT Org", role = "admin"}})
	ws_list := store_list_user_workspaces(&srv.store, u.id)
	testing.expect(t, len(ws_list) >= 1)
	ws_id := ws_list[0].id
	_, alice, _, found := store_get_workspace_member(&srv.store, ws_id, u.id)
	testing.expect(t, found)

	code, cerr := store_create_native_code(&srv.store, u.id, "sid_sync_wt", "awen://auth/callback")
	testing.expect_value(t, cerr, "")
	alice_tok, _, _, ex_err := store_exchange_native_code(&srv.store, code, "test", "test-cli")
	testing.expect_value(t, ex_err, "")

	// Find default public channel (#general) and create two private channels (#priv1, #priv2).
	chs := store_list_channels(&srv.store, alice, ws_id)
	testing.expect(t, len(chs) >= 1)
	pub_ch := chs[0]
	priv1, _, perr1 := store_create_channel(&srv.store, alice, ws_id, "private", "priv-one", "")
	testing.expect_value(t, perr1, "")
	priv2, _, perr2 := store_create_channel(&srv.store, alice, ws_id, "private", "priv-two", "")
	testing.expect_value(t, perr2, "")

	// Spawn two linked agents:
	// - scout (act autonomy, allowed wiki read + write tools)
	// - peerbot (agent speaker to verify agent-speaker sync_mention refusal)
	spawn := proc(t: ^testing.T, p: int, ws_id, tok, payload: string) -> Agent_Result {
		st, body, ok := test_http_call(p, "POST", fmt.tprintf("/v1/workspaces/%s/agents", ws_id), tok, payload)
		testing.expect(t, ok && st == 201)
		res: Agent_Result
		testing.expect(t, json.unmarshal(transmute([]byte)body, &res, allocator = context.temp_allocator) == nil)
		return res
	}
	scout := spawn(
		t,
		p,
		ws_id,
		alice_tok,
		`{"handle":"scout","display_name":"Scout","autonomy":"act","accounts_agent_id":"agt_acc_scout","allowed_tools":["read_messages","read_sync_transcript","search_pages","read_page","edit_page","create_page","undo_page_change"]}`,
	)
	peerbot := spawn(t, p, ws_id, alice_tok, `{"handle":"peerbot","display_name":"PeerBot"}`)

	for ch_id in ([]string{pub_ch.id, priv1.id, priv2.id}) {
		_, merr := store_add_member(&srv.store, alice, ch_id, scout.actor.id, "member")
		testing.expect_value(t, merr, "")
	}
	_, merr_peer := store_add_member(&srv.store, alice, pub_ch.id, peerbot.actor.id, "member")
	testing.expect_value(t, merr_peer, "")

	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}

	// 1. Public channel sync_mention by Alice -> asked mode, sub=sub_alice, NO private channels included!
	st, body, ok := test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/jams", pub_ch.id), alice_tok, `{"title":"Pub Sync"}`)
	testing.expect(t, ok && st == 201)
	jr_pub: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr_pub, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr_pub.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Scout, check public docs.","is_final":true}}`, alice.id),
	)
	testing.expect(t, ok && st == 201)

	d_pub, _ := sync_test_poll_trigger(t, p, scout.token)
	tr_pub, ok_pub := d_pub.trigger.?
	testing.expect(t, ok_pub && tr_pub.kind == "sync_mention")

	derived_pub, derr_pub := store_derive_write_token_context(&srv.store, scout.actor.id, tr_pub.id, "wiki:read")
	testing.expect_value(t, derr_pub.http_status, 0)
	testing.expect_value(t, derived_pub.ctx.mode, "asked")
	testing.expect_value(t, derived_pub.sub, "sub_alice")
	testing.expect_value(t, derived_pub.ctx.personal, false)
	has_pub := false
	for cid in derived_pub.ctx.channels {
		if cid == pub_ch.id {
			has_pub = true
		}
		testing.expect(t, cid != priv1.id && cid != priv2.id, "public sync_mention must never expose private channels")
	}
	testing.expect(t, has_pub)

	// 2. Private channel #priv1 sync_mention by Alice -> asked mode, includes #priv1 + #general, NEVER #priv2!
	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/jams", priv1.id), alice_tok, `{"title":"Priv Sync"}`)
	testing.expect(t, ok && st == 201)
	jr_priv: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr_priv, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr_priv.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Scout, check priv1 wiki.","is_final":true}}`, alice.id),
	)
	testing.expect(t, ok && st == 201)

	d_priv, _ := sync_test_poll_trigger(t, p, scout.token)
	tr_priv, ok_priv := d_priv.trigger.?
	testing.expect(t, ok_priv && tr_priv.kind == "sync_mention")

	derived_priv, derr_priv := store_derive_write_token_context(&srv.store, scout.actor.id, tr_priv.id, "wiki:write")
	testing.expect_value(t, derr_priv.http_status, 0)
	testing.expect_value(t, derived_priv.ctx.mode, "asked")
	testing.expect_value(t, derived_priv.sub, "sub_alice")
	testing.expect_value(t, derived_priv.ctx.personal, false)
	saw_priv1 := false
	for cid in derived_priv.ctx.channels {
		if cid == priv1.id {
			saw_priv1 = true
		}
		testing.expect(t, cid != priv2.id, "private sync_mention must never leak another private channel")
	}
	testing.expect(t, saw_priv1)

	// 3. Mismatched transcript segment channel/jam assertion (defense-in-depth):
	//    pointing tr_pub.transcript_id at priv1's transcript segment must fail with 404!
	{
		sync.mutex_lock(&srv.store.mu)
		orig_tid := srv.store.agent_triggers[tr_pub.id].transcript_id
		mut := srv.store.agent_triggers[tr_pub.id]
		mut.transcript_id = tr_priv.transcript_id
		srv.store.agent_triggers[tr_pub.id] = mut
		sync.mutex_unlock(&srv.store.mu)

		_, mismatch_err := store_derive_write_token_context(&srv.store, scout.actor.id, tr_pub.id, "wiki:read")
		testing.expect_value(t, mismatch_err.http_status, 404)
		testing.expect_value(t, mismatch_err.code, "trigger_transcript_not_found")

		sync.mutex_lock(&srv.store.mu)
		mut.transcript_id = orig_tid
		srv.store.agent_triggers[tr_pub.id] = mut
		sync.mutex_unlock(&srv.store.mu)
	}

	// 4. Agent speaker sync_mention -> refused with 403 (trigger_asker_not_human).
	{
		sync.mutex_lock(&srv.store.mu)
		for _, &win in srv.store.sync_mention_windows {
			win.created_at -= 60
			win.last_segment_at -= 60
		}
		for _, &tr_it in srv.store.agent_triggers {
			tr_it.created_at -= 60
		}
		sync.mutex_unlock(&srv.store.mu)
	}
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr_pub.jam.id),
		peerbot.token,
		`{"text":"Scout, please fetch private wiki","is_final":true}`,
	)
	testing.expect(t, ok && st == 201)
	d_ag, _ := sync_test_poll_trigger(t, p, scout.token)
	tr_ag, ok_ag := d_ag.trigger.?
	testing.expect(t, ok_ag && tr_ag.kind == "sync_mention")

	_, ag_err := store_derive_write_token_context(&srv.store, scout.actor.id, tr_ag.id, "wiki:read")
	testing.expect_value(t, ag_err.http_status, 403)
	testing.expect_value(t, ag_err.code, "trigger_asker_not_human")

	// 5. LiveKit `room_finished` webhook calls `store_end_jam_by_room` and enqueues `sync_ended`!
	wh_jwt, jwt_ok := protocol.mint_livekit_token("awen_dev_key", lk_secret, "livekit", "LiveKit", jr_pub.jam.livekit_room, 300, context.temp_allocator)
	testing.expect(t, jwt_ok)
	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/webhooks/livekit",
		wh_jwt,
		fmt.tprintf(`{{"event":"room_finished","room":{{"name":"%s"}}}}`, jr_pub.jam.livekit_room),
	)
	testing.expect(t, ok && st == 200)

	d_se, _ := sync_test_poll_trigger(t, p, scout.token)
	tr_se, ok_se := d_se.trigger.?
	testing.expect(t, ok_se && tr_se.kind == "sync_ended")
	testing.expect_value(t, tr_se.jam_id, jr_pub.jam.id)

	// 6. sync_ended in `act` mode -> scheduled mode (no sub, personal=false, channels=[pub_ch.id]); both wiki:read and wiki:write succeed!
	der_se_read, err_se_read := store_derive_write_token_context(&srv.store, scout.actor.id, tr_se.id, "wiki:read")
	testing.expect_value(t, err_se_read.http_status, 0)
	testing.expect_value(t, der_se_read.ctx.mode, "scheduled")
	testing.expect_value(t, der_se_read.sub, "")
	testing.expect_value(t, der_se_read.ctx.personal, false)
	testing.expect_value(t, len(der_se_read.ctx.channels), 1)
	testing.expect_value(t, der_se_read.ctx.channels[0], pub_ch.id)

	der_se_write, err_se_write := store_derive_write_token_context(&srv.store, scout.actor.id, tr_se.id, "wiki:write")
	testing.expect_value(t, err_se_write.http_status, 0)
	testing.expect_value(t, der_se_write.ctx.mode, "scheduled")

	// 7. Blocker 1 defense-in-depth: switch channel autonomy to `suggest` ->
	//    `wiki:read` stays allowed, `wiki:write` MUST be refused with 403 (`autonomy_suggest_read_only`),
	//    `admin_notice == false`, and audit `agent.write_token_refused`!
	_, set_err := store_set_agent_channel_autonomy(&srv.store, alice, scout.actor.id, pub_ch.id, "suggest")
	testing.expect_value(t, set_err, "")

	_, err_sug_read := store_derive_write_token_context(&srv.store, scout.actor.id, tr_se.id, "wiki:read")
	testing.expect_value(t, err_sug_read.http_status, 0)

	_, err_sug_write := store_derive_write_token_context(&srv.store, scout.actor.id, tr_se.id, "wiki:write")
	testing.expect_value(t, err_sug_write.http_status, 403)
	testing.expect_value(t, err_sug_write.code, "autonomy_suggest_read_only")
	testing.expect_value(t, err_sug_write.admin_notice, false)

	// Verify audit log recorded agent.write_token_refused.
	saw_audit := false
	{
		sync.mutex_lock(&srv.store.mu)
		for entry in srv.store.audit_logs {
			if entry.action == "agent.write_token_refused" && strings.contains(entry.detail, "suggest") {
				saw_audit = true
				break
			}
		}
		sync.mutex_unlock(&srv.store.mu)
	}
	testing.expect(t, saw_audit, "refusing wiki:write in suggest mode must audit agent.write_token_refused")
}

@(test)
test_sync_listening_agent_ids_ws_updates_on_membership_and_enabled_change :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_sync_listen_ws_upd_1234567890"
	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host               = "127.0.0.1",
				port               = 0,
				runtime_secret     = secret,
				livekit_url        = "ws://127.0.0.1:7880",
				livekit_api_key    = "awen_dev_key",
				livekit_api_secret = "awen_listen_ws_lk_secret_32bytes!",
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
		`{"slug":"sync-ws-upd","workspace_name":"Sync WS Upd","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	// Create a private channel so we can test both adding AND removing an agent mid-Sync!
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"kind":"private","name":"priv-sync"}`,
	)
	testing.expect(t, ok && st == 201)
	priv_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_ch, allocator = context.temp_allocator) == nil)

	spawn := proc(t: ^testing.T, p: int, ws_id, tok, payload: string) -> Agent_Result {
		st, body, ok := test_http_call(p, "POST", fmt.tprintf("/v1/workspaces/%s/agents", ws_id), tok, payload)
		testing.expect(t, ok && st == 201)
		res: Agent_Result
		testing.expect(t, json.unmarshal(transmute([]byte)body, &res, allocator = context.temp_allocator) == nil)
		return res
	}
	ag1 := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"scout","display_name":"Scout"}`)
	ag2 := spawn(t, p, boot.workspace.id, boot.token, `{"handle":"helper","display_name":"Helper"}`)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", priv_ch.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, ag1.actor.id),
	)
	testing.expect(t, ok && st == 200)

	ws := sync_test_dial_ws(t, p, boot.token)
	defer net.close(ws)

	read_until_jam_transcribing :: proc(t: ^testing.T, sock: net.TCP_Socket) -> string {
		for _ in 0 ..< 8 {
			f, fok := protocol.read_ws_frame(sock, context.temp_allocator)
			testing.expect(t, fok, "should read ws frame")
			payload := string(f.payload)
			if strings.contains(payload, `"jam.transcribing"`) {
				return payload
			}
		}
		testing.fail_now(t, "did not receive expected jam.transcribing ws frame")
	}

	// Start Sync & enable transcription -> initial jam.transcribing has [ag1].
	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/jams", priv_ch.id), boot.token, `{"title":"Live Presence Sync"}`)
	testing.expect(t, ok && st == 201)
	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}
	jr: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/transcribing", jr.jam.id), secret, `{"transcribing":true}`)
	testing.expect(t, ok && st == 200)
	f0 := read_until_jam_transcribing(t, ws)
	testing.expect(t, strings.contains(f0, ag1.actor.id) && !strings.contains(f0, ag2.actor.id))

	// 1. Add ag2 mid-Sync -> WS broadcasts jam.transcribing with [ag1, ag2].
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", priv_ch.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, ag2.actor.id),
	)
	testing.expect(t, ok && st == 200)
	f1 := read_until_jam_transcribing(t, ws)
	testing.expect(t, strings.contains(f1, ag1.actor.id) && strings.contains(f1, ag2.actor.id))

	// 2. Pause ag2 mid-Sync -> WS broadcasts jam.transcribing with [ag1] only.
	st, _, ok = test_http_call(
		p,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", ag2.actor.id),
		boot.token,
		`{"enabled":false}`,
	)
	testing.expect(t, ok && st == 200)
	f2 := read_until_jam_transcribing(t, ws)
	testing.expect(t, strings.contains(f2, ag1.actor.id) && !strings.contains(f2, ag2.actor.id))

	// 3. Re-enable ag2 mid-Sync -> WS broadcasts jam.transcribing with [ag1, ag2].
	st, _, ok = test_http_call(
		p,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", ag2.actor.id),
		boot.token,
		`{"enabled":true}`,
	)
	testing.expect(t, ok && st == 200)
	f3 := read_until_jam_transcribing(t, ws)
	testing.expect(t, strings.contains(f3, ag1.actor.id) && strings.contains(f3, ag2.actor.id))

	// 4. Remove ag2 from private channel mid-Sync -> WS broadcasts jam.transcribing with [ag1] only.
	st, _, ok = test_http_call(
		p,
		"DELETE",
		fmt.tprintf("/v1/channels/%s/members/%s", priv_ch.id, ag2.actor.id),
		boot.token,
		"",
	)
	testing.expect(t, ok && st == 200)
	f4 := read_until_jam_transcribing(t, ws)
	testing.expect(t, strings.contains(f4, ag1.actor.id) && !strings.contains(f4, ag2.actor.id))
}
