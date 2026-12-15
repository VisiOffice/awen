#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"

import "awen:protocol"

@(test)
test_custom_workspace_emoji_crud_validation_and_events :: proc(t: ^testing.T) {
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
		`{"slug":"emoji-co","workspace_name":"Emoji Co","handle":"alice","display_name":"Alice"}`,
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
		`{"handle":"bot","display_name":"Helper Bot"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	// Connect Alice over WebSocket to verify workspace.emoji_added / workspace.emoji_removed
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

	Emoji_List_Resp :: struct {
		emoji: []protocol.Custom_Emoji `json:"emoji"`,
	}

	// 2. Empty list initially
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/emoji", boot.workspace.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	empty_list: Emoji_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &empty_list, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(empty_list.emoji), 0)

	// 3. Create custom emoji via direct data:image/png URI (with normalization of :Ship_It:)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/emoji", boot.workspace.id),
		boot.token,
		`{"shortcode":":Ship_It:","image_url":"data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	created1: Create_Emoji_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &created1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, created1.emoji.shortcode, "ship_it")
	testing.expect_value(t, created1.emoji.created_by, boot.actor.id)
	testing.expect(t, strings.has_prefix(created1.emoji.image_url, "data:image/png;base64,"))
	testing.expect_value(t, created1.upload_url, "")

	add_evt1, ae1_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, ae1_ok)
	testing.expect(t, strings.contains(string(add_evt1.payload), `"type":"workspace.emoji_added"`))
	testing.expect(t, strings.contains(string(add_evt1.payload), `ship_it`))

	// 4. Create custom emoji via S3 presigned upload (by agent)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/emoji", boot.workspace.id),
		agent.token,
		`{"shortcode":"party-parrot","filename":"parrot.gif","mime_type":"image/gif","byte_size":4096}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	created2: Create_Emoji_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &created2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, created2.emoji.shortcode, "party-parrot")
	testing.expect(t, created2.emoji.object_key != "")
	testing.expect(t, strings.contains(created2.upload_url, "X-Amz-Signature="), "S3 emoji must return presigned upload_url")
	testing.expect(t, strings.contains(created2.emoji.image_url, "X-Amz-Signature="), "S3 emoji must return presigned image_url")

	add_evt2, ae2_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, ae2_ok)
	testing.expect(t, strings.contains(string(add_evt2.payload), `"type":"workspace.emoji_added"`))

	// 5. GET /v1/workspaces/:id/emoji lists both sorted alphabetically with fresh presigned URL for S3 emoji
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/emoji", boot.workspace.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	list_res: Emoji_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &list_res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(list_res.emoji), 2)
	testing.expect_value(t, list_res.emoji[0].shortcode, "party-parrot")
	testing.expect(t, strings.contains(list_res.emoji[0].image_url, "X-Amz-Signature="))
	testing.expect_value(t, list_res.emoji[1].shortcode, "ship_it")
	testing.expect(t, strings.has_prefix(list_res.emoji[1].image_url, "data:image/png;base64,"))

	// 6. Duplicate shortcode -> 409
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/emoji", boot.workspace.id),
		boot.token,
		`{"shortcode":"SHIP_IT","image_url":"https://example.com/shipit.png"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 409)

	// 7. Invalid shortcode validation -> 400
	invalid_payloads := []string{
		`{"shortcode":"a","image_url":"https://example.com/a.png"}`,
		`{"shortcode":"bad emoji!","image_url":"https://example.com/a.png"}`,
		`{"shortcode":"dot.not.allowed","image_url":"https://example.com/a.png"}`,
		`{"shortcode":"abcdefghijklmnopqrstuvwxyz0123456","image_url":"https://example.com/a.png"}`,
		`{"shortcode":"no_image"}`,
		`{"shortcode":"bad_scheme","image_url":"javascript:alert(1)"}`,
	}
	for payload in invalid_payloads {
		st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/emoji", boot.workspace.id), boot.token, payload)
		testing.expect(t, ok)
		testing.expect_value(t, st, 400)
	}

	// Oversized data URI (> 128 KB) -> 400
	big_data := strings.repeat("A", MAX_CUSTOM_EMOJI_DATA_URL_BYTES + 16, context.temp_allocator)
	big_req := fmt.tprintf(`{"shortcode":"too_big","image_url":"data:image/png;base64,%s"}`, big_data)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/emoji", boot.workspace.id), boot.token, big_req)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 8. Permissions on DELETE: agent cannot delete owner's emoji -> 403
	st, _, ok = test_http_call(
		port,
		"DELETE",
		fmt.tprintf("/v1/workspaces/%s/emoji/ship_it", boot.workspace.id),
		agent.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Workspace owner CAN delete agent's emoji -> 200 + workspace.emoji_removed
	st, body, ok = test_http_call(
		port,
		"DELETE",
		fmt.tprintf("/v1/workspaces/%s/emoji/party-parrot", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"shortcode":"party-parrot"`))

	rem_evt1, re1_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, re1_ok)
	testing.expect(t, strings.contains(string(rem_evt1.payload), `"type":"workspace.emoji_removed"`))
	testing.expect(t, strings.contains(string(rem_evt1.payload), `party-parrot`))

	// Creator deletes own emoji -> 200 + workspace.emoji_removed
	st, _, ok = test_http_call(
		port,
		"DELETE",
		fmt.tprintf("/v1/workspaces/%s/emoji/ship_it", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	rem_evt2, re2_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, re2_ok)
	testing.expect(t, strings.contains(string(rem_evt2.payload), `"type":"workspace.emoji_removed"`))

	// Deleting again returns 404
	st, _, ok = test_http_call(
		port,
		"DELETE",
		fmt.tprintf("/v1/workspaces/%s/emoji/ship_it", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	// List is now empty again
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/emoji", boot.workspace.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	after_list: Emoji_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &after_list, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(after_list.emoji), 0)
}
