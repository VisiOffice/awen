#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"

import "awen:protocol"

@(private)
test_rl_http_call :: proc(
	port: int,
	method: string,
	path: string,
	token: string,
	body: string,
	extra_headers: [][2]string = nil,
) -> (
	status: int,
	headers: map[string]string,
	resp_body: string,
	ok: bool,
) {
	sock, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	if derr != nil {
		return 0, nil, "", false
	}
	defer net.close(sock)

	b := strings.builder_make(0, 512, context.temp_allocator)
	fmt.sbprintf(&b, "%s %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n", method, path, port)
	if token != "" {
		fmt.sbprintf(&b, "Authorization: Bearer %s\r\n", token)
	}
	for h in extra_headers {
		fmt.sbprintf(&b, "%s: %s\r\n", h[0], h[1])
	}
	fmt.sbprintf(
		&b,
		"Content-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		len(body),
		body,
	)
	req := strings.to_string(b)
	if !protocol.send_all(sock, transmute([]byte)req) {
		return 0, nil, "", false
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
		return 0, nil, "", false
	}
	head_lines := strings.split(text[:sep], "\r\n", context.temp_allocator)
	if len(head_lines) == 0 {
		return 0, nil, "", false
	}
	parts := strings.split(head_lines[0], " ", context.temp_allocator)
	if len(parts) < 2 {
		return 0, nil, "", false
	}
	code, cok := strconv.parse_int(parts[1])
	if !cok {
		return 0, nil, "", false
	}
	hdrs := make(map[string]string, 16, context.temp_allocator)
	for i := 1; i < len(head_lines); i += 1 {
		line := head_lines[i]
		if colon := strings.index_byte(line, ':'); colon > 0 {
			k := strings.to_lower(strings.trim_space(line[:colon]), context.temp_allocator)
			v := strings.trim_space(line[colon + 1:])
			hdrs[k] = v
		}
	}
	return code, hdrs, text[sep + 4:], true
}

@(test)
test_rate_limiter_token_bucket_refill_burst_and_eviction :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	rl: Rate_Limiter
	rate_limiter_init(&rl, stale_after_secs = 60, evict_interval_secs = 10)
	defer rate_limiter_destroy(&rl)

	SEC :: i64(1_000_000_000)
	t0 := i64(1_700_000_000) * SEC

	// 1. Burst capacity of 3 per minute (refill = 1 token per 20s)
	allowed, retry := rate_limiter_allow(&rl, "actor:a1:post", 3, t0)
	testing.expect(t, allowed, "1st burst request should be allowed")
	testing.expect_value(t, retry, 0)

	allowed, retry = rate_limiter_allow(&rl, "actor:a1:post", 3, t0)
	testing.expect(t, allowed, "2nd burst request should be allowed")
	testing.expect_value(t, retry, 0)

	allowed, retry = rate_limiter_allow(&rl, "actor:a1:post", 3, t0)
	testing.expect(t, allowed, "3rd burst request should be allowed")
	testing.expect_value(t, retry, 0)

	// 4th request at t0 should be denied with retry_after = 20s
	allowed, retry = rate_limiter_allow(&rl, "actor:a1:post", 3, t0)
	testing.expect(t, !allowed, "4th request should exceed burst limit")
	testing.expect_value(t, retry, 20)

	// Independent key is unaffected
	allowed, retry = rate_limiter_allow(&rl, "actor:a2:post", 3, t0)
	testing.expect(t, allowed, "different actor key should have independent bucket")
	testing.expect_value(t, retry, 0)

	// 2. Partial refill: after 10s (0.5 tokens), still denied with retry_after = 10s
	allowed, retry = rate_limiter_allow(&rl, "actor:a1:post", 3, t0 + 10 * SEC)
	testing.expect(t, !allowed, "half token should still be denied")
	testing.expect_value(t, retry, 10)

	// 3. Full token refill: after 20s (1.0 token), allowed once, then denied again
	allowed, retry = rate_limiter_allow(&rl, "actor:a1:post", 3, t0 + 20 * SEC)
	testing.expect(t, allowed, "should refill 1 token after 20s")
	testing.expect_value(t, retry, 0)

	allowed, retry = rate_limiter_allow(&rl, "actor:a1:post", 3, t0 + 20 * SEC)
	testing.expect(t, !allowed, "second request right after refill should be denied")
	testing.expect_value(t, retry, 20)

	// 4. Burst cap ceiling: after 1000s idle, bucket must NOT exceed capacity (3)
	t_later := t0 + 1020 * SEC
	for i := 0; i < 3; i += 1 {
		allowed, retry = rate_limiter_allow(&rl, "actor:a1:post", 3, t_later)
		testing.expect(t, allowed, "burst up to capacity should be allowed after long idle")
	}
	allowed, retry = rate_limiter_allow(&rl, "actor:a1:post", 3, t_later)
	testing.expect(t, !allowed, "tokens must be capped at burst capacity")
	testing.expect_value(t, retry, 20)

	// 5. Disabled limit (per_min <= 0) always allows
	allowed, retry = rate_limiter_allow(&rl, "actor:a1:post", -1, t_later)
	testing.expect(t, allowed, "negative limit disables rate limiting")
	testing.expect_value(t, retry, 0)

	// 6. Stale bucket eviction: actor:a2:post was last seen at t0 (1020s ago >= 60s)
	// and was already automatically evicted when t_later triggered the periodic sweep!
	testing.expect_value(t, rate_limiter_bucket_count(&rl), 1)

	// Add a fresh bucket at t_later + 50s, then advance to t_later + 70s so actor:a1:post is stale (70s >= 60s)
	// while actor:a3:post is fresh (20s < 60s)
	allowed, _ = rate_limiter_allow(&rl, "actor:a3:post", 3, t_later + 50 * SEC)
	testing.expect(t, allowed)
	testing.expect_value(t, rate_limiter_bucket_count(&rl), 2)

	allowed, _ = rate_limiter_allow(&rl, "actor:a4:post", 3, t_later + 70 * SEC)
	testing.expect(t, allowed)
	// actor:a1:post evicted, actor:a3:post & actor:a4:post remain
	testing.expect_value(t, rate_limiter_bucket_count(&rl), 2)

	// Explicit sweep well into the future evicts everything
	evicted := rate_limiter_evict_stale(&rl, t_later + 300 * SEC)
	testing.expect_value(t, evicted, 2)
	testing.expect_value(t, rate_limiter_bucket_count(&rl), 0)
}

@(test)
test_extract_client_ip_xff_and_peer_fallback :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Leftmost valid IPv4 from X-Forwarded-For
	hdrs1 := make(map[string]string, 4, context.temp_allocator)
	hdrs1["x-forwarded-for"] = "203.0.113.5, 10.0.0.1"
	req1 := Http_Request{headers = hdrs1, remote_addr = "127.0.0.1"}
	testing.expect_value(t, extract_client_ip(req1), "203.0.113.5")

	// Leftmost valid IPv6 from X-Forwarded-For
	hdrs2 := make(map[string]string, 4, context.temp_allocator)
	hdrs2["x-forwarded-for"] = " 2001:db8::1 , 10.0.0.2 "
	req2 := Http_Request{headers = hdrs2, remote_addr = "127.0.0.1"}
	testing.expect_value(t, extract_client_ip(req2), "2001:db8::1")

	// Malformed X-Forwarded-For falls back safely to TCP peer address
	hdrs3 := make(map[string]string, 4, context.temp_allocator)
	hdrs3["x-forwarded-for"] = "not-an-ip, 10.0.0.1"
	req3 := Http_Request{headers = hdrs3, remote_addr = "192.0.2.9"}
	testing.expect_value(t, extract_client_ip(req3), "192.0.2.9")

	// Missing X-Forwarded-For uses TCP peer address
	req4 := Http_Request{remote_addr = "127.0.0.1"}
	testing.expect_value(t, extract_client_ip(req4), "127.0.0.1")

	// Empty everything returns "unknown"
	req5 := Http_Request{}
	testing.expect_value(t, extract_client_ip(req5), "unknown")
}

@(test)
test_http_rate_limits_429_and_upload_quotas_413 :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(
		srv,
		Config{
			host = "127.0.0.1",
			port = 0,
			rate_limit = Rate_Limit_Config{
				auth_per_min   = 3,
				post_per_min   = 3,
				upload_per_min = 5,
				search_per_min = 2,
			},
			max_upload_bytes = 1024,
		},
	)
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port
	testing.expect(t, port > 0)

	Rate_Err_Body :: struct {
		error:       string `json:"error"`,
		retry_after: int    `json:"retry_after"`,
	}

	// 1. Auth rate limiting (3/min per IP across /v1/auth/* and /auth/*)
	ip_a := [][2]string{{"X-Forwarded-For", "198.51.100.10, 10.0.0.1"}}
	ip_b := [][2]string{{"X-Forwarded-For", "198.51.100.20"}}

	// 1st auth call: bootstrap workspace
	st, hdrs, body, ok := test_rl_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"rltest","workspace_name":"RL Test","handle":"alice","display_name":"Alice"}`,
		ip_a,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	// 2nd & 3rd auth calls from ip_a consume the remaining 2 auth tokens
	st, _, _, ok = test_rl_http_call(port, "GET", "/auth/login", "", "", ip_a)
	testing.expect(t, ok)
	testing.expect(t, st != 429, "2nd auth request should not be rate limited")

	st, _, _, ok = test_rl_http_call(port, "GET", "/auth/login", "", "", ip_a)
	testing.expect(t, ok)
	testing.expect(t, st != 429, "3rd auth request should not be rate limited")

	// 4th auth call from ip_a must return 429 Too Many Requests + Retry-After + JSON error
	st, hdrs, body, ok = test_rl_http_call(port, "POST", "/v1/auth/bootstrap", "", `{}`, ip_a)
	testing.expect(t, ok)
	testing.expect_value(t, st, 429)
	ra_str, has_ra := hdrs["retry-after"]
	testing.expect(t, has_ra, "429 response must include Retry-After header")
	ra_val, ra_ok := strconv.parse_int(ra_str)
	testing.expect(t, ra_ok && ra_val >= 1, "Retry-After header must be >= 1 second")

	rl_err: Rate_Err_Body
	testing.expect(t, json.unmarshal(transmute([]byte)body, &rl_err, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, rl_err.error, "rate limit exceeded")
	testing.expect_value(t, rl_err.retry_after, ra_val)

	// Different IP (ip_b) is NOT blocked on auth
	st, _, _, ok = test_rl_http_call(port, "GET", "/auth/login", "", "", ip_b)
	testing.expect(t, ok)
	testing.expect(t, st != 429, "different client IP should have independent auth bucket")

	// 2. Post rate limiting (3/min per actor shared across messages, reactions, channels)
	// 1st post: message
	st, _, body, ok = test_rl_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"hello rate limits"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &msg, allocator = context.temp_allocator) == nil)

	// 2nd post: reaction
	st, _, _, ok = test_rl_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/messages/%s/reactions", msg.id),
		boot.token,
		`{"emoji":"rocket"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	// 3rd post: channel
	st, _, _, ok = test_rl_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"kind":"public","name":"ops","topic":"Ops"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	// 4th post: must be 429 Too Many Requests with Retry-After header
	st, hdrs, body, ok = test_rl_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"should be rate limited"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 429)
	ra_str, has_ra = hdrs["retry-after"]
	testing.expect(t, has_ra, "post 429 response must include Retry-After header")
	ra_val, ra_ok = strconv.parse_int(ra_str)
	testing.expect(t, ra_ok && ra_val >= 1)
	rl_err = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &rl_err, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, rl_err.error, "rate limit exceeded")
	testing.expect_value(t, rl_err.retry_after, ra_val)

	// 3. Search rate limiting (2/min per actor)
	search_path := fmt.tprintf("/v1/workspaces/%s/search?q=hello", boot.workspace.id)
	st, _, _, ok = test_rl_http_call(port, "GET", search_path, boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	st, _, _, ok = test_rl_http_call(port, "GET", search_path, boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	st, hdrs, _, ok = test_rl_http_call(port, "GET", search_path, boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 429)
	_, has_ra = hdrs["retry-after"]
	testing.expect(t, has_ra, "search 429 response must include Retry-After header")

	// 4. Upload max file size (max_upload_bytes = 1024 -> 413 Payload Too Large)
	upload_path := fmt.tprintf("/v1/channels/%s/uploads", boot.channel.id)
	st, _, body, ok = test_rl_http_call(
		port,
		"POST",
		upload_path,
		boot.token,
		`{"filename":"huge.bin","mime_type":"application/octet-stream","byte_size":1025}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 413)
	testing.expect(t, strings.contains(body, "file exceeds maximum upload size"))

	// 5. Workspace storage quota enforcement (storage_limit_bytes = 1500 -> 413 Payload Too Large)
	{
		sync.mutex_lock(&srv.store.mu)
		ws := srv.store.workspaces[boot.workspace.id]
		ws.storage_limit_bytes = 1500
		srv.store.workspaces[boot.workspace.id] = ws
		sync.mutex_unlock(&srv.store.mu)
	}

	// Upload #1 (900 bytes): succeeds (total = 900 <= 1500)
	st, _, _, ok = test_rl_http_call(
		port,
		"POST",
		upload_path,
		boot.token,
		`{"filename":"part1.bin","mime_type":"application/octet-stream","byte_size":900}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	// Upload #2 (700 bytes): 900 + 700 = 1600 > 1500 -> 413 workspace storage quota exceeded
	st, _, body, ok = test_rl_http_call(
		port,
		"POST",
		upload_path,
		boot.token,
		`{"filename":"part2.bin","mime_type":"application/octet-stream","byte_size":700}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 413)
	testing.expect(t, strings.contains(body, "workspace storage quota exceeded"))

	// Upload #3 (600 bytes): 900 + 600 = 1500 <= 1500 -> succeeds at exact boundary
	st, _, _, ok = test_rl_http_call(
		port,
		"POST",
		upload_path,
		boot.token,
		`{"filename":"part3.bin","mime_type":"application/octet-stream","byte_size":600}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	// Upload #4 (1 byte): 1500 + 1 = 1501 > 1500 -> 413 workspace storage quota exceeded
	st, _, body, ok = test_rl_http_call(
		port,
		"POST",
		upload_path,
		boot.token,
		`{"filename":"tiny.bin","mime_type":"application/octet-stream","byte_size":1}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 413)
	testing.expect(t, strings.contains(body, "workspace storage quota exceeded"))

	// 6. Upload rate limit (upload_per_min = 5; 5 upload calls were made above -> 6th returns 429)
	st, hdrs, body, ok = test_rl_http_call(
		port,
		"POST",
		upload_path,
		boot.token,
		`{"filename":"rate.bin","mime_type":"application/octet-stream","byte_size":10}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 429)
	_, has_ra = hdrs["retry-after"]
	testing.expect(t, has_ra, "upload 429 response must include Retry-After header")
	testing.expect(t, strings.contains(body, "rate limit exceeded"))
}
