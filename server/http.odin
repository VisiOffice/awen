package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "awen:protocol"

MAX_HTTP_HEADER_BYTES :: 32 * 1024
MAX_HTTP_BODY_BYTES :: 2 * 1024 * 1024

Config :: struct {
	host:               string,
	port:               int,
	public_url:         string,
	auth_mode:          string, // "local" | "oidc"
	oidc_issuer:        string,
	oidc_client_id:     string,
	oidc_client_secret: string,
	visioffice_orgs:     bool,
	org_recheck_secs:    i64,
	storage_report_secs: i64,
	org_members_sync_secs: i64,
	cookie_prefix:       string,
	static_dir:         string,
	database_url:       string,
	livekit_url:        string,
	livekit_api_key:    string,
	livekit_api_secret:  string,
	s3:                    protocol.S3_Config,
	push:                  Push_Config,
	rate_limit:            Rate_Limit_Config,
	max_upload_bytes:      i64,
	disable_unfurl_fetch:  bool,
	enable_unfurl_in_test: bool,
	agent_status_ttl_secs: i64,
	trigger_claim_timeout_secs: i64,
	trigger_max_hops:           i32,
	runtime_secret:             string,
	proactive_noise_budget:     int,
	proactive_debounce_secs:    i64,
	suggestion_ttl_secs:        i64,
	accounts_base_url:          string,
	accounts_agent_token_path:  string,
	accounts_write_audience:    string,
	write_url:                  string,
}

Server :: struct {
	cfg:          Config,
	store:        Store,
	hub:          Hub,
	rate_limiter: Rate_Limiter,
	oidc:         OIDC_Manager,
	apns_signer:  APNs_Token_Signer,
	listen_sock:  net.TCP_Socket,
	bound_port:     int,
	running:        bool,
	active_workers: int,
	accept_thr:     ^thread.Thread,
	storage_thr:    ^thread.Thread,
	org_members_thr: ^thread.Thread,
	schedule_thr:   ^thread.Thread,
	agent_statuses:        Agent_Status_Tracker,
	trigger_notifier:      Trigger_Notifier,
	agent_clients:         Agent_Client_Tracker,
	write_tokens:          Write_Token_Cache,
	integration_org_sync:  Integration_Org_Sync_Throttle,
}

Http_Request :: struct {
	method:      string,
	path:        string,
	query:       string,
	headers:     map[string]string,
	body:        string,
	remote_addr: string,
}

Http_Response :: struct {
	status:       int,
	content_type: string,
	body:         string,
	headers:      [][2]string,
}

server_init :: proc(srv: ^Server, cfg: Config) -> string {
	srv.cfg = cfg
	if srv.cfg.host == "" {
		srv.cfg.host = "127.0.0.1"
	}
	if srv.cfg.auth_mode == "" {
		srv.cfg.auth_mode = "local"
	}
	if srv.cfg.cookie_prefix == "" {
		srv.cfg.cookie_prefix = "awen"
	}
	if srv.cfg.livekit_url == "" {
		srv.cfg.livekit_url = "ws://localhost:7880"
	}
	if srv.cfg.livekit_api_key == "" {
		srv.cfg.livekit_api_key = "awen_dev_key"
	}
	if srv.cfg.livekit_api_secret == "" {
		srv.cfg.livekit_api_secret = "awen_dev_secret_change_in_production_32chars"
	}
	if srv.cfg.s3.endpoint == "" {
		srv.cfg.s3.endpoint = "http://127.0.0.1:9000"
	}
	if srv.cfg.s3.bucket == "" {
		srv.cfg.s3.bucket = "awen-media"
	}
	if srv.cfg.s3.region == "" {
		srv.cfg.s3.region = "us-east-1"
	}
	if srv.cfg.s3.access_key == "" {
		srv.cfg.s3.access_key = "awen"
	}
	if srv.cfg.s3.secret_key == "" {
		srv.cfg.s3.secret_key = "awen_dev_password"
	}
	if srv.cfg.rate_limit.auth_per_min == 0 {
		srv.cfg.rate_limit.auth_per_min = DEFAULT_RATE_LIMIT_AUTH_PER_MIN
	}
	if srv.cfg.rate_limit.post_per_min == 0 {
		srv.cfg.rate_limit.post_per_min = DEFAULT_RATE_LIMIT_POST_PER_MIN
	}
	if srv.cfg.rate_limit.upload_per_min == 0 {
		srv.cfg.rate_limit.upload_per_min = DEFAULT_RATE_LIMIT_UPLOAD_PER_MIN
	}
	if srv.cfg.rate_limit.search_per_min == 0 {
		srv.cfg.rate_limit.search_per_min = DEFAULT_RATE_LIMIT_SEARCH_PER_MIN
	}
	if srv.cfg.max_upload_bytes <= 0 {
		srv.cfg.max_upload_bytes = DEFAULT_MAX_UPLOAD_BYTES
	}

	if err := store_init(&srv.store, cfg.database_url); err != "" {
		return err
	}
	if srv.cfg.trigger_max_hops > 0 {
		srv.store.trigger_max_hops = srv.cfg.trigger_max_hops
	}
	if srv.cfg.proactive_noise_budget > 0 {
		srv.store.proactive_noise_budget = srv.cfg.proactive_noise_budget
	}
	if srv.cfg.proactive_debounce_secs > 0 {
		srv.store.proactive_debounce_secs = srv.cfg.proactive_debounce_secs
	}
	if srv.cfg.suggestion_ttl_secs > 0 {
		srv.store.suggestion_ttl_secs = srv.cfg.suggestion_ttl_secs
	}
	hub_init(&srv.hub)
	rate_limiter_init(&srv.rate_limiter)
	agent_status_tracker_init(&srv.agent_statuses, srv.cfg.agent_status_ttl_secs)
	agent_client_tracker_init(&srv.agent_clients)
	write_token_cache_init(&srv.write_tokens)
	integration_org_sync_throttle_init(&srv.integration_org_sync)

	addr, aok := net.parse_ip4_address(srv.cfg.host)
	if !aok {
		addr = net.IP4_Loopback
	}
	ep := net.Endpoint{address = addr, port = srv.cfg.port}
	sock, lerr := net.listen_tcp(ep)
	if lerr != nil {
		integration_org_sync_throttle_destroy(&srv.integration_org_sync)
		write_token_cache_destroy(&srv.write_tokens)
		agent_client_tracker_destroy(&srv.agent_clients)
		agent_status_tracker_destroy(&srv.agent_statuses)
		rate_limiter_destroy(&srv.rate_limiter)
		hub_destroy(&srv.hub)
		store_destroy(&srv.store)
		return fmt.aprintf("listen_tcp failed: %v", lerr)
	}
	srv.listen_sock = sock
	bound, berr := net.bound_endpoint(sock)
	if berr == nil {
		srv.bound_port = bound.port
	} else {
		srv.bound_port = srv.cfg.port
	}
	if srv.cfg.public_url == "" {
		srv.cfg.public_url = fmt.aprintf("http://%s:%d", srv.cfg.host, srv.bound_port)
	}

	if oerr := oidc_init(&srv.oidc, srv.cfg); oerr != "" {
		net.close(srv.listen_sock)
		integration_org_sync_throttle_destroy(&srv.integration_org_sync)
		write_token_cache_destroy(&srv.write_tokens)
		agent_client_tracker_destroy(&srv.agent_clients)
		agent_status_tracker_destroy(&srv.agent_statuses)
		rate_limiter_destroy(&srv.rate_limiter)
		hub_destroy(&srv.hub)
		store_destroy(&srv.store)
		return oerr
	}

	if aerr := apns_signer_init_from_config(&srv.apns_signer, srv.cfg.push); aerr != "" {
		oidc_destroy(&srv.oidc)
		net.close(srv.listen_sock)
		integration_org_sync_throttle_destroy(&srv.integration_org_sync)
		write_token_cache_destroy(&srv.write_tokens)
		agent_client_tracker_destroy(&srv.agent_clients)
		agent_status_tracker_destroy(&srv.agent_statuses)
		rate_limiter_destroy(&srv.rate_limiter)
		hub_destroy(&srv.hub)
		store_destroy(&srv.store)
		return aerr
	}

	srv.running = true
	return ""
}

server_start_async :: proc(srv: ^Server) {
	srv.accept_thr = thread.create_and_start_with_poly_data(srv, accept_loop)
}

server_run_blocking :: proc(srv: ^Server) {
	if srv.cfg.visioffice_orgs && srv.oidc.enabled && srv.cfg.storage_report_secs > 0 {
		srv.storage_thr = thread.create_and_start_with_poly_data(srv, storage_report_loop)
	}
	if srv.cfg.visioffice_orgs && srv.oidc.enabled && srv.cfg.org_members_sync_secs > 0 {
		srv.org_members_thr = thread.create_and_start_with_poly_data(srv, org_members_sync_loop)
	}
	srv.schedule_thr = thread.create_and_start_with_poly_data(srv, schedule_delivery_loop)
	accept_loop(srv)
}

server_stop :: proc(srv: ^Server) {
	sync.atomic_store(&srv.running, false)
	trigger_notifier_wake(&srv.trigger_notifier)
	_ = net.shutdown(srv.listen_sock, .Both)
	net.close(srv.listen_sock)
	if srv.accept_thr != nil {
		thread.join(srv.accept_thr)
		thread.destroy(srv.accept_thr)
		srv.accept_thr = nil
	}
	if srv.storage_thr != nil {
		thread.join(srv.storage_thr)
		thread.destroy(srv.storage_thr)
		srv.storage_thr = nil
	}
	if srv.org_members_thr != nil {
		thread.join(srv.org_members_thr)
		thread.destroy(srv.org_members_thr)
		srv.org_members_thr = nil
	}
	if srv.schedule_thr != nil {
		thread.join(srv.schedule_thr)
		thread.destroy(srv.schedule_thr)
		srv.schedule_thr = nil
	}
	hub_shutdown_all(&srv.hub)
	for _ in 0 ..< 1500 {
		if sync.atomic_load(&srv.active_workers) <= 0 {
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	apns_signer_destroy(&srv.apns_signer)
	oidc_destroy(&srv.oidc)
	integration_org_sync_throttle_destroy(&srv.integration_org_sync)
	write_token_cache_destroy(&srv.write_tokens)
	agent_client_tracker_destroy(&srv.agent_clients)
	agent_status_tracker_destroy(&srv.agent_statuses)
	rate_limiter_destroy(&srv.rate_limiter)
	hub_destroy(&srv.hub)
	store_destroy(&srv.store)
}

@(private)
Conn_Arg :: struct {
	srv:       ^Server,
	sock:      net.TCP_Socket,
	peer_addr: net.Address,
}

@(private)
accept_loop :: proc(srv: ^Server) {
	for sync.atomic_load(&srv.running) {
		client_sock, client_ep, err := net.accept_tcp(srv.listen_sock)
		if err != nil {
			if !sync.atomic_load(&srv.running) {
				break
			}
			continue
		}
		arg := new(Conn_Arg)
		arg.srv = srv
		arg.sock = client_sock
		arg.peer_addr = client_ep.address
		sync.atomic_add(&srv.active_workers, 1)
		if thr := thread.create_and_start_with_poly_data(arg, handle_connection_thread, self_cleanup = true); thr == nil {
			sync.atomic_sub(&srv.active_workers, 1)
			free(arg)
			net.close(client_sock)
		}
	}
}

@(private)
handle_connection_thread :: proc(arg: ^Conn_Arg) {
	srv := arg.srv
	sock := arg.sock
	peer_addr := arg.peer_addr
	free(arg)
	defer sync.atomic_sub(&srv.active_workers, 1)
	defer free_all(context.temp_allocator)

	req, ok := read_http_request(sock)
	if !ok {
		net.close(sock)
		return
	}
	if peer_addr != nil {
		req.remote_addr = net.address_to_string(peer_addr, context.temp_allocator)
	}

	if req.method == "GET" && req.path == "/v1/ws" {
		handle_websocket_upgrade(srv, sock, req)
		return
	}

	resp := dispatch_api(srv, req)
	write_http_response(sock, resp)
	net.close(sock)
}

@(private)
read_http_request :: proc(sock: net.TCP_Socket) -> (req: Http_Request, ok: bool) {
	buf := make([dynamic]byte, 0, 4096, context.temp_allocator)
	tmp: [4096]byte
	header_end := -1

	for len(buf) < MAX_HTTP_HEADER_BYTES {
		n, err := net.recv_tcp(sock, tmp[:])
		if err != nil || n <= 0 {
			return {}, false
		}
		append(&buf, ..tmp[:n])
		if idx := strings.index(string(buf[:]), "\r\n\r\n"); idx >= 0 {
			header_end = idx
			break
		}
	}
	if header_end < 0 {
		return {}, false
	}

	header_text := string(buf[:header_end])
	lines := strings.split(header_text, "\r\n", context.temp_allocator)
	if len(lines) == 0 {
		return {}, false
	}
	req_parts := strings.split(lines[0], " ", context.temp_allocator)
	if len(req_parts) < 2 {
		return {}, false
	}

	req.method = req_parts[0]
	target := req_parts[1]
	if qidx := strings.index_byte(target, '?'); qidx >= 0 {
		req.path = target[:qidx]
		req.query = target[qidx + 1:]
	} else {
		req.path = target
	}

	req.headers = make(map[string]string, 16, context.temp_allocator)
	content_length := 0
	for i := 1; i < len(lines); i += 1 {
		line := lines[i]
		if colon := strings.index_byte(line, ':'); colon > 0 {
			k := strings.to_lower(strings.trim_space(line[:colon]), context.temp_allocator)
			v := strings.trim_space(line[colon + 1:])
			if k == "cookie" {
				if prev, exists := req.headers[k]; exists {
					req.headers[k] = strings.concatenate({prev, "; ", v}, context.temp_allocator)
				} else {
					req.headers[k] = v
				}
			} else {
				req.headers[k] = v
			}
			if k == "content-length" {
				if parsed, pok := strconv.parse_int(v); pok && parsed >= 0 {
					content_length = parsed
				}
			}
		}
	}

	if content_length > MAX_HTTP_BODY_BYTES {
		return {}, false
	}

	body_start := header_end + 4
	for len(buf) - body_start < content_length {
		n, err := net.recv_tcp(sock, tmp[:])
		if err != nil || n <= 0 {
			return {}, false
		}
		append(&buf, ..tmp[:n])
	}
	if content_length > 0 {
		req.body = string(buf[body_start:body_start + content_length])
	}
	return req, true
}

@(private)
status_reason :: proc(code: int) -> string {
	switch code {
	case 101:
		return "Switching Protocols"
	case 200:
		return "OK"
	case 201:
		return "Created"
	case 204:
		return "No Content"
	case 302:
		return "Found"
	case 303:
		return "See Other"
	case 400:
		return "Bad Request"
	case 401:
		return "Unauthorized"
	case 403:
		return "Forbidden"
	case 404:
		return "Not Found"
	case 405:
		return "Method Not Allowed"
	case 409:
		return "Conflict"
	case 413:
		return "Payload Too Large"
	case 429:
		return "Too Many Requests"
	case 501:
		return "Not Implemented"
	case 503:
		return "Service Unavailable"
	case:
		return "Internal Server Error"
	}
}

@(private)
write_http_response :: proc(sock: net.TCP_Socket, resp: Http_Response) {
	ct := resp.content_type if resp.content_type != "" else "application/json; charset=utf-8"
	b := strings.builder_make(0, 512, context.temp_allocator)
	fmt.sbprintf(
		&b,
		"HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Headers: Authorization, Content-Type, X-Awen-Workspace, X-Awen-Client\r\nAccess-Control-Allow-Methods: GET, POST, PUT, PATCH, DELETE, OPTIONS\r\nConnection: close\r\n",
		resp.status,
		status_reason(resp.status),
		ct,
		len(resp.body),
	)
	for h in resp.headers {
		fmt.sbprintf(&b, "%s: %s\r\n", h[0], h[1])
	}
	strings.write_string(&b, "\r\n")

	header := strings.to_string(b)
	_ = protocol.send_all(sock, transmute([]byte)header)
	if len(resp.body) > 0 {
		_ = protocol.send_all(sock, transmute([]byte)resp.body)
	}
}

get_cookie :: proc(req: Http_Request, name: string) -> string {
	raw, ok := req.headers["cookie"]
	if !ok || raw == "" {
		return ""
	}
	parts := strings.split(raw, ";", context.temp_allocator)
	for p in parts {
		trimmed := strings.trim_space(p)
		if eq := strings.index_byte(trimmed, '='); eq > 0 {
			if trimmed[:eq] == name {
				return trimmed[eq + 1:]
			}
		}
	}
	return ""
}

// Same-origin CSRF guard for cookie-authenticated unsafe requests (matches webauth.SameOrigin).
is_same_origin :: proc(srv: ^Server, req: Http_Request) -> bool {
	pub := strings.trim_right(srv.cfg.public_url, "/")
	if origin, has_origin := req.headers["origin"]; has_origin && origin != "" {
		o := strings.trim_right(origin, "/")
		if o == pub {
			return true
		}
		if host, has_host := req.headers["host"]; has_host && host != "" {
			if o == fmt.tprintf("https://%s", host) || o == fmt.tprintf("http://%s", host) {
				return true
			}
		}
		return false
	}
	if sec_fetch, has_sf := req.headers["sec-fetch-site"]; has_sf && sec_fetch != "" {
		return sec_fetch == "same-origin" || sec_fetch == "none"
	}
	return true
}

@(private)
extract_bearer_token :: proc(req: Http_Request) -> string {
	if auth, ok := req.headers["authorization"]; ok {
		if strings.has_prefix(auth, "Bearer ") || strings.has_prefix(auth, "bearer ") {
			return strings.trim_space(auth[7:])
		}
	}
	if tok := query_param(req.query, "token"); tok != "" {
		return tok
	}
	return ""
}

query_param :: proc(query: string, key: string) -> string {
	if query == "" {
		return ""
	}
	pairs := strings.split(query, "&", context.temp_allocator)
	for p in pairs {
		if eq := strings.index_byte(p, '='); eq >= 0 {
			if p[:eq] == key {
				return url_decode(p[eq + 1:], context.temp_allocator)
			}
		}
	}
	return ""
}

@(private)
hex_val :: proc(c: byte) -> (byte, bool) {
	switch c {
	case '0' ..= '9':
		return c - '0', true
	case 'a' ..= 'f':
		return c - 'a' + 10, true
	case 'A' ..= 'F':
		return c - 'A' + 10, true
	}
	return 0, false
}

url_decode :: proc(s: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, len(s), allocator)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '+' {
			strings.write_byte(&b, ' ')
		} else if c == '%' && i + 2 < len(s) {
			hi, ok1 := hex_val(s[i + 1])
			lo, ok2 := hex_val(s[i + 2])
			if ok1 && ok2 {
				strings.write_byte(&b, (hi << 4) | lo)
				i += 2
			} else {
				strings.write_byte(&b, c)
			}
		} else {
			strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}

@(private)
serve_static_spa :: proc(static_dir: string, req_path: string) -> (resp: Http_Response, ok: bool) {
	if static_dir == "" || strings.contains(req_path, "..") {
		return {}, false
	}
	clean := strings.trim_left(req_path, "/")
	if clean == "" {
		clean = "index.html"
	}
	full := fmt.tprintf("%s/%s", strings.trim_right(static_dir, "/"), clean)
	data, err := os.read_entire_file(full, context.temp_allocator)
	if err != nil {
		// SPA fallback to index.html for client-side routes (/<org-slug>/c/<channel>).
		index_path := fmt.tprintf("%s/index.html", strings.trim_right(static_dir, "/"))
		idx_data, ierr := os.read_entire_file(index_path, context.temp_allocator)
		if ierr != nil {
			return {}, false
		}
		return Http_Response{status = 200, content_type = "text/html; charset=utf-8", body = string(idx_data)}, true
	}

	ct := "application/octet-stream"
	if strings.has_suffix(full, ".html") {
		ct = "text/html; charset=utf-8"
	} else if strings.has_suffix(full, ".js") {
		ct = "application/javascript; charset=utf-8"
	} else if strings.has_suffix(full, ".css") {
		ct = "text/css; charset=utf-8"
	} else if strings.has_suffix(full, ".svg") {
		ct = "image/svg+xml"
	} else if strings.has_suffix(full, ".png") {
		ct = "image/png"
	} else if strings.has_suffix(full, ".json") {
		ct = "application/json; charset=utf-8"
	}
	return Http_Response{status = 200, content_type = ct, body = string(data)}, true
}

@(private)
handle_websocket_upgrade :: proc(srv: ^Server, sock: net.TCP_Socket, req: Http_Request) {
	defer net.close(sock)

	ws_id_hint := query_param(req.query, "workspace_id")
	auth_ctx := authenticate_request(srv, req, ws_id_hint, check_csrf = false)
	if !auth_ctx.ok {
		write_http_response(sock, json_error(auth_ctx.err_status, auth_ctx.err_msg))
		return
	}
	actor := auth_ctx.actor

	ws_key, has_key := req.headers["sec-websocket-key"]
	if !has_key || ws_key == "" {
		write_http_response(sock, json_error(400, "missing Sec-WebSocket-Key"))
		return
	}

	accept := protocol.compute_ws_accept(ws_key, context.temp_allocator)
	handshake := fmt.tprintf(
		"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n",
		accept,
	)
	if !protocol.send_all(sock, transmute([]byte)handshake) {
		return
	}

	conn_id := auth_ctx.session_id if auth_ctx.session_id != "" else auth_ctx.device_token_id
	client := hub_register(&srv.hub, sock, actor, conn_id)
	defer hub_unregister(&srv.hub, client)

	Hello_Frame :: struct {
		op:           string `json:"op"`,
		actor_id:     string `json:"actor_id"`,
		workspace_id: string `json:"workspace_id"`,
		latest_seq:   i64    `json:"latest_seq"`,
	}
	hello_bytes, _ := json.marshal(
		Hello_Frame{
			op           = "hello",
			actor_id     = actor.id,
			workspace_id = actor.workspace_id,
			latest_seq   = store_latest_seq(&srv.store),
		},
		allocator = context.temp_allocator,
	)
	_ = ws_send_text(client, string(hello_bytes))

	Client_Cmd :: struct {
		op:             string   `json:"op"`,
		channel_ids:    []string `json:"channel_ids"`,
		channel_id:     string   `json:"channel_id"`,
		status:         string   `json:"status"`,
		ts:             i64      `json:"ts"`,
		thread_root_id: string   `json:"thread_root_id"`,
		label:          string   `json:"label"`,
		state:          string   `json:"state"`,
		detail:         string   `json:"detail"`,
	}

	for sync.atomic_load(&srv.running) {
		free_all(context.temp_allocator)
		frame, ok := protocol.read_ws_frame(sock, context.temp_allocator)
		if !ok {
			break
		}
		#partial switch frame.opcode {
		case .Close:
			break
		case .Ping:
			_ = ws_send_pong(client, frame.payload)
		case .Text:
			cmd: Client_Cmd
			if uerr := json.unmarshal(frame.payload, &cmd, allocator = context.temp_allocator); uerr == nil {
				switch cmd.op {
				case "subscribe":
					hub_subscribe(&srv.hub, client, cmd.channel_ids)
				case "unsubscribe":
					hub_unsubscribe(&srv.hub, client, cmd.channel_ids)
				case "typing":
					if cmd.channel_id != "" {
						_, serr := server_send_typing(srv, actor, cmd.channel_id, cmd.thread_root_id, cmd.label)
						if serr != "" {
							Err_Frame :: struct {
								op:    string `json:"op"`,
								error: string `json:"error"`,
							}
							ebytes, _ := json.marshal(Err_Frame{op = "error", error = serr}, allocator = context.temp_allocator)
							_ = ws_send_text(client, string(ebytes))
						}
					}
				case "agent.status":
					_, _, serr := server_set_agent_status(srv, actor, cmd.channel_id, cmd.thread_root_id, cmd.state, cmd.detail)
					if serr != "" {
						Err_Frame :: struct {
							op:    string `json:"op"`,
							error: string `json:"error"`,
						}
						ebytes, _ := json.marshal(Err_Frame{op = "error", error = serr}, allocator = context.temp_allocator)
						_ = ws_send_text(client, string(ebytes))
					}
				case "presence":
					// {"op":"presence","state":"away"|"active"} after the person stops or
					// starts using the app; older clients send no state.
					if cmd.state == "away" || cmd.state == "active" {
						hub_set_client_presence(&srv.hub, client, cmd.state)
					} else {
						hub_broadcast_ephemeral(&srv.hub, actor.workspace_id, "", "presence", actor.id)
					}
				case "ping":
					Pong_Frame :: struct {
						op: string `json:"op"`,
						ts: i64    `json:"ts"`,
					}
					pbytes, _ := json.marshal(Pong_Frame{op = "pong", ts = cmd.ts}, allocator = context.temp_allocator)
					_ = ws_send_text(client, string(pbytes))
				}
			}
		}
		if frame.opcode == .Close {
			break
		}
	}
}
