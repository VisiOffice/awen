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
stars_http_call :: proc(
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

@(private)
stars_contains :: proc(ids: []string, target: string) -> bool {
	for id in ids {
		if id == target {
			return true
		}
	}
	return false
}

@(test)
test_channel_stars_crud_and_access_control :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	// 1. Bootstrap workspace + human actor (alice) + agent actor (bob)
	st, body, ok := stars_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"stars-co","workspace_name":"Stars Co","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = stars_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"bob","display_name":"Bob Agent"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	bob: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &bob, allocator = context.temp_allocator) == nil)

	// Create a DM between Alice and Bob
	Dm_Req :: struct {
		participant_actor_ids: []string `json:"participant_actor_ids"`,
	}
	dm_req_bytes, _ := json.marshal(Dm_Req{participant_actor_ids = {bob.actor.id}}, allocator = context.temp_allocator)
	st, body, ok = stars_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/dms", boot.workspace.id),
		boot.token,
		string(dm_req_bytes),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	dm_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &dm_ch, allocator = context.temp_allocator) == nil)

	// Create a private channel owned by Alice (Bob is NOT a member)
	st, body, ok = stars_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"name":"exec-only","kind":"private","topic":"Secret"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	priv_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_ch, allocator = context.temp_allocator) == nil)

	Stars_List_Resp :: struct {
		channel_ids: []string `json:"channel_ids"`,
	}
	Star_Toggle_Resp :: struct {
		channel_id: string `json:"channel_id"`,
		starred:    bool   `json:"starred"`,
	}

	// 2. Initial GET /v1/me/stars returns empty array []
	st, body, ok = stars_http_call(port, "GET", "/v1/me/stars", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect_value(t, body, `{"channel_ids":[]}`)

	// 3. Star the public channel (#general)
	pub_ch_id := boot.channel.id
	st, body, ok = stars_http_call(port, "POST", fmt.tprintf("/v1/me/stars/%s", pub_ch_id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	toggle_resp: Star_Toggle_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &toggle_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, toggle_resp.channel_id, pub_ch_id)
	testing.expect_value(t, toggle_resp.starred, true)

	// 4. Star the DM channel
	st, body, ok = stars_http_call(port, "POST", fmt.tprintf("/v1/me/stars/%s", dm_ch.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	toggle_resp = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &toggle_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, toggle_resp.channel_id, dm_ch.id)
	testing.expect_value(t, toggle_resp.starred, true)

	// 5. GET /v1/me/stars returns both public channel and DM for Alice, empty for Bob
	st, body, ok = stars_http_call(port, "GET", "/v1/me/stars", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	list_resp: Stars_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &list_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(list_resp.channel_ids), 2)
	testing.expect(t, stars_contains(list_resp.channel_ids, pub_ch_id))
	testing.expect(t, stars_contains(list_resp.channel_ids, dm_ch.id))

	st, body, ok = stars_http_call(port, "GET", "/v1/me/stars", bob.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect_value(t, body, `{"channel_ids":[]}`)

	// 6. Access control: Bob cannot star Alice's private channel -> 404
	st, _, ok = stars_http_call(port, "POST", fmt.tprintf("/v1/me/stars/%s", priv_ch.id), bob.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	// Nonexistent channel -> 404
	st, _, ok = stars_http_call(port, "POST", "/v1/me/stars/ch_does_not_exist", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	// Verify workspace inference for /v1/me/stars/:channel_id
	inferred_ws := infer_workspace_from_path(srv, {"v1", "me", "stars", pub_ch_id})
	testing.expect_value(t, inferred_ws, boot.workspace.id)

	// 7. Unstar public channel via DELETE /v1/me/stars/:channel_id
	st, body, ok = stars_http_call(port, "DELETE", fmt.tprintf("/v1/me/stars/%s", pub_ch_id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	toggle_resp = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &toggle_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, toggle_resp.channel_id, pub_ch_id)
	testing.expect_value(t, toggle_resp.starred, false)

	// Verify GET /v1/me/stars now only contains the DM
	st, body, ok = stars_http_call(port, "GET", "/v1/me/stars", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	list_resp = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &list_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(list_resp.channel_ids), 1)
	testing.expect_value(t, list_resp.channel_ids[0], dm_ch.id)

	// Unstarring again is idempotent and returns 200 with starred: false
	st, body, ok = stars_http_call(port, "DELETE", fmt.tprintf("/v1/me/stars/%s", pub_ch_id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	toggle_resp = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &toggle_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, toggle_resp.channel_id, pub_ch_id)
	testing.expect_value(t, toggle_resp.starred, false)
}
