#+test
package server

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

import "awen:pq"
import "awen:protocol"

@(private = "file")
stt_dial_ws :: proc(t: ^testing.T, port: int, token: string) -> net.TCP_Socket {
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
stt_add_human :: proc(s: ^Store, workspace_id, handle, display_name: string) -> (actor: protocol.Actor, token: string) {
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
test_stt_runtime_auth_and_speaker_validation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_stt_secret_validation_test_123456"
	lk_secret := "awen_stt_lk_secret_32_bytes_minimum!"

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

	// Bootstrap workspace 1 + Alice.
	st, body, ok := test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"stt-ws1","workspace_name":"STT WS1","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	ws1: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ws1, allocator = context.temp_allocator) == nil)

	// Bootstrap workspace 2 + Bob (outsider).
	st, body, ok = test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"stt-ws2","workspace_name":"STT WS2","handle":"bob","display_name":"Bob"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	ws2: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ws2, allocator = context.temp_allocator) == nil)

	// Spawn two agents in WS1: member_agent (in private channel) and non_member_agent (not in channel).
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws1.workspace.id),
		ws1.token,
		`{"handle":"scout","display_name":"Scout"}`,
	)
	testing.expect_value(t, st, 201)
	member_agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &member_agent, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws1.workspace.id),
		ws1.token,
		`{"handle":"outsider_bot","display_name":"Outsider Bot"}`,
	)
	testing.expect_value(t, st, 201)
	non_member_agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &non_member_agent, allocator = context.temp_allocator) == nil)

	// Create a private channel and add member_agent.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", ws1.workspace.id),
		ws1.token,
		`{"name":"priv-sync","kind":"private"}`,
	)
	testing.expect_value(t, st, 201)
	priv_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_ch, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", priv_ch.id),
		ws1.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, member_agent.actor.id),
	)
	testing.expect_value(t, st, 200)

	// Start a Sync in priv_ch as Alice.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", priv_ch.id),
		ws1.token,
		`{"title":"Architecture Sync"}`,
	)
	testing.expect_value(t, st, 201)
	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}
	jr: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, jr.jam.transcribing, false)

	// 1. GET /v1/runtime/jams auth checks.
	st, _, _ = test_http_call(p, "GET", "/v1/runtime/jams", "", "")
	testing.expect_value(t, st, 401)
	st, _, _ = test_http_call(p, "GET", "/v1/runtime/jams", ws1.token, "")
	testing.expect_value(t, st, 403)
	st, body, ok = test_http_call(p, "GET", "/v1/runtime/jams", secret, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, jr.jam.id))

	// Workspace filter on GET /v1/runtime/jams.
	st, body, _ = test_http_call(p, "GET", fmt.tprintf("/v1/runtime/jams?workspace_id=%s", ws2.workspace.id), secret, "")
	testing.expect_value(t, st, 200)
	testing.expect(t, !strings.contains(body, jr.jam.id))

	// 2. POST /v1/runtime/jams/:id/token mints hidden subscribe-only LiveKit JWT.
	st, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/token", jr.jam.id), ws1.token, `{}`)
	testing.expect_value(t, st, 403)
	st, _, _ = test_http_call_with_headers(
		p,
		"POST",
		fmt.tprintf("/v1/runtime/jams/%s/token", jr.jam.id),
		secret,
		{{"X-Awen-Workspace", ws2.workspace.id}},
		`{}`,
	)
	testing.expect_value(t, st, 403)

	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/token", jr.jam.id), secret, `{}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	Tok_Resp :: struct {
		jam:         protocol.Jam `json:"jam"`,
		livekit_url: string       `json:"livekit_url"`,
		token:       string       `json:"token"`,
		identity:    string       `json:"identity"`,
	}
	tr_resp: Tok_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &tr_resp, allocator = context.temp_allocator) == nil)
	testing.expect(t, protocol.verify_hs256_jwt(tr_resp.token, lk_secret), "subscriber JWT must verify")
	tok_parts := strings.split(tr_resp.token, ".", context.temp_allocator)
	testing.expect_value(t, len(tok_parts), 3)
	payload_bytes, derr := base64.decode(tok_parts[1], base64.DEC_URL_TABLE, context.temp_allocator)
	testing.expect(t, derr == nil)
	payload_str := string(payload_bytes)
	testing.expect(t, strings.contains(payload_str, `"canPublish":false`))
	testing.expect(t, strings.contains(payload_str, `"canSubscribe":true`))
	testing.expect(t, strings.contains(payload_str, `"canPublishData":false`))
	testing.expect(t, strings.contains(payload_str, `"hidden":true`))

	// 3. POST /v1/jams/:id/transcripts with runtime secret WITHOUT X-Awen-Act-As: speaker validation.
	// Missing speaker_actor_id -> 400.
	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		`{"speaker_label":"Anon","text":"No speaker id","is_final":true}`,
	)
	testing.expect_value(t, st, 400)

	// Unknown speaker_actor_id -> 403.
	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		`{"speaker_actor_id":"act_nonexistent","text":"Hello","is_final":true}`,
	)
	testing.expect_value(t, st, 403)

	// Outsider from WS2 -> 403.
	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Cross workspace","is_final":true}}`, ws2.actor.id),
	)
	testing.expect_value(t, st, 403)

	// Non-member agent in same workspace -> 403.
	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Not in channel","is_final":true}}`, non_member_agent.actor.id),
	)
	testing.expect_value(t, st, 403)

	// Wrong X-Awen-Workspace -> 403.
	st, _, _ = test_http_call_with_headers(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		{{"X-Awen-Workspace", ws2.workspace.id}},
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Wrong ws header","is_final":true}}`, ws1.actor.id),
	)
	testing.expect_value(t, st, 403)

	// Valid speaker (Alice, Sync starter) with omitted speaker_label -> defaults to "Alice", 201!
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Let us ship live transcription","start_ms":100,"end_ms":1200,"is_final":true}}`, ws1.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	tr_alice: protocol.Jam_Transcript
	testing.expect(t, json.unmarshal(transmute([]byte)body, &tr_alice, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, tr_alice.speaker_actor_id, ws1.actor.id)
	testing.expect_value(t, tr_alice.speaker_label, "Alice")
	testing.expect_value(t, tr_alice.is_final, true)

	// Valid speaker (channel member agent) -> 201!
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","speaker_label":"Scout","text":"I will summarize action items","start_ms":1300,"end_ms":2400,"is_final":true}}`, member_agent.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	testing.expect(t, strings.contains(body, "summarize action items"))

	// Participant recorded via LiveKit participant_joined webhook becomes a valid past participant!
	lk_wh_tok, lk_ok := protocol.mint_livekit_token("awen_dev_key", lk_secret, "livekit", "livekit", jr.jam.livekit_room, 60, context.temp_allocator)
	testing.expect(t, lk_ok)
	st, _, ok = test_http_call(
		p,
		"POST",
		"/v1/webhooks/livekit",
		lk_wh_tok,
		fmt.tprintf(`{{"event":"participant_joined","room":{{"name":"%s"}},"participant":{{"identity":"%s","name":"Outsider Bot"}}}}`, jr.jam.livekit_room, non_member_agent.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Now non_member_agent is a recorded participant of this Sync -> accepted!
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Joined via LiveKit webhook","start_ms":2500,"end_ms":3200,"is_final":true}}`, non_member_agent.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	// Existing normal human/agent token ingestion continues to work!
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		member_agent.token,
		`{"speaker_label":"Manual","text":"Posted via normal agent token","start_ms":3300,"end_ms":4000,"is_final":true}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	testing.expect(t, strings.contains(body, "Posted via normal agent token"))
}

@(test)
test_stt_interim_ephemeral_vs_final_persisted_and_searchable :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_stt_secret_interim_test_123456"

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0, runtime_secret = secret}), "")
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	// Bootstrap workspace + Alice.
	st, body, ok := test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"stt-interim","workspace_name":"STT Interim","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	// Connect WebSocket as Alice and subscribe to general channel.
	ws_sock := stt_dial_ws(t, p, boot.token)
	defer net.close(ws_sock)
	sub_cmd := fmt.tprintf(`{{"op":"subscribe","channel_ids":["%s"]}}`, boot.channel.id)
	sub_frame := protocol.encode_ws_frame(.Text, transmute([]byte)sub_cmd, [4]byte{1, 2, 3, 4}, context.temp_allocator)
	testing.expect(t, protocol.send_all(ws_sock, sub_frame))

	// Start a Sync.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
		boot.token,
		`{"title":"Design Review"}`,
	)
	testing.expect_value(t, st, 201)
	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}
	jr: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)

	// Drain jam.started event on WS.
	started_frame, sok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, sok)
	testing.expect(t, strings.contains(string(started_frame.payload), `"type":"jam.started"`))

	seq_before_interim := store_latest_seq(&srv.store)

	// Post an INTERIM transcript via runtime secret (is_final: false).
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","speaker_label":"Alice","text":"ephemeral interim xylophone partial","start_ms":100,"end_ms":500,"is_final":false}}`, boot.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"is_final":false`))

	// WS client receives ephemeral jam.transcript frame with is_final:false.
	interim_frame, iok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, iok)
	interim_str := string(interim_frame.payload)
	testing.expect(t, strings.contains(interim_str, `"op":"ephemeral"`), "interim must be ephemeral frame")
	testing.expect(t, strings.contains(interim_str, `"type":"jam.transcript"`), "interim must have type jam.transcript")
	testing.expect(t, strings.contains(interim_str, `"is_final":false`), "interim must carry is_final:false")
	testing.expect(t, strings.contains(interim_str, "ephemeral interim xylophone partial"))

	// Interim must NOT increment durable event seq, NOT appear in GET transcripts, NOT appear in search!
	testing.expect_value(t, store_latest_seq(&srv.store), seq_before_interim)

	st, body, _ = test_http_call(p, "GET", fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id), boot.token, "")
	testing.expect_value(t, st, 200)
	testing.expect(t, !strings.contains(body, "xylophone"), "interim transcript must not be persisted")

	st, body, _ = test_http_call(p, "GET", fmt.tprintf("/v1/workspaces/%s/search?q=xylophone", boot.workspace.id), boot.token, "")
	testing.expect_value(t, st, 200)
	testing.expect(t, !strings.contains(body, "xylophone"), "interim transcript must not be searchable")

	// Also verify actor-authenticated interim is NOT persisted.
	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		boot.token,
		`{"speaker_label":"Alice","text":"actor interim zebra partial","start_ms":550,"end_ms":700,"is_final":false}`,
	)
	testing.expect_value(t, st, 200)
	actor_interim_frame, aiok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, aiok)
	testing.expect(t, strings.contains(string(actor_interim_frame.payload), `"op":"ephemeral"`))
	testing.expect_value(t, store_latest_seq(&srv.store), seq_before_interim)

	// Now post a FINAL transcript via runtime secret (is_final: true).
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","speaker_label":"Alice","text":"finalized quartz deployment decision","start_ms":100,"end_ms":1600,"is_final":true}}`, boot.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	testing.expect(t, strings.contains(body, `"is_final":true`))

	// WS receives durable event frame with type jam.transcript.
	final_frame, fok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, fok)
	final_str := string(final_frame.payload)
	testing.expect(t, strings.contains(final_str, `"op":"event"`))
	testing.expect(t, strings.contains(final_str, `"type":"jam.transcript"`))
	testing.expect(t, strings.contains(final_str, "finalized quartz deployment decision"))

	// Durable seq incremented, persisted in GET transcripts, and searchable!
	testing.expect(t, store_latest_seq(&srv.store) > seq_before_interim)

	st, body, _ = test_http_call(p, "GET", fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id), boot.token, "")
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, "finalized quartz deployment decision"))
	testing.expect(t, !strings.contains(body, "xylophone"))
	testing.expect(t, !strings.contains(body, "zebra"))

	st, body, _ = test_http_call(p, "GET", fmt.tprintf("/v1/workspaces/%s/search?q=quartz", boot.workspace.id), boot.token, "")
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"source":"jam_transcript"`))
	testing.expect(t, strings.contains(body, "finalized quartz deployment decision"))
}

@(test)
test_stt_transcribing_flag_lifecycle :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_stt_secret_flag_test_123456"

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0, runtime_secret = secret}), "")
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	st, body, ok := test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"stt-flag","workspace_name":"STT Flag","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	ws_sock := stt_dial_ws(t, p, boot.token)
	defer net.close(ws_sock)

	// Start Sync -> transcribing starts false.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
		boot.token,
		`{"title":"Flag Lifecycle Sync"}`,
	)
	testing.expect_value(t, st, 201)
	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}
	jr: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, jr.jam.transcribing, false)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator) // jam.started

	// Normal token forbidden on runtime transcribing endpoint.
	st, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/transcribing", jr.jam.id), boot.token, `{"transcribing":true}`)
	testing.expect_value(t, st, 403)

	// Missing boolean rejected with 400.
	st, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/transcribing", jr.jam.id), secret, `{}`)
	testing.expect_value(t, st, 400)

	// Worker joins -> sets transcribing: true.
	st, body, ok = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/transcribing", jr.jam.id), secret, `{"transcribing":true}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"transcribing":true`))

	// WS receives ephemeral jam.transcribing frame.
	flag_frame, fok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, fok)
	testing.expect(t, strings.contains(string(flag_frame.payload), `"type":"jam.transcribing"`))
	testing.expect(t, strings.contains(string(flag_frame.payload), `"transcribing":true`))

	// GET /v1/channels/:id/jams reflects transcribing: true.
	st, body, _ = test_http_call(p, "GET", fmt.tprintf("/v1/channels/%s/jams", boot.channel.id), boot.token, "")
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"transcribing":true`))

	// Worker leaves -> sets transcribing: false.
	st, body, _ = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/transcribing", jr.jam.id), secret, `{"transcribing":false}`)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"transcribing":false`))

	flag_off, foff_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, foff_ok)
	testing.expect(t, strings.contains(string(flag_off.payload), `"transcribing":false`))

	// Turn transcribing back on, then end Sync -> transcribing resets to false.
	st, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/transcribing", jr.jam.id), secret, `{"transcribing":true}`)
	testing.expect_value(t, st, 200)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator) // transcribing true

	st, body, _ = test_http_call(p, "POST", fmt.tprintf("/v1/jams/%s/end", jr.jam.id), boot.token, "")
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"transcribing":false`))

	// Setting transcribing: true on ended Sync returns 409; false is idempotent 200.
	st, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/transcribing", jr.jam.id), secret, `{"transcribing":true}`)
	testing.expect_value(t, st, 409)
	st, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/transcribing", jr.jam.id), secret, `{"transcribing":false}`)
	testing.expect_value(t, st, 200)
	// Token endpoint on ended Sync returns 409.
	st, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/token", jr.jam.id), secret, `{}`)
	testing.expect_value(t, st, 409)
}

@(test)
test_stt_postgres_persistence_interim_not_stored_final_searchable :: proc(t: ^testing.T) {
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

	secret := "rt_stt_pg_secret_123456"
	boot: Bootstrap_Result
	jam_id: string

	// Phase 1: ingest interim + final via runtime secret.
	{
		srv1 := new(Server)
		defer free(srv1)
		testing.expect_value(t, server_init(srv1, Config{host = "127.0.0.1", port = 0, database_url = db_url, runtime_secret = secret}), "")
		server_start_async(srv1)
		defer server_stop(srv1)
		p := srv1.bound_port

		st, body, ok := test_http_call(
			p,
			"POST",
			"/v1/auth/bootstrap",
			"",
			`{"slug":"stt-pg","workspace_name":"STT PG","handle":"alice","display_name":"Alice"}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
			boot.token,
			`{"title":"PG STT Sync"}`,
		)
		testing.expect_value(t, st, 201)
		Jam_Resp :: struct {
			jam: protocol.Jam `json:"jam"`,
		}
		jr: Jam_Resp
		testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)
		jam_id = strings.clone(jr.jam.id, context.temp_allocator)

		// Interim -> 200, NOT persisted.
		st, _, _ = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
			secret,
			fmt.tprintf(`{{"speaker_actor_id":"%s","text":"pg interim nebula draft","start_ms":100,"end_ms":400,"is_final":false}}`, boot.actor.id),
		)
		testing.expect_value(t, st, 200)

		// Final -> 201, persisted in Postgres!
		st, _, _ = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/jams/%s/transcripts", jam_id),
			secret,
			fmt.tprintf(`{{"speaker_actor_id":"%s","text":"pg finalized astrophysics milestone","start_ms":100,"end_ms":1500,"is_final":true}}`, boot.actor.id),
		)
		testing.expect_value(t, st, 201)
	}

	// Phase 2: restart server from Postgres, verify only final survived and is searchable via GIN FTS.
	{
		srv2 := new(Server)
		defer free(srv2)
		testing.expect_value(t, server_init(srv2, Config{host = "127.0.0.1", port = 0, database_url = db_url, runtime_secret = secret}), "")
		server_start_async(srv2)
		defer server_stop(srv2)
		p := srv2.bound_port

		st, body, ok := test_http_call(p, "GET", fmt.tprintf("/v1/jams/%s/transcripts", jam_id), boot.token, "")
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)
		testing.expect(t, strings.contains(body, "pg finalized astrophysics milestone"))
		testing.expect(t, !strings.contains(body, "nebula"))

		// Postgres GIN FTS search finds final, not interim.
		st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/workspaces/%s/search?q=astrophysics", boot.workspace.id), boot.token, "")
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)
		testing.expect(t, strings.contains(body, `"source":"jam_transcript"`))
		testing.expect(t, strings.contains(body, "astrophysics milestone"))

		st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/workspaces/%s/search?q=nebula", boot.workspace.id), boot.token, "")
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)
		testing.expect(t, !strings.contains(body, "nebula"))
	}
}

@(test)
test_stt_private_channel_and_dm_ws_isolation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_stt_ws_isolation_secret_123456"
	lk_secret := "awen_stt_lk_secret_32_bytes_minimum!"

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

	// Bootstrap workspace with Alice (owner), Bob (private/DM member), and Outsider (same workspace, non-member).
	st, body, ok := test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"stt-priv-iso","workspace_name":"STT Priv Iso","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	bob, bob_tok := stt_add_human(&srv.store, boot.workspace.id, "bob", "Bob")
	_, outsider_tok := stt_add_human(&srv.store, boot.workspace.id, "outsider", "Outsider")

	// Create private channel and add Bob (NOT Outsider).
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"name":"top-secret-sync","kind":"private"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	priv_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_ch, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", priv_ch.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, bob.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Create DM between Alice and Bob (NOT Outsider).
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/dms", boot.workspace.id),
		boot.token,
		fmt.tprintf(`{{"participant_actor_ids":["%s"]}}`, bob.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	dm_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &dm_ch, allocator = context.temp_allocator) == nil)

	// Connect both Bob (member) and Outsider (non-member) with unfiltered workspace WS sockets.
	bob_ws := stt_dial_ws(t, p, bob_tok)
	defer net.close(bob_ws)
	outsider_ws := stt_dial_ws(t, p, outsider_tok)
	defer net.close(outsider_ws)

	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}

	// Exercise BOTH the private channel AND the DM channel.
	channels := [2]protocol.Channel{priv_ch, dm_ch}
	for ch in channels {
		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/jams", ch.id),
			boot.token,
			`{"title":"Confidential Sync"}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		jr: Jam_Resp
		testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)

		// LiveKit webhooks: room_started, participant_joined, participant_left.
		lk_wh_tok, lk_ok := protocol.mint_livekit_token("awen_dev_key", lk_secret, "livekit", "livekit", jr.jam.livekit_room, 60, context.temp_allocator)
		testing.expect(t, lk_ok)
		st, _, ok = test_http_call(
			p,
			"POST",
			"/v1/webhooks/livekit",
			lk_wh_tok,
			fmt.tprintf(`{{"event":"room_started","room":{{"name":"%s"}}}}`, jr.jam.livekit_room),
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)

		st, _, ok = test_http_call(
			p,
			"POST",
			"/v1/webhooks/livekit",
			lk_wh_tok,
			fmt.tprintf(`{{"event":"participant_joined","room":{{"name":"%s"}},"participant":{{"identity":"%s","name":"Bob"}}}}`, jr.jam.livekit_room, bob.id),
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)

		// Toggle transcribing: true.
		st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/transcribing", jr.jam.id), secret, `{"transcribing":true}`)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)

		// Runtime interim + final transcripts.
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
			secret,
			fmt.tprintf(`{{"speaker_actor_id":"%s","text":"secret runtime interim","start_ms":100,"end_ms":300,"is_final":false}}`, boot.actor.id),
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)

		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
			secret,
			fmt.tprintf(`{{"speaker_actor_id":"%s","text":"secret runtime final","start_ms":100,"end_ms":900,"is_final":true}}`, boot.actor.id),
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)

		// Actor interim + final transcripts.
		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
			boot.token,
			`{"text":"secret actor interim","start_ms":1000,"end_ms":1200,"is_final":false}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)

		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
			boot.token,
			`{"text":"secret actor final","start_ms":1000,"end_ms":1800,"is_final":true}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)

		// participant_left webhook + transcribing: false + end Sync.
		st, _, ok = test_http_call(
			p,
			"POST",
			"/v1/webhooks/livekit",
			lk_wh_tok,
			fmt.tprintf(`{{"event":"participant_left","room":{{"name":"%s"}},"participant":{{"identity":"%s","name":"Bob"}}}}`, jr.jam.livekit_room, bob.id),
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)

		st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/transcribing", jr.jam.id), secret, `{"transcribing":false}`)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)

		st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/jams/%s/end", jr.jam.id), boot.token, "")
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)

		// Verify Bob (member) received all 11 private/DM frames in order (skipping presence.updated).
		expected_snippets := [11]string{
			`"type":"jam.started"`,
			`"type":"room_started"`,
			`"type":"participant_joined"`,
			`"type":"jam.transcribing"`,
			`secret runtime interim`,
			`secret runtime final`,
			`secret actor interim`,
			`secret actor final`,
			`"type":"participant_left"`,
			`"transcribing":false`,
			`"type":"jam.ended"`,
		}
		for snippet in expected_snippets {
			payload := ""
			for _ in 0 ..< 8 {
				f, fok := protocol.read_ws_frame(bob_ws, context.temp_allocator)
				testing.expect(t, fok, "member WS should receive private/DM Sync frame")
				pstr := string(f.payload)
				if strings.contains(pstr, `"type":"presence.updated"`) {
					continue
				}
				payload = pstr
				break
			}
			testing.expect(t, strings.contains(payload, snippet), fmt.tprintf("expected %s in %s", snippet, payload))
		}
	}

	// Post a public sentinel message in #general. The VERY FIRST non-presence frame Outsider receives
	// MUST be this public sentinel, proving Outsider received ZERO private-channel or DM Sync/transcript/webhook frames!
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"PUBLIC_SENTINEL_ISOLATION_CHECK"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	out_str := ""
	for _ in 0 ..< 8 {
		out_frame, out_ok := protocol.read_ws_frame(outsider_ws, context.temp_allocator)
		testing.expect(t, out_ok, "outsider WS should receive public sentinel")
		pstr := string(out_frame.payload)
		if strings.contains(pstr, `"type":"presence.updated"`) {
			continue
		}
		out_str = pstr
		break
	}
	testing.expect(t, strings.contains(out_str, `"type":"message.created"`), fmt.tprintf("outsider leaked non-sentinel frame: %s", out_str))
	testing.expect(t, strings.contains(out_str, "PUBLIC_SENTINEL_ISOLATION_CHECK"), fmt.tprintf("outsider leaked frame before sentinel: %s", out_str))
}

@(test)
test_stt_actor_spoofing_agent_membership_ended_sync_and_503 :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_stt_spoof_503_secret_123456"
	lk_secret := "awen_stt_lk_secret_32_bytes_minimum!"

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

	// Bootstrap WS1 (Alice = owner/admin) and WS2 (Carol = other workspace).
	st, body, ok := test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"stt-spoof-1","workspace_name":"STT Spoof 1","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect_value(t, st, 201)
	ws1: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ws1, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"stt-spoof-2","workspace_name":"STT Spoof 2","handle":"carol","display_name":"Carol"}`,
	)
	testing.expect_value(t, st, 201)
	ws2: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ws2, allocator = context.temp_allocator) == nil)

	// Non-admin human Bob in WS1.
	bob, bob_tok := stt_add_human(&srv.store, ws1.workspace.id, "bob", "Bob")

	// Two agents in WS1: member_agent (added to #general) and non_member_agent (NOT added to #general).
	st, body, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws1.workspace.id),
		ws1.token,
		`{"handle":"member_bot","display_name":"Member Bot"}`,
	)
	testing.expect_value(t, st, 201)
	member_agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &member_agent, allocator = context.temp_allocator) == nil)

	st, body, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws1.workspace.id),
		ws1.token,
		`{"handle":"outsider_bot","display_name":"Outsider Bot"}`,
	)
	testing.expect_value(t, st, 201)
	non_member_agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &non_member_agent, allocator = context.temp_allocator) == nil)

	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", ws1.channel.id),
		ws1.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, member_agent.actor.id),
	)
	testing.expect_value(t, st, 200)

	// Start a Sync in public #general.
	st, body, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", ws1.channel.id),
		ws1.token,
		`{"title":"Public Sync"}`,
	)
	testing.expect_value(t, st, 201)
	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}
	jr: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)

	// 1. Agent NOT a member of public #general is rejected with 403.
	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		non_member_agent.token,
		`{"text":"Unauthorized agent write","is_final":true}`,
	)
	testing.expect_value(t, st, 403)

	// 2. Non-admin human Bob cannot spoof Alice's speaker_actor_id -> 403.
	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		bob_tok,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Spoofing Alice","is_final":true}}`, ws1.actor.id),
	)
	testing.expect_value(t, st, 403)

	// Non-admin human Bob cannot pass a nonexistent speaker_actor_id -> 403.
	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		bob_tok,
		`{"speaker_actor_id":"act_does_not_exist","text":"Fake actor","is_final":true}`,
	)
	testing.expect_value(t, st, 403)

	// Non-admin human Bob CAN attribute to himself -> 201.
	st, body, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		bob_tok,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Bob speaking","is_final":true}}`, bob.id),
	)
	testing.expect_value(t, st, 201)
	testing.expect(t, strings.contains(body, bob.id))

	// Member agent cannot spoof Alice -> 403.
	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		member_agent.token,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Bot spoofing Alice","is_final":true}}`, ws1.actor.id),
	)
	testing.expect_value(t, st, 403)

	// 3. Admin Alice attributing nonexistent or cross-workspace speaker_actor_id -> 400 (prevents Postgres FK failure).
	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		ws1.token,
		`{"speaker_actor_id":"act_does_not_exist","text":"Nonexistent FK","is_final":true}`,
	)
	testing.expect_value(t, st, 400)

	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		ws1.token,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Cross workspace FK","is_final":true}}`, ws2.actor.id),
	)
	testing.expect_value(t, st, 400)

	// Admin Alice attributing non-member agent in same workspace -> 403.
	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		ws1.token,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Non-member bot","is_final":true}}`, non_member_agent.actor.id),
	)
	testing.expect_value(t, st, 403)

	// Admin Alice attributing valid speaker Bob -> 201.
	st, body, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		ws1.token,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Admin attributing Bob","is_final":true}}`, bob.id),
	)
	testing.expect_value(t, st, 201)
	testing.expect(t, strings.contains(body, bob.id))

	// 4. POST /v1/runtime/jams/:id/token returns 503 when LiveKit credentials are unconfigured.
	saved_key := srv.cfg.livekit_api_key
	srv.cfg.livekit_api_key = ""
	st, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/token", jr.jam.id), secret, `{}`)
	testing.expect_value(t, st, 503)
	srv.cfg.livekit_api_key = saved_key

	saved_sec := srv.cfg.livekit_api_secret
	srv.cfg.livekit_api_secret = ""
	st, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/runtime/jams/%s/token", jr.jam.id), secret, `{}`)
	testing.expect_value(t, st, 503)
	srv.cfg.livekit_api_secret = saved_sec

	// 5. Ended Sync rejects interim and final transcript writes with 409 for both actor and runtime callers.
	st, _, _ = test_http_call(p, "POST", fmt.tprintf("/v1/jams/%s/end", jr.jam.id), ws1.token, "")
	testing.expect_value(t, st, 200)

	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		ws1.token,
		`{"text":"Late actor interim","is_final":false}`,
	)
	testing.expect_value(t, st, 409)

	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		ws1.token,
		`{"text":"Late actor final","is_final":true}`,
	)
	testing.expect_value(t, st, 409)

	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Late runtime interim","is_final":false}}`, ws1.actor.id),
	)
	testing.expect_value(t, st, 409)

	st, _, _ = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		secret,
		fmt.tprintf(`{{"speaker_actor_id":"%s","text":"Late runtime final","is_final":true}}`, ws1.actor.id),
	)
	testing.expect_value(t, st, 409)
}
