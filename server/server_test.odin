#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:testing"

import "awen:protocol"

@(private)
test_http_call :: proc(
	port: int,
	method: string,
	path: string,
	token: string,
	body: string,
) -> (
	status: int,
	resp_body: string,
	ok: bool,
) {
	sock, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	if derr != nil {
		return 0, "", false
	}
	defer net.close(sock)

	auth_hdr := fmt.tprintf("Authorization: Bearer %s\r\n", token) if token != "" else ""
	req := fmt.tprintf(
		"%s %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n%sContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		method,
		path,
		port,
		auth_hdr,
		len(body),
		body,
	)
	if !protocol.send_all(sock, transmute([]byte)req) {
		return 0, "", false
	}

	raw := make([dynamic]byte, 0, 4096, context.temp_allocator)
	tmp: [4096]byte
	for {
		n, rerr := net.recv_tcp(sock, tmp[:])
		if rerr != nil || n <= 0 {
			break
		}
		append(&raw, ..tmp[:n])
	}
	text := string(raw[:])
	sep := strings.index(text, "\r\n\r\n")
	if sep < 0 {
		return 0, "", false
	}
	first_line_end := strings.index(text, "\r\n")
	parts := strings.split(text[:first_line_end], " ", context.temp_allocator)
	if len(parts) < 2 {
		return 0, "", false
	}
	code, cok := strconv.parse_int(parts[1])
	if !cok {
		return 0, "", false
	}
	return code, text[sep + 4:], true
}

@(test)
test_end_to_end_http_ws_agent_and_livekit_jam :: proc(t: ^testing.T) {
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
	testing.expect(t, port > 0, "ephemeral port should be assigned")

	// 1. Health check
	st: int
	body: string
	ok: bool
	st, body, ok = test_http_call(port, "GET", "/v1/health", "", "")
	testing.expect(t, ok, "health request should connect")
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"service":"awen"`), "health should report awen")

	// 2. Bootstrap workspace + human owner
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"acme","workspace_name":"Acme Studio","handle":"ryan","display_name":"Ryan"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)
	testing.expect(t, boot.token != "", "bootstrap should return bearer token")
	testing.expect_value(t, boot.channel.name, "general")

	// 3. Spawn a first-class AI agent owned by Ryan
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"triage","display_name":"Triage Agent"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, agent.actor.kind, "agent")
	testing.expect_value(t, agent.actor.owner_actor_id, boot.actor.id)

	// Add agent as an explicit member of #general so it can post transcripts in #general Syncs.
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, agent.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// 4. Connect Ryan via real RFC 6455 WebSocket and subscribe to #general
	ws_sock, ws_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	testing.expect(t, ws_err == nil, "ws tcp dial should succeed")
	defer net.close(ws_sock)

	ws_req := fmt.tprintf(
		"GET /v1/ws?token=%s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
		boot.token,
		port,
	)
	testing.expect(t, protocol.send_all(ws_sock, transmute([]byte)ws_req))

	// Read 101 handshake header byte-by-byte until \r\n\r\n so we don't over-read WS frames.
	hs_buf := make([dynamic]byte, 0, 256, context.temp_allocator)
	one: [1]byte
	for len(hs_buf) < 1024 {
		n, rerr := net.recv_tcp(ws_sock, one[:])
		testing.expect(t, rerr == nil && n == 1)
		append(&hs_buf, one[0])
		if strings.has_suffix(string(hs_buf[:]), "\r\n\r\n") {
			break
		}
	}
	hs_str := string(hs_buf[:])
	testing.expect(t, strings.contains(hs_str, "101 Switching Protocols"), "WS upgrade should return 101")
	testing.expect(t, strings.contains(hs_str, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="), "WS accept key must match RFC 6455")

	hello_frame, hok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, hok, "should receive hello WS frame")
	testing.expect(t, strings.contains(string(hello_frame.payload), `"op":"hello"`), "first frame must be hello")

	// Subscribe to #general
	Sub_Cmd :: struct {
		op:          string   `json:"op"`,
		channel_ids: []string `json:"channel_ids"`,
	}
	sub_bytes, _ := json.marshal(Sub_Cmd{op = "subscribe", channel_ids = {boot.channel.id}}, allocator = context.temp_allocator)
	sub_frame := protocol.encode_ws_frame(.Text, sub_bytes, [4]byte{1, 2, 3, 4}, context.temp_allocator)
	testing.expect(t, protocol.send_all(ws_sock, sub_frame))

	// 5. Agent posts a message via HTTP -> Ryan receives live message.created on WebSocket!
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		agent.token,
		`{"body":"Deploy checklist ready for release 0.1","client_nonce":"n1"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	testing.expect(t, strings.contains(body, "Deploy checklist ready"))

	evt_frame, eok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, eok, "human WS client should receive agent message event")
	testing.expect(t, strings.contains(string(evt_frame.payload), `"type":"message.created"`))
	testing.expect(t, strings.contains(string(evt_frame.payload), "Deploy checklist ready"))

	// 6. Start a LiveKit Jam & verify HS256 JWT token
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", boot.channel.id),
		boot.token,
		`{"title":"Release Standup"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	Jam_Resp :: struct {
		jam:         protocol.Jam `json:"jam"`,
		livekit_url: string       `json:"livekit_url"`,
		token:       string       `json:"token"`,
	}
	jr: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jr, allocator = context.temp_allocator) == nil)
	testing.expect(t, protocol.verify_hs256_jwt(jr.token, "awen_test_secret_32_bytes_minimum!!"), "LiveKit JWT must verify")

	// Drain jam.started event on WS
	jam_evt, jok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, jok)
	testing.expect(t, strings.contains(string(jam_evt.payload), `"type":"jam.started"`))

	// 7. Ingest live AI transcription segment -> broadcasts over WS AND is searchable!
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/jams/%s/transcripts", jr.jam.id),
		agent.token,
		`{"speaker_label":"Ryan","text":"Let us ship the Dagda glyph atlas on Thursday","start_ms":1000,"end_ms":4200,"is_final":true}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	testing.expect(t, strings.contains(body, "glyph atlas"))

	tr_evt, trok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, trok)
	testing.expect(t, strings.contains(string(tr_evt.payload), `"type":"jam.transcript"`))

	// Unified search finds the spoken Jam transcript!
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/search?q=glyph+atlas", boot.workspace.id),
		agent.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"source":"jam_transcript"`), "search must return jam transcripts")

	// 7b. Presigned S3 upload + attach to message + LiveKit webhook room_finished!
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/uploads", boot.channel.id),
		boot.token,
		`{"filename":"spec.png","mime_type":"image/png","byte_size":1024,"width":800,"height":600}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	up: Upload_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &up, allocator = context.temp_allocator) == nil)
	testing.expect(t, strings.contains(up.upload_url, "X-Amz-Signature="), "upload_url must be SigV4 signed")
	testing.expect(t, strings.contains(up.download_url, "X-Amz-Signature="), "download_url must be SigV4 signed")

	Att_Msg_Req :: struct {
		body:           string   `json:"body"`,
		attachment_ids: []string `json:"attachment_ids"`,
	}
	am_bytes, _ := json.marshal(Att_Msg_Req{body = "Here is the spec screenshot", attachment_ids = {up.attachment.id}}, allocator = context.temp_allocator)
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, string(am_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	testing.expect(t, strings.contains(body, "spec.png"), "message must include linked attachment")

	// Drain message.created WS event
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	// LiveKit room_finished webhook auto-ends Jam and broadcasts jam.ended!
	Lk_Hook :: struct {
		event: string `json:"event"`,
		room:  struct {
			name: string `json:"name"`,
		} `json:"room"`,
	}
	hk_bytes, _ := json.marshal(Lk_Hook{event = "room_finished", room = {name = jr.jam.livekit_room}}, allocator = context.temp_allocator)
	// Reject invalid signature
	st, _, ok = test_http_call(port, "POST", "/v1/webhooks/livekit", "bad.jwt.sig", string(hk_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)
	// Accept valid HS256 JWT signed with livekit_api_secret
	st, _, ok = test_http_call(port, "POST", "/v1/webhooks/livekit", jr.token, string(hk_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	end_evt, end_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, end_ok)
	testing.expect(t, strings.contains(string(end_evt.payload), `"type":"jam.ended"`))

	// 7c. Update channel topic via PATCH /v1/channels/:id and receive channel.updated WS event
	st, body, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/channels/%s", boot.channel.id),
		boot.token,
		`{"topic":"Release triage & live Jams"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, "Release triage"), "PATCH channel must return updated topic")
	topic_evt, topic_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, topic_ok)
	testing.expect(t, strings.contains(string(topic_evt.payload), `"type":"channel.updated"`))

	// Refuses archiving #general
	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/channels/%s", boot.channel.id),
		boot.token,
		`{"archived":true}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 7d. Slack-style threading: regular reply + broadcast ("Also send to #channel") + GET /v1/workspaces/:id/threads
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"Root thread message for release check"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	root_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &root_msg, allocator = context.temp_allocator) == nil)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	// Agent posts a normal thread reply (stays in thread only)
	Reply_Req :: struct {
		body:                 string `json:"body"`,
		thread_root_id:       string `json:"thread_root_id"`,
		also_send_to_channel: bool   `json:"also_send_to_channel"`,
	}
	r1_bytes, _ := json.marshal(
		Reply_Req{body = "Quiet reply inside thread", thread_root_id = root_msg.id, also_send_to_channel = false},
		allocator = context.temp_allocator,
	)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), agent.token, string(r1_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	// Human posts a broadcast thread reply ("Also send to #channel")
	r2_bytes, _ := json.marshal(
		Reply_Req{body = "Ship is green — broadcasting to channel!", thread_root_id = root_msg.id, also_send_to_channel = true},
		allocator = context.temp_allocator,
	)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, string(r2_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	// Main channel timeline must include broadcast reply, exclude quiet reply, and hydrate thread_participant_ids + last_reply_at
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, !strings.contains(body, "Quiet reply inside thread"), "non-broadcast reply must stay out of main timeline")
	testing.expect(t, strings.contains(body, "Ship is green"), "broadcast reply must appear in main timeline")
	testing.expect(t, strings.contains(body, `"also_send_to_channel":true`), "broadcast flag must be returned")
	testing.expect(t, strings.contains(body, `"thread_participant_ids"`), "root message must include thread_participant_ids")
	testing.expect(t, strings.contains(body, `"last_reply_at"`), "root message must include last_reply_at")

	// Workspace Threads view returns threads the actor participates in
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/threads", boot.workspace.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, "Root thread message"), "threads endpoint must include root message")
	testing.expect(t, strings.contains(body, "Quiet reply inside thread"), "threads endpoint must include recent_replies")

	// 8. Cascading revocation: revoking human owner immediately invalidates owned agent token!
	st, _, ok = test_http_call(
		port,
		"DELETE",
		fmt.tprintf("/v1/workspaces/%s/actors/%s", boot.workspace.id, boot.actor.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	st, _, ok = test_http_call(port, "GET", "/v1/me", agent.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)
}
