#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"

import "awen:protocol"

// Minimal in-memory S3 stand-in: PUT stores the body under the request path, GET
// returns it, DELETE removes it. Presigned query strings are ignored.
@(private = "file")
Mock_S3 :: struct {
	mu:          sync.Mutex,
	objects:     map[string]string,
	deletes:     int,
	listen_sock: net.TCP_Socket,
	bound_port:  int,
	running:     bool,
	thr:         ^thread.Thread,
}

@(private = "file")
mock_s3_loop :: proc(m: ^Mock_S3) {
	for sync.atomic_load(&m.running) {
		sock, _, err := net.accept_tcp(m.listen_sock)
		if err != nil {
			if !sync.atomic_load(&m.running) {
				break
			}
			continue
		}
		mock_s3_handle(m, sock)
		net.close(sock)
	}
}

@(private = "file")
mock_s3_handle :: proc(m: ^Mock_S3, sock: net.TCP_Socket) {
	defer free_all(context.temp_allocator)
	req, ok := read_http_request(sock)
	if !ok {
		return
	}
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	switch req.method {
	case "PUT":
		m.objects[strings.clone(req.path)] = strings.clone(req.body)
		write_http_response(sock, Http_Response{status = 200, body = ""})
	case "GET":
		if body, found := m.objects[req.path]; found {
			write_http_response(sock, Http_Response{status = 200, content_type = "application/octet-stream", body = body})
		} else {
			write_http_response(sock, Http_Response{status = 404, body = "NoSuchKey"})
		}
	case "DELETE":
		if req.path in m.objects {
			k, v := delete_key(&m.objects, req.path)
			delete(k)
			delete(v)
		}
		m.deletes += 1
		write_http_response(sock, Http_Response{status = 204, body = ""})
	case:
		write_http_response(sock, Http_Response{status = 400, body = ""})
	}
}

@(private = "file")
mock_s3_start :: proc(m: ^Mock_S3) -> bool {
	sock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if lerr != nil {
		return false
	}
	bound, berr := net.bound_endpoint(sock)
	if berr != nil {
		net.close(sock)
		return false
	}
	m.listen_sock = sock
	m.bound_port = bound.port
	m.running = true
	m.thr = thread.create_and_start_with_poly_data(m, mock_s3_loop)
	return true
}

@(private = "file")
mock_s3_stop :: proc(m: ^Mock_S3) {
	sync.atomic_store(&m.running, false)
	_ = net.shutdown(m.listen_sock, .Both)
	net.close(m.listen_sock)
	if m.thr != nil {
		thread.join(m.thr)
		thread.destroy(m.thr)
		m.thr = nil
	}
	for k, v in m.objects {
		delete(k)
		delete(v)
	}
	delete(m.objects)
}

@(private = "file")
TINY_PNG := [?]u8{
	0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A,
	0x00, 0x00, 0x00, 0x0D, 'I', 'H', 'D', 'R', 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
	0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89,
}

@(private = "file")
TINY_GIF := [?]u8{'G', 'I', 'F', '8', '9', 'a', 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, ';'}

@(test)
test_sniff_avatar_image_by_magic_bytes :: proc(t: ^testing.T) {
	mime, ok := sniff_avatar_image(TINY_PNG[:])
	testing.expect(t, ok)
	testing.expect_value(t, mime, "image/png")

	mime, ok = sniff_avatar_image({0xFF, 0xD8, 0xFF, 0xE0, 0x00})
	testing.expect_value(t, mime, "image/jpeg")

	mime, ok = sniff_avatar_image(TINY_GIF[:])
	testing.expect_value(t, mime, "image/gif")

	webp := [?]u8{'R', 'I', 'F', 'F', 0x10, 0x00, 0x00, 0x00, 'W', 'E', 'B', 'P', 'V', 'P', '8', ' '}
	mime, ok = sniff_avatar_image(webp[:])
	testing.expect_value(t, mime, "image/webp")

	// SVG, HTML and truncated headers are refused whatever they claim to be.
	_, ok = sniff_avatar_image(transmute([]byte)string(`<svg xmlns="http://www.w3.org/2000/svg"/>`))
	testing.expect(t, !ok)
	_, ok = sniff_avatar_image(transmute([]byte)string("<html>"))
	testing.expect(t, !ok)
	_, ok = sniff_avatar_image({0x89, 'P', 'N'})
	testing.expect(t, !ok)
	_, ok = sniff_avatar_image(nil)
	testing.expect(t, !ok)
}

@(test)
test_parse_avatar_url_path :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	url := avatar_url_path("ws_1", "act_1", "avt_1")
	testing.expect_value(t, url, "/v1/workspaces/ws_1/avatars/act_1/avt_1")
	ws, actor_id, avatar_id, ok := parse_avatar_url_path(url)
	testing.expect(t, ok)
	testing.expect_value(t, ws, "ws_1")
	testing.expect_value(t, actor_id, "act_1")
	testing.expect_value(t, avatar_id, "avt_1")
	testing.expect_value(t, avatar_object_key(ws, actor_id, avatar_id), "ws_1/avatars/act_1/avt_1")

	_, _, _, ok = parse_avatar_url_path("https://example.com/face.png")
	testing.expect(t, !ok)
	_, _, _, ok = parse_avatar_url_path("/v1/workspaces/ws_1/emoji/x/y")
	testing.expect(t, !ok)
	_, _, _, ok = parse_avatar_url_path("")
	testing.expect(t, !ok)
}

@(test)
test_profile_picture_upload_serve_replace_and_remove :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s3 := new(Mock_S3)
	defer free(s3)
	testing.expect(t, mock_s3_start(s3))
	defer mock_s3_stop(s3)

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
			s3                 = protocol.S3_Config{
				endpoint   = fmt.tprintf("http://127.0.0.1:%d", s3.bound_port),
				bucket     = "awen-test",
				region     = "us-east-1",
				access_key = "test_access",
				secret_key = "test_secret",
			},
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
		`{"slug":"avatar-co","workspace_name":"Avatar Co","handle":"alex","display_name":"Alex Example"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)
	ws_id := boot.workspace.id

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/agents", ws_id), boot.token, `{"handle":"helper","display_name":"Helper"}`)
	testing.expect_value(t, st, 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	// Watch the workspace event stream for actor.updated.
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

	my_avatar := fmt.tprintf("/v1/workspaces/%s/me/avatar", ws_id)

	// Not an image (the header claims PNG, the bytes say otherwise): refused.
	st, _, _ = test_http_call(port, "PUT", my_avatar, boot.token, `<svg xmlns="http://www.w3.org/2000/svg"/>`)
	testing.expect_value(t, st, 400)
	st, _, _ = test_http_call(port, "PUT", my_avatar, boot.token, "")
	testing.expect_value(t, st, 400)
	// No auth.
	st, _, _ = test_http_call(port, "PUT", my_avatar, "", string(TINY_PNG[:]))
	testing.expect_value(t, st, 401)

	// Upload a PNG.
	st, body, ok = test_http_call(port, "PUT", my_avatar, boot.token, string(TINY_PNG[:]))
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	updated: protocol.Actor
	testing.expect(t, json.unmarshal(transmute([]byte)body, &updated, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, updated.id, boot.actor.id)
	first_url := updated.avatar_url
	testing.expect(t, strings.has_prefix(first_url, fmt.tprintf("/v1/workspaces/%s/avatars/%s/avt_", ws_id, boot.actor.id)))

	evt1, e1ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, e1ok)
	testing.expect(t, strings.contains(string(evt1.payload), `"type":"actor.updated"`))
	testing.expect(t, strings.contains(string(evt1.payload), first_url))

	// The picture is in the bucket and served back to a workspace member.
	{
		sync.mutex_lock(&s3.mu)
		testing.expect_value(t, len(s3.objects), 1)
		sync.mutex_unlock(&s3.mu)
	}
	st, body, ok = test_http_call(port, "GET", first_url, agent.token, "")
	testing.expect_value(t, st, 200)
	testing.expect_value(t, body, string(TINY_PNG[:]))

	// The actor list carries it.
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/actors", ws_id), boot.token, "")
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, first_url))

	// Someone in another workspace can't load it.
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"other-co","workspace_name":"Other Co","handle":"sam","display_name":"Sam Example"}`,
	)
	testing.expect_value(t, st, 201)
	other: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &other, allocator = context.temp_allocator) == nil)
	st, _, _ = test_http_call(port, "GET", first_url, other.token, "")
	testing.expect(t, st == 403 || st == 404)
	st, _, _ = test_http_call(port, "GET", first_url, "", "")
	testing.expect_value(t, st, 401)

	// Replace it with a GIF: new URL, the old one stops being served and its object is deleted.
	st, body, ok = test_http_call(port, "PUT", my_avatar, boot.token, string(TINY_GIF[:]))
	testing.expect_value(t, st, 200)
	updated = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &updated, allocator = context.temp_allocator) == nil)
	second_url := updated.avatar_url
	testing.expect(t, second_url != first_url)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)
	st, _, _ = test_http_call(port, "GET", first_url, boot.token, "")
	testing.expect_value(t, st, 404)
	st, body, _ = test_http_call(port, "GET", second_url, boot.token, "")
	testing.expect_value(t, st, 200)
	testing.expect_value(t, body, string(TINY_GIF[:]))
	{
		sync.mutex_lock(&s3.mu)
		testing.expect_value(t, len(s3.objects), 1)
		testing.expect_value(t, s3.deletes, 1)
		sync.mutex_unlock(&s3.mu)
	}

	// The agent (not an admin) cannot remove someone else's picture.
	st, _, _ = test_http_call(port, "DELETE", fmt.tprintf("/v1/workspaces/%s/actors/%s/avatar", ws_id, boot.actor.id), agent.token, "")
	testing.expect_value(t, st, 403)

	// The agent can set its own, and the workspace owner can remove it.
	st, body, _ = test_http_call(port, "PUT", my_avatar, agent.token, string(TINY_PNG[:]))
	testing.expect_value(t, st, 200)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)
	st, body, _ = test_http_call(port, "DELETE", fmt.tprintf("/v1/workspaces/%s/actors/%s/avatar", ws_id, agent.actor.id), boot.token, "")
	testing.expect_value(t, st, 200)
	updated = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &updated, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, updated.id, agent.actor.id)
	testing.expect_value(t, updated.avatar_url, "")
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	// Remove my own.
	st, body, _ = test_http_call(port, "DELETE", my_avatar, boot.token, "")
	testing.expect_value(t, st, 200)
	updated = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &updated, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, updated.avatar_url, "")
	evt_rm, rmok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, rmok)
	testing.expect(t, strings.contains(string(evt_rm.payload), `"type":"actor.updated"`))
	st, _, _ = test_http_call(port, "GET", second_url, boot.token, "")
	testing.expect_value(t, st, 404)
	{
		sync.mutex_lock(&s3.mu)
		testing.expect_value(t, len(s3.objects), 0)
		sync.mutex_unlock(&s3.mu)
	}
}

@(test)
test_profile_picture_storage_unreachable :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// A port nothing listens on, so the bucket write fails.
	probe, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	bound, _ := net.bound_endpoint(probe)
	net.close(probe)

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
			s3                 = protocol.S3_Config{endpoint = fmt.tprintf("http://127.0.0.1:%d", bound.port), bucket = "awen-test", region = "us-east-1", access_key = "a", secret_key = "b"},
		},
	)
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	st, body, _ := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"nos3-co","workspace_name":"No S3 Co","handle":"alex","display_name":"Alex Example"}`,
	)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, _, _ = test_http_call(port, "PUT", fmt.tprintf("/v1/workspaces/%s/me/avatar", boot.workspace.id), boot.token, string(TINY_PNG[:]))
	testing.expect_value(t, st, 502)

	// The actor is unchanged.
	st, body, _ = test_http_call(port, "GET", "/v1/me", boot.token, "")
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"avatar_url":""`))
}
