#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"

import "awen:protocol"

@(test)
test_extract_urls :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Extracts up to 2 unique http/https URLs and caps at 2.
	u1 := extract_urls("Check https://example.com/one, http://awen.dev/two and https://third.org/ignored")
	testing.expect_value(t, len(u1), 2)
	testing.expect_value(t, u1[0], "https://example.com/one")
	testing.expect_value(t, u1[1], "http://awen.dev/two")

	// Deduplicates repeated URLs before applying the 2-URL cap.
	u2 := extract_urls("https://dup.example.com and again https://dup.example.com then https://second.example.com/ok.")
	testing.expect_value(t, len(u2), 2)
	testing.expect_value(t, u2[0], "https://dup.example.com")
	testing.expect_value(t, u2[1], "https://second.example.com/ok")

	// Handles Markdown links, balanced parentheses, and angle brackets.
	u3 := extract_urls("Read [Odin](https://en.wikipedia.org/wiki/Odin_(programming_language)) and <https://visioffice.app/docs>!")
	testing.expect_value(t, len(u3), 2)
	testing.expect_value(t, u3[0], "https://en.wikipedia.org/wiki/Odin_(programming_language)")
	testing.expect_value(t, u3[1], "https://visioffice.app/docs")

	// Ignores non-http schemes and word-embedded prefixes.
	u4 := extract_urls("ftp://example.com/a file:///etc/passwd myhttps://ignored.com")
	testing.expect_value(t, len(u4), 0)
}

@(test)
test_is_safe_unfurl_url :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Blocked SSRF / private / loopback / metadata / non-HTTP URLs.
	blocked := []string{
		"",
		"file:///etc/passwd",
		"ftp://example.com/file.txt",
		"gopher://example.com/",
		"javascript:alert(1)",
		"data:text/html,<h1>hello</h1>",
		"http://localhost",
		"http://localhost:8080/admin",
		"https://api.localhost/v1",
		"http://printer.local/status",
		"http://metadata.google.internal/computeMetadata/v1/",
		"http://postgres:5432/",
		"http://127.0.0.1/",
		"http://127.42.0.1:9000/secret",
		"http://10.0.0.1/internal",
		"http://10.255.255.254/",
		"http://192.168.1.1/router",
		"http://192.168.0.50:8080/",
		"http://172.16.0.1/",
		"http://172.24.10.2/",
		"http://172.31.255.254/",
		"http://169.254.169.254/latest/meta-data/",
		"http://0.0.0.0/",
		"http://100.64.0.1/",
		"http://[::1]/",
		"http://[::1]:8080/health",
		"http://[0:0:0:0:0:0:0:1]/",
		"http://[fe80::1]/",
		"http://[fc00::1]/",
		"http://[fd12:3456::1]/",
		"http://[::ffff:127.0.0.1]/",
		"http://[::ffff:7f00:1]/",
		"http://2130706433/",
		"http://127.1/",
		"http://0177.0.0.1/",
		"http://example.com@127.0.0.1/",
	}
	for u in blocked {
		testing.expect(t, !is_safe_unfurl_url(u), fmt.tprintf("expected URL to be blocked: %s", u))
	}

	// Allowed public HTTP/HTTPS URLs.
	allowed := []string{
		"https://example.com",
		"http://example.com/articles/1?ref=awen",
		"https://github.com/visioffice/awen",
		"https://sub.domain.co.uk:8443/path",
		"https://172.15.0.1/outside-rfc1918",
		"https://172.32.0.1/outside-rfc1918",
		"https://93.184.216.34/page",
	}
	for u in allowed {
		testing.expect(t, is_safe_unfurl_url(u), fmt.tprintf("expected URL to be allowed: %s", u))
	}
}

@(test)
test_parse_og_metadata :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Full Open Graph metadata with mixed attribute ordering, quotes, relative image, and entities.
	og_html := `<!doctype html>
<html>
<head>
  <title>Fallback Title</title>
  <META content="Awen &amp; VisiOffice &mdash; Real-Time Chat" property="og:title" />
  <meta property='og:description' content='Built in Odin &lt;fast&gt; &amp;lt;safe&amp;gt; with &#39;zero&#39; bloat &#x27;today&#x27;.' >
  <meta property="og:site_name" content="VisiOffice &quot;Suite&quot;">
  <meta property="og:image" content="/assets/preview.png">
</head>
<body>hello</body>
</html>`

	u1, ok1 := parse_og_metadata("https://visioffice.app/awen/release", og_html)
	testing.expect(t, ok1)
	testing.expect_value(t, u1.url, "https://visioffice.app/awen/release")
	testing.expect_value(t, u1.title, "Awen & VisiOffice — Real-Time Chat")
	testing.expect_value(t, u1.description, "Built in Odin <fast> &lt;safe&gt; with 'zero' bloat 'today'.")
	testing.expect_value(t, u1.site_name, `VisiOffice "Suite"`)
	testing.expect_value(t, u1.image_url, "https://visioffice.app/assets/preview.png")

	// 2. Fallback to <title> and <meta name="description">, plus protocol-relative image.
	fallback_html := `<html><head>
  <title>  Odin   Programming &amp; Language  </title>
  <meta name="description" content="Data-oriented language for modern systems.">
  <meta name="twitter:image" content="//cdn.odin-lang.org/logo.png">
</head></html>`

	u2, ok2 := parse_og_metadata("https://odin-lang.org/docs", fallback_html)
	testing.expect(t, ok2)
	testing.expect_value(t, u2.title, "Odin Programming & Language")
	testing.expect_value(t, u2.description, "Data-oriented language for modern systems.")
	testing.expect_value(t, u2.site_name, "")
	testing.expect_value(t, u2.image_url, "https://cdn.odin-lang.org/logo.png")

	// 3. Dangerous image scheme is rejected, while valid title still succeeds.
	xss_html := `<html><head>
  <meta property="og:title" content="Safe Title">
  <meta property="og:image" content="javascript:alert(1)">
</head></html>`
	u3, ok3 := parse_og_metadata("https://example.com/", xss_html)
	testing.expect(t, ok3)
	testing.expect_value(t, u3.title, "Safe Title")
	testing.expect_value(t, u3.image_url, "")

	// 4. HTML without title or description returns ok = false.
	_, ok4 := parse_og_metadata("https://example.com/empty", "<html><body>No metadata here</body></html>")
	testing.expect(t, !ok4)
}

@(private)
Mock_Og_Server :: struct {
	sock: net.TCP_Socket,
	html: string,
}

@(private)
mock_og_server_proc :: proc(m: ^Mock_Og_Server) {
	client, _, err := net.accept_tcp(m.sock)
	if err != nil {
		return
	}
	defer net.close(client)

	req_buf: [2048]byte
	_, _ = net.recv_tcp(client, req_buf[:])
	resp := fmt.tprintf(
		"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		len(m.html),
		m.html,
	)
	_ = protocol.send_all(client, transmute([]byte)resp)
	free_all(context.temp_allocator)
}

@(test)
test_unfurl_http_dismiss_and_async_fetch :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Start a one-shot local mock HTML server to verify async detached fetch + WS broadcast.
	mock_sock, merr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, merr == nil)
	defer net.close(mock_sock)
	mock_bound, mberr := net.bound_endpoint(mock_sock)
	testing.expect(t, mberr == nil)

	mock := Mock_Og_Server{
		sock = mock_sock,
		html = `<html><head><meta property="og:title" content="Local OG Preview"><meta property="og:description" content="Fetched asynchronously"><meta property="og:site_name" content="MockSite"><meta property="og:image" content="/thumb.png"></head><body>ok</body></html>`,
	}
	mock_thr := thread.create_and_start_with_poly_data(&mock, mock_og_server_proc)
	defer {
		_ = net.shutdown(mock_sock, .Both)
		thread.join(mock_thr)
		thread.destroy(mock_thr)
	}

	srv := new(Server)
	defer free(srv)
	err := server_init(
		srv,
		Config{
			host                  = "127.0.0.1",
			port                  = 0,
			enable_unfurl_in_test = true,
		},
	)
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port
	st: int
	body: string
	ok: bool

	// 1. Bootstrap workspace + spawn a second actor.
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"unfurl-co","workspace_name":"Unfurl Co","handle":"alice","display_name":"Alice"}`,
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
		`{"handle":"bob-bot","display_name":"Bob Bot"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	// 2. Connect Alice over WebSocket.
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

	// 3. Post a message containing the local mock URL and verify async unfurl fetch + WS broadcast!
	mock_url := fmt.tprintf("http://127.0.0.1:%d/article", mock_bound.port)
	Msg_Req :: struct {
		body: string `json:"body"`,
	}
	mreq, _ := json.marshal(Msg_Req{body = fmt.tprintf("Check out %s", mock_url)}, allocator = context.temp_allocator)
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, string(mreq))
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &msg, allocator = context.temp_allocator) == nil)

	// Frame 1: message.created
	f1, f1_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, f1_ok)
	testing.expect(t, strings.contains(string(f1.payload), `"type":"message.created"`))

	// Frame 2: message.unfurls_updated from detached async worker
	f2, f2_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, f2_ok)
	testing.expect(t, strings.contains(string(f2.payload), `"type":"message.unfurls_updated"`))
	testing.expect(t, strings.contains(string(f2.payload), "Local OG Preview"))

	// Verify GET /v1/channels/:id/messages hydrates the unfurl.
	Msgs_Resp :: struct {
		messages: []protocol.Message `json:"messages"`,
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	mr1: Msgs_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &mr1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(mr1.messages), 1)
	testing.expect_value(t, len(mr1.messages[0].unfurls), 1)
	testing.expect_value(t, mr1.messages[0].unfurls[0].title, "Local OG Preview")
	testing.expect_value(t, mr1.messages[0].unfurls[0].site_name, "MockSite")
	testing.expect_value(t, mr1.messages[0].unfurls[0].image_url, fmt.tprintf("http://127.0.0.1:%d/thumb.png", mock_bound.port))

	// 4. DELETE /v1/messages/:id/unfurls dismisses unfurls and broadcasts empty array.
	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/messages/%s/unfurls", msg.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	f3, f3_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, f3_ok)
	testing.expect(t, strings.contains(string(f3.payload), `"type":"message.unfurls_updated"`))
	testing.expect(t, strings.contains(string(f3.payload), `\"unfurls\":[]`))

	// Subsequent GET /v1/channels/:id/messages returns 0 unfurls.
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	mr2: Msgs_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &mr2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(mr2.messages), 1)
	testing.expect_value(t, len(mr2.messages[0].unfurls), 0)

	// 5. Private channel authorization: outsider cannot dismiss unfurls on a private channel message.
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"name":"secret","kind":"private","topic":"Private"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	priv_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_ch, allocator = context.temp_allocator) == nil)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", priv_ch.id), boot.token, `{"body":"private note"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	pmsg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &pmsg, allocator = context.temp_allocator) == nil)
	_, _ = protocol.read_ws_frame(ws_sock, context.temp_allocator)

	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/messages/%s/unfurls", pmsg.id), agent.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)
}
