#+test
package cli

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "awen:protocol"

@(private = "file")
Mock_Captured_Req :: struct {
	request_line: string,
	raw:          string,
}

@(private = "file")
Mock_Http_Server :: struct {
	listen_sock: net.TCP_Socket,
	port:        int,
	running:     bool,
	stall:       bool,
	allocator:   runtime.Allocator,
	mu:          sync.Mutex,
	reqs:        [dynamic]Mock_Captured_Req,
	thr:         ^thread.Thread,
}

@(private = "file")
mock_server_loop :: proc(m: ^Mock_Http_Server) {
	defer free_all(context.temp_allocator)
	for sync.atomic_load(&m.running) {
		sock, _, err := net.accept_tcp(m.listen_sock)
		if err != nil {
			if !sync.atomic_load(&m.running) {
				break
			}
			continue
		}

		if m.stall {
			// Hold connection open until server stops or client disconnects.
			_ = net.set_option(sock, .Receive_Timeout, 50 * time.Millisecond)
			buf: [256]byte
			for sync.atomic_load(&m.running) {
				n, rerr := net.recv_tcp(sock, buf[:])
				if rerr == .Timeout || rerr == .Would_Block {
					continue
				}
				if rerr != nil || n <= 0 {
					break
				}
			}
			net.close(sock)
			continue
		}

		_ = net.set_option(sock, .Receive_Timeout, 500 * time.Millisecond)
		raw := make([dynamic]byte, 0, 1024, context.temp_allocator)
		tmp: [1024]byte
		for {
			n, rerr := net.recv_tcp(sock, tmp[:])
			if n > 0 {
				append(&raw, ..tmp[:n])
				text := string(raw[:])
				if sep := strings.index(text, "\r\n\r\n"); sep >= 0 {
					// Check if we have full body based on Content-Length (simple parse)
					break
				}
			}
			if rerr != nil || n <= 0 {
				break
			}
		}
		text := string(raw[:])
		line := text
		if nl := strings.index(text, "\r\n"); nl >= 0 {
			line = text[:nl]
		}
		sync.mutex_lock(&m.mu)
		append(
			&m.reqs,
			Mock_Captured_Req{
				request_line = strings.clone(line, m.allocator),
				raw          = strings.clone(text, m.allocator),
			},
		)
		sync.mutex_unlock(&m.mu)

		resp := "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}"
		_ = protocol.send_all(sock, transmute([]byte)resp)
		net.close(sock)
	}
}

@(private = "file")
mock_server_start :: proc(stall := false) -> (^Mock_Http_Server, bool) {
	sock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if lerr != nil {
		return nil, false
	}
	bound, berr := net.bound_endpoint(sock)
	if berr != nil {
		net.close(sock)
		return nil, false
	}
	m := new(Mock_Http_Server)
	m.listen_sock = sock
	m.port = bound.port
	m.running = true
	m.stall = stall
	m.allocator = context.allocator
	m.reqs = make([dynamic]Mock_Captured_Req, m.allocator)
	m.thr = thread.create_and_start_with_poly_data(m, mock_server_loop)
	return m, true
}

@(private = "file")
mock_server_stop :: proc(m: ^Mock_Http_Server) {
	if m == nil {
		return
	}
	sync.atomic_store(&m.running, false)
	_ = net.shutdown(m.listen_sock, .Both)
	net.close(m.listen_sock)
	if m.thr != nil {
		thread.join(m.thr)
		thread.destroy(m.thr)
	}
	sync.mutex_lock(&m.mu)
	for r in m.reqs {
		delete(r.request_line, m.allocator)
		delete(r.raw, m.allocator)
	}
	delete(m.reqs)
	sync.mutex_unlock(&m.mu)
	free(m, m.allocator)
}

@(test)
test_url_encode_path_segment_and_http_smuggling :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	testing.expect_value(t, url_encode_path_segment("ch_123-abc_XYZ.~"), "ch_123-abc_XYZ.~")
	testing.expect_value(t, url_encode_path_segment("."), "%2E")
	testing.expect_value(t, url_encode_path_segment(".."), "%2E%2E")
	testing.expect_value(t, url_encode_path_segment("../admin/secret"), "..%2Fadmin%2Fsecret")
	testing.expect_value(t, url_encode_path_segment("ch_1?foo=bar#frag"), "ch_1%3Ffoo%3Dbar%23frag")
	testing.expect_value(t, url_encode_path_segment("ch 1%2F"), "ch%201%252F")

	smuggle := "ch_1 HTTP/1.1\r\nX-Injected: 1\r\n\r\nGET /evil"
	encoded := url_encode_path_segment(smuggle)
	testing.expect(t, !strings.contains(encoded, "\r"), "CR must be percent-encoded")
	testing.expect(t, !strings.contains(encoded, "\n"), "LF must be percent-encoded")
	testing.expect(t, !strings.contains(encoded, " "), "space must be percent-encoded")
	testing.expect(t, !strings.contains(encoded, "/"), "slash must be percent-encoded")
	testing.expect(t, strings.contains(encoded, "%0D%0A"), "CRLF should be encoded as %0D%0A")

	// Defense-in-depth path validator
	testing.expect(t, is_safe_http_path("/v1/channels/ch_1/messages"))
	testing.expect(t, !is_safe_http_path(""))
	testing.expect(t, !is_safe_http_path("v1/channels/ch_1"))
	testing.expect(t, !is_safe_http_path("/v1/channels/ch_1 HTTP/1.1\r\nHost: evil"))
	testing.expect(t, !is_safe_http_path("/v1/channels/ch_1\nEvil: 1"))

	// Sanitizer strips C0 and C1 control characters
	testing.expect_value(t, sanitize_client_header("  \x01\u0080Claude\u009f Code\r\n "), "Claude Code")

	// Wire-level verification across all path-interpolating MCP tools
	mock, mok := mock_server_start(false)
	testing.expect(t, mok)
	defer mock_server_stop(mock)

	c := Client{
		host  = "127.0.0.1",
		port  = mock.port,
		token = "awen_agt_test",
	}

	evil_id := "../evil?a=1#b HTTP/1.1\r\nX-Smuggled: yes"
	expected_seg := url_encode_path_segment(evil_id)

	Tool_Case :: struct {
		tool:          string,
		args:          [][2]string,
		expected_line: string,
	}

	cases := []Tool_Case{
		{
			tool          = "awen_reply",
			args          = {{"channel_id", evil_id}, {"thread_root_id", "msg_1"}, {"body", "hi"}},
			expected_line = fmt.tprintf("POST /v1/channels/%s/messages HTTP/1.1", expected_seg),
		},
		{
			tool          = "awen_ack_trigger",
			args          = {{"id", evil_id}, {"result", "done"}},
			expected_line = fmt.tprintf("POST /v1/agents/me/triggers/%s/ack HTTP/1.1", expected_seg),
		},
		{
			tool          = "awen_list_channels",
			args          = {{"workspace_id", evil_id}},
			expected_line = fmt.tprintf("GET /v1/workspaces/%s/channels HTTP/1.1", expected_seg),
		},
		{
			tool          = "awen_read_messages",
			args          = {{"channel_id", evil_id}, {"thread_root_id", "root\r\nX-Bad: 1"}},
			expected_line = fmt.tprintf(
				"GET /v1/channels/%s/messages?thread_root_id=%s HTTP/1.1",
				expected_seg,
				url_encode_query("root\r\nX-Bad: 1"),
			),
		},
		{
			tool          = "awen_send_message",
			args          = {{"channel_id", evil_id}, {"body", "hello"}},
			expected_line = fmt.tprintf("POST /v1/channels/%s/messages HTTP/1.1", expected_seg),
		},
		{
			tool          = "awen_search",
			args          = {{"workspace_id", evil_id}, {"query", "a b\r\nx"}, {"channel_id", "c/d\r\nx"}},
			expected_line = fmt.tprintf(
				"GET /v1/workspaces/%s/search?q=%s&channel_id=%s HTTP/1.1",
				expected_seg,
				url_encode_query("a b\r\nx"),
				url_encode_query("c/d\r\nx"),
			),
		},
		{
			tool          = "awen_start_jam",
			args          = {{"channel_id", evil_id}, {"title", "Sync"}},
			expected_line = fmt.tprintf("POST /v1/channels/%s/jams HTTP/1.1", expected_seg),
		},
		{
			tool          = "awen_get_jam_transcripts",
			args          = {{"jam_id", evil_id}},
			expected_line = fmt.tprintf("GET /v1/jams/%s/transcripts HTTP/1.1", expected_seg),
		},
	}

	for tc, idx in cases {
		args_obj := make(json.Object, len(tc.args), context.temp_allocator)
		for kv in tc.args {
			args_obj[kv[0]] = kv[1]
		}

		_, is_err, cancelled := execute_mcp_tool_cancellable(c, tc.tool, args_obj, nil)
		testing.expect(t, !is_err, fmt.tprintf("tool %s unexpectedly errored", tc.tool))
		testing.expect(t, !cancelled)

		sync.mutex_lock(&mock.mu)
		testing.expect(t, len(mock.reqs) > idx, fmt.tprintf("missing captured request for %s", tc.tool))
		if len(mock.reqs) > idx {
			req := mock.reqs[idx]
			testing.expect_value(t, req.request_line, tc.expected_line)
			testing.expect(t, !strings.contains(req.raw, "\r\nX-Smuggled:"), "smuggled header must not appear")
		}
		sync.mutex_unlock(&mock.mu)
	}
}

@(test)
test_mcp_awen_client_name_precedence_and_shutdown_clear :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	mock, mok := mock_server_start(false)
	testing.expect(t, mok)
	defer mock_server_stop(mock)

	// Redirect MCP stdout to /dev/null so test output stays clean.
	r_pipe, w_pipe, perr := os.pipe()
	testing.expect(t, perr == nil)
	defer os.close(r_pipe)
	defer os.close(w_pipe)

	// Case 1: AWEN_CLIENT_NAME is set -> overrides MCP clientInfo.name on initialize.
	{
		c := Client{
			host        = "127.0.0.1",
			port        = mock.port,
			token       = "awen_agt_test",
			client_name = "Custom Env Client",
		}
		srv: Mcp_Server
		mcp_server_init(&srv, c)
		srv.out_file = w_pipe
		defer mcp_server_destroy(&srv)

		mcp_handle_line_async(
			&srv,
			`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","clientInfo":{"name":"Claude Code"}}}`,
		)

		testing.expect_value(t, srv.client_name, "Custom Env Client")
		testing.expect(t, srv.client_name_from_env)
		testing.expect(t, srv.client_identity_reported)

		mcp_shutdown_and_drain(&srv)

		sync.mutex_lock(&mock.mu)
		testing.expect_value(t, len(mock.reqs), 2)
		if len(mock.reqs) >= 2 {
			testing.expect_value(t, mock.reqs[0].request_line, "POST /v1/agents/me/client HTTP/1.1")
			testing.expect(t, strings.contains(mock.reqs[0].raw, "X-Awen-Client: Custom Env Client\r\n"))
			testing.expect(t, strings.contains(mock.reqs[0].raw, `"client_name":"Custom Env Client"`))

			testing.expect_value(t, mock.reqs[1].request_line, "DELETE /v1/agents/me/client HTTP/1.1")
			testing.expect(
				t,
				!strings.contains(mock.reqs[1].raw, "X-Awen-Client:"),
				"DELETE on shutdown must not send X-Awen-Client header",
			)
		}
		sync.mutex_unlock(&mock.mu)
	}

	// Case 2: AWEN_CLIENT_NAME is empty -> clientInfo.name is adopted and cleared on shutdown.
	{
		c := Client{
			host        = "127.0.0.1",
			port        = mock.port,
			token       = "awen_agt_test",
			client_name = "",
		}
		srv: Mcp_Server
		mcp_server_init(&srv, c)
		srv.out_file = w_pipe
		defer mcp_server_destroy(&srv)

		mcp_handle_line_async(
			&srv,
			`{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2024-11-05","clientInfo":{"name":"Claude Code"}}}`,
		)

		testing.expect_value(t, srv.client_name, "Claude Code")
		testing.expect(t, !srv.client_name_from_env)
		testing.expect(t, srv.client_identity_reported)

		mcp_shutdown_and_drain(&srv)

		sync.mutex_lock(&mock.mu)
		testing.expect_value(t, len(mock.reqs), 4)
		if len(mock.reqs) >= 4 {
			testing.expect_value(t, mock.reqs[2].request_line, "POST /v1/agents/me/client HTTP/1.1")
			testing.expect(t, strings.contains(mock.reqs[2].raw, `"client_name":"Claude Code"`))
			testing.expect_value(t, mock.reqs[3].request_line, "DELETE /v1/agents/me/client HTTP/1.1")
		}
		sync.mutex_unlock(&mock.mu)
	}
}

@(test)
test_mcp_shutdown_cancels_stalled_non_long_poll_rpc :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	mock, mok := mock_server_start(true) // stalls all requests
	testing.expect(t, mok)
	defer mock_server_stop(mock)

	r_pipe, w_pipe, perr := os.pipe()
	testing.expect(t, perr == nil)
	defer os.close(r_pipe)
	defer os.close(w_pipe)

	c := Client{
		host  = "127.0.0.1",
		port  = mock.port,
		token = "", // empty token skips shutdown DELETE so we measure pure drain time
	}
	srv: Mcp_Server
	mcp_server_init(&srv, c)
	srv.out_file = w_pipe
	defer mcp_server_destroy(&srv)

	// Dispatch a regular (non-long-poll) RPC that will stall on recv_tcp.
	mcp_handle_line_async(
		&srv,
		`{"jsonrpc":"2.0","id":99,"method":"tools/call","params":{"name":"awen_list_channels","arguments":{"workspace_id":"ws_1"}}}`,
	)
	time.sleep(100 * time.Millisecond)

	start := time.now()
	mcp_shutdown_and_drain(&srv)
	elapsed := time.since(start)

	testing.expect(
		t,
		elapsed < 2 * time.Second,
		fmt.tprintf("expected prompt cancellation of stalled non-long-poll RPC, took %v", elapsed),
	)
}

@(test)
test_mcp_shutdown_drains_quick_piped_rpc_before_eof :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	mock, mok := mock_server_start(false)
	testing.expect(t, mok)
	defer mock_server_stop(mock)

	r_pipe, w_pipe, perr := os.pipe()
	testing.expect(t, perr == nil)

	c := Client{
		host  = "127.0.0.1",
		port  = mock.port,
		token = "",
	}
	srv: Mcp_Server
	mcp_server_init(&srv, c)
	srv.out_file = w_pipe
	defer mcp_server_destroy(&srv)

	// Immediately follow a quick RPC with stdin EOF shutdown (piped invocation).
	mcp_handle_line_async(
		&srv,
		`{"jsonrpc":"2.0","id":42,"method":"tools/call","params":{"name":"awen_list_channels","arguments":{"workspace_id":"ws_1"}}}`,
	)
	mcp_shutdown_and_drain(&srv)
	os.close(w_pipe)

	buf: [4096]byte
	n, _ := os.read(r_pipe, buf[:])
	os.close(r_pipe)
	out := string(buf[:max(n, 0)])

	testing.expect(t, strings.contains(out, `"id":42`), fmt.tprintf("expected piped RPC reply for id 42, got: %s", out))
	testing.expect(t, strings.contains(out, `"isError":false`), fmt.tprintf("expected non-error reply, got: %s", out))
	testing.expect(t, strings.contains(out, `ok`), fmt.tprintf("expected mock response body in reply, got: %s", out))
}

@(test)
test_mcp_write_line_complete_large_payload :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	r_pipe, w_pipe, perr := os.pipe()
	testing.expect(t, perr == nil)

	srv: Mcp_Server
	mcp_server_init(&srv, Client{})
	srv.out_file = w_pipe
	defer mcp_server_destroy(&srv)

	// Payload larger than standard Linux pipe buffer (64 KiB) to exercise multi-chunk writing.
	payload := strings.repeat("a", 96 * 1024, context.temp_allocator)

	Reader_State :: struct {
		r:   ^os.File,
		buf: [dynamic]byte,
	}
	rs := Reader_State{
		r   = r_pipe,
		buf = make([dynamic]byte, 0, 100 * 1024),
	}
	defer delete(rs.buf)

	reader_thr := thread.create_and_start_with_poly_data(&rs, proc(s: ^Reader_State) {
		tmp: [4096]byte
		for {
			n, err := os.read(s.r, tmp[:])
			if n > 0 {
				append(&s.buf, ..tmp[:n])
			}
			if err != nil || n <= 0 {
				break
			}
		}
	})

	mcp_write_line(&srv, payload)
	os.close(w_pipe)

	thread.join(reader_thr)
	thread.destroy(reader_thr)
	os.close(r_pipe)

	expected_len := len(payload) + 1
	testing.expect_value(t, len(rs.buf), expected_len)
	if len(rs.buf) == expected_len {
		testing.expect_value(t, rs.buf[expected_len - 1], byte('\n'))
		testing.expect(t, string(rs.buf[:len(payload)]) == payload)
	}
}

@(test)
test_mcp_tools_list_documents_trigger_thread_context :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	resp := handle_mcp_line(Client{}, `{"jsonrpc":"2.0","id":7,"method":"tools/list"}`)
	val, perr := json.parse(transmute([]byte)resp, allocator = context.temp_allocator)
	testing.expect(t, perr == .None, "tools/list response must be valid JSON")
	root, ok_root := val.(json.Object)
	testing.expect(t, ok_root)
	result, ok_res := root["result"].(json.Object)
	testing.expect(t, ok_res)
	tools, ok_tools := result["tools"].(json.Array)
	testing.expect(t, ok_tools && len(tools) > 0)

	found_wait := false
	for item in tools {
		tobj, ok_t := item.(json.Object)
		if !ok_t {
			continue
		}
		if name, ok_n := tobj["name"].(json.String); ok_n && name == "awen_wait_for_trigger" {
			found_wait = true
			desc, ok_d := tobj["description"].(json.String)
			testing.expect(t, ok_d)
			testing.expect(t, strings.contains(desc, "context.thread_messages"))
			testing.expect(t, strings.contains(desc, "context.recent_messages"))
			testing.expect(t, strings.contains(desc, "context.authors"))
		}
	}
	testing.expect(t, found_wait, "awen_wait_for_trigger must be listed")
}
