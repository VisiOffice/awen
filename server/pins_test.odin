#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"

import "awen:protocol"

@(test)
test_channel_pins_members_and_files :: proc(t: ^testing.T) {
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
	st: int
	body: string
	ok: bool

	// 1. Bootstrap workspace + owner + spawn an agent
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"pins-co","workspace_name":"Pins Co","handle":"alice","display_name":"Alice"}`,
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
		`{"handle":"helper","display_name":"Helper Agent"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	// Connect Alice over WebSocket and subscribe to #general
	ws_sock, ws_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	testing.expect(t, ws_err == nil)
	defer net.close(ws_sock)

	ws_req := fmt.tprintf(
		"GET /v1/ws?token=%s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
		boot.token,
		port,
	)
	testing.expect(t, protocol.send_all(ws_sock, transmute([]byte)ws_req))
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
	_, hok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, hok)

	// 2. Upload two files & post two messages + a reaction on message 1
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/uploads", boot.channel.id),
		boot.token,
		`{"filename":"roadmap.png","mime_type":"image/png","byte_size":2048,"width":640,"height":480}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	up1: Upload_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &up1, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/uploads", boot.channel.id),
		agent.token,
		`{"filename":"design.pdf","mime_type":"application/pdf","byte_size":4096}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	up2: Upload_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &up2, allocator = context.temp_allocator) == nil)

	Msg_Req :: struct {
		body:           string   `json:"body"`,
		attachment_ids: []string `json:"attachment_ids"`,
	}
	m1_req, _ := json.marshal(Msg_Req{body = "Q3 roadmap screenshot", attachment_ids = {up1.attachment.id}}, allocator = context.temp_allocator)
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, string(m1_req))
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	msg1: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &msg1, allocator = context.temp_allocator) == nil)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/messages/%s/reactions", msg1.id),
		agent.token,
		`{"emoji":"🚀"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	m2_req, _ := json.marshal(Msg_Req{body = "Design doc attached", attachment_ids = {up2.attachment.id}}, allocator = context.temp_allocator)
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), agent.token, string(m2_req))
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	msg2: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &msg2, allocator = context.temp_allocator) == nil)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	// 3. Pin msg1 then msg2, verify WS channel.pin_added and hydrated GET /pins
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/pins/%s", boot.channel.id, msg1.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	testing.expect(t, strings.contains(body, "Q3 roadmap screenshot"))
	testing.expect(t, strings.contains(body, "roadmap.png"))

	pin_evt, pok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, pok)
	testing.expect(t, strings.contains(string(pin_evt.payload), `"type":"channel.pin_added"`))

	// Double-pin is idempotent (returns 200 without duplicate event)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/pins/%s", boot.channel.id, msg1.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/pins/%s", boot.channel.id, msg2.id), agent.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/pins", boot.channel.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	Pins_Resp :: struct {
		pins: []protocol.Pinned_Item `json:"pins"`,
	}
	pr: Pins_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &pr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(pr.pins), 2)
	// Newest pinned (msg2, higher seq) should come first
	testing.expect_value(t, pr.pins[0].message_id, msg2.id)
	testing.expect_value(t, pr.pins[1].message_id, msg1.id)
	testing.expect_value(t, len(pr.pins[1].message.attachments), 1)
	testing.expect(t, strings.contains(pr.pins[1].message.attachments[0].download_url, "X-Amz-Signature="), "pinned attachment needs presigned url")
	testing.expect_value(t, len(pr.pins[1].message.reactions), 1)
	testing.expect_value(t, pr.pins[1].message.reactions[0].emoji, "🚀")

	// 4. Unpin msg1 and verify WS channel.pin_removed
	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/channels/%s/pins/%s", boot.channel.id, msg1.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	unpin_evt, upok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, upok)
	testing.expect(t, strings.contains(string(unpin_evt.payload), `"type":"channel.pin_removed"`))

	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/pins", boot.channel.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	pr2: Pins_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &pr2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(pr2.pins), 1)
	testing.expect_value(t, pr2.pins[0].message_id, msg2.id)

	// 5. GET /v1/channels/:id/files returns channel attachments with fresh presigned URLs
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/files", boot.channel.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	Files_Resp :: struct {
		files: []protocol.Attachment `json:"files"`,
	}
	fr: Files_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &fr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(fr.files), 2)
	for f in fr.files {
		testing.expect(t, strings.contains(f.download_url, "X-Amz-Signature="), "channel file must include fresh presigned download_url")
	}

	// Soft-deleting msg2 omits its attachment from GET /files AND its pin from GET /pins
	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/messages/%s", msg2.id), agent.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	// Cannot pin a deleted message
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/pins/%s", boot.channel.id, msg2.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/files", boot.channel.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	fr2: Files_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &fr2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(fr2.files), 1)
	testing.expect_value(t, fr2.files[0].filename, "roadmap.png")

	// 6. GET /v1/channels/:id/members on public channel returns all active workspace actors
	Members_Resp :: struct {
		members: []protocol.Channel_Member_Info `json:"members"`,
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/members", boot.channel.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	pub_m: Members_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &pub_m, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(pub_m.members), 2)
	testing.expect_value(t, pub_m.members[0].role, "owner")
	testing.expect_value(t, pub_m.members[0].actor.id, boot.actor.id)

	// Public channel refuses DELETE member
	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/channels/%s/members/%s", boot.channel.id, agent.actor.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 7. Private channel: GET members, add agent, DELETE member -> broadcasts channel.member_removed & revokes access
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"name":"ops-private","kind":"private","topic":"Secret ops"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	priv_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_ch, allocator = context.temp_allocator) == nil)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	// Initially only Alice is in private channel
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/members", priv_ch.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	pm1: Members_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &pm1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(pm1.members), 1)
	testing.expect_value(t, pm1.members[0].actor.id, boot.actor.id)

	// Add agent to private channel
	Add_Mem :: struct {
		actor_id: string `json:"actor_id"`,
		role:     string `json:"role"`,
	}
	am_bytes, _ := json.marshal(Add_Mem{actor_id = agent.actor.id, role = "member"}, allocator = context.temp_allocator)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/members", priv_ch.id), boot.token, string(am_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	// Now both Alice and Helper Agent are members
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/members", priv_ch.id), agent.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	pm2: Members_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &pm2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(pm2.members), 2)

	// Remove agent from private channel
	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/channels/%s/members/%s", priv_ch.id, agent.actor.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	rem_evt, rok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, rok)
	testing.expect(t, strings.contains(string(rem_evt.payload), `"type":"channel.member_removed"`))

	// Agent can no longer access private channel
	st, _, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/members", priv_ch.id), agent.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	// Alice sees only herself remaining
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/members", priv_ch.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	pm3: Members_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &pm3, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(pm3.members), 1)
}
