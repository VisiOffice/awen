#+test
package server

import "core:crypto/rsa"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "awen:protocol"

@(private)
Mock_Issuer :: struct {
	members_status:  int,
	members_page1:   string,
	members_page2:   string,
	mu:              sync.Mutex,
	priv_key:        rsa.Private_Key,
	kid:             string,
	jwks_json:       string,
	issuer_url:      string,
	client_id:       string,
	client_secret:   string,
	last_nonce:      string,
	sub:             string,
	sid:             string,
	email:           string,
	name:            string,
	org_id:               string,
	org_member_ok:        bool,
	storage_reports:      int,
	last_storage_org_id:  string,
	last_storage_user_id: string,
	last_storage_bytes:   i64,
	push_wake_count:      int,
	last_push_body:       string,
	listen_sock:          net.TCP_Socket,
	bound_port:      int,
	running:         bool,
	thr:             ^thread.Thread,
}

@(private)
mock_issuer_loop :: proc(mi: ^Mock_Issuer) {
	for sync.atomic_load(&mi.running) {
		sock, _, err := net.accept_tcp(mi.listen_sock)
		if err != nil {
			if !sync.atomic_load(&mi.running) {
				break
			}
			continue
		}
		mock_issuer_handle(mi, sock)
		net.close(sock)
	}
}

@(private)
mock_issuer_handle :: proc(mi: ^Mock_Issuer, sock: net.TCP_Socket) {
	defer free_all(context.temp_allocator)
	req, ok := read_http_request(sock)
	if !ok {
		return
	}

	switch req.path {
	case "/.well-known/openid-configuration":
		Doc :: struct {
			issuer:                 string `json:"issuer"`,
			authorization_endpoint: string `json:"authorization_endpoint"`,
			token_endpoint:         string `json:"token_endpoint"`,
			jwks_uri:               string `json:"jwks_uri"`,
			userinfo_endpoint:      string `json:"userinfo_endpoint"`,
			end_session_endpoint:   string `json:"end_session_endpoint"`,
		}
		b, _ := json.marshal(
			Doc{
				issuer                 = mi.issuer_url,
				authorization_endpoint = fmt.tprintf("%s/oidc/authorize", mi.issuer_url),
				token_endpoint         = fmt.tprintf("%s/oidc/token", mi.issuer_url),
				jwks_uri               = fmt.tprintf("%s/oidc/jwks", mi.issuer_url),
				userinfo_endpoint      = fmt.tprintf("%s/oidc/userinfo", mi.issuer_url),
				end_session_endpoint   = fmt.tprintf("%s/oidc/end-session", mi.issuer_url),
			},
			allocator = context.temp_allocator,
		)
		write_http_response(sock, Http_Response{status = 200, body = string(b)})

	case "/oidc/jwks":
		write_http_response(sock, Http_Response{status = 200, body = mi.jwks_json})

	case "/oidc/token":
		// Verify HTTP Basic auth present
		if _, has := req.headers["authorization"]; !has {
			write_http_response(sock, Http_Response{status = 401, body = `{"error":"invalid_client"}`})
			return
		}
		now := protocol.now_unix()
		Claims :: struct {
			iss:              string `json:"iss"`,
			sub:              string `json:"sub"`,
			aud:              string `json:"aud"`,
			exp:              i64    `json:"exp"`,
			iat:              i64    `json:"iat"`,
			auth_time:        i64    `json:"auth_time"`,
			nonce:            string `json:"nonce"`,
			sid:              string `json:"sid"`,
			email:            string `json:"email"`,
			email_verified:   bool   `json:"email_verified"`,
			name:             string `json:"name"`,
			visi_entitlement: struct {
				plan: string `json:"plan"`,
			} `json:"visi_entitlement"`,
		}
		sync.mutex_lock(&mi.mu)
		nonce := mi.last_nonce
		sync.mutex_unlock(&mi.mu)
		cbytes, _ := json.marshal(
			Claims{
				iss              = mi.issuer_url,
				sub              = mi.sub,
				aud              = mi.client_id,
				exp              = now + 300,
				iat              = now,
				auth_time        = now,
				nonce            = nonce,
				sid              = mi.sid,
				email            = mi.email,
				email_verified   = true,
				name             = mi.name,
				visi_entitlement = {plan = "bundle"},
			},
			allocator = context.temp_allocator,
		)
		id_tok, _ := protocol.sign_rs256_jwt(&mi.priv_key, mi.kid, "JWT", string(cbytes), context.temp_allocator)
		Tok_Resp :: struct {
			access_token: string `json:"access_token"`,
			token_type:   string `json:"token_type"`,
			id_token:     string `json:"id_token"`,
		}
		rbytes, _ := json.marshal(Tok_Resp{access_token = "opaque_5m", token_type = "Bearer", id_token = id_tok}, allocator = context.temp_allocator)
		write_http_response(sock, Http_Response{status = 200, body = string(rbytes)})

	case "/api/apps/organisations":
		sync.mutex_lock(&mi.mu)
		member_ok := mi.org_member_ok
		sync.mutex_unlock(&mi.mu)

		if !member_ok {
			write_http_response(sock, Http_Response{status = 403, body = `{"error":"not_a_member"}`})
			return
		}
		Resp :: struct {
			organisations: []Visi_Org_Item `json:"organisations"`,
		}
		rbytes, _ := json.marshal(
			Resp{
				organisations = {
					Visi_Org_Item{
						organisation_id     = mi.org_id,
						name                = "Quarry Labs",
						role                = "owner",
						storage_limit_bytes = 16106127360,
						sign_in_policy      = Visi_Org_Policy{require_passkey = false, session_max_age = 3600},
					},
				},
			},
			allocator = context.temp_allocator,
		)
		write_http_response(sock, Http_Response{status = 200, body = string(rbytes)})

	case "/api/apps/organisations/org-members-1/members":
		// Two pages, then whatever the test asks for.
		sync.mutex_lock(&mi.mu)
		st, page1, page2 := mi.members_status, mi.members_page1, mi.members_page2
		sync.mutex_unlock(&mi.mu)
		if _, has := req.headers["authorization"]; !has {
			st = 401
		}
		body := page2 if strings.contains(req.query, "cursor=c2") else page1
		write_http_response(sock, Http_Response{status = st, body = body if st == 200 else `{"error":"app_not_permitted"}`})

	case "/api/apps/organisation-storage":
		if _, has := req.headers["authorization"]; !has {
			write_http_response(sock, Http_Response{status = 401, body = `{"error":"unauthorized"}`})
			return
		}
		Storage_Req :: struct {
			organisation_id: string `json:"organisation_id"`,
			user_id:         string `json:"user_id"`,
			used_bytes:      i64    `json:"used_bytes"`,
			reported_at:     string `json:"reported_at"`,
		}
		sr: Storage_Req
		if err := json.unmarshal(transmute([]byte)req.body, &sr, allocator = context.temp_allocator); err != nil {
			write_http_response(sock, Http_Response{status = 422, body = `{"error":"invalid_payload"}`})
			return
		}
		sync.mutex_lock(&mi.mu)
		mi.storage_reports += 1
		mi.last_storage_org_id = strings.clone(sr.organisation_id)
		mi.last_storage_user_id = strings.clone(sr.user_id)
		mi.last_storage_bytes = sr.used_bytes
		sync.mutex_unlock(&mi.mu)
		write_http_response(sock, Http_Response{status = 200, body = `{"applied":true}`})

	case "/mock-push-webhook":
		sync.mutex_lock(&mi.mu)
		mi.push_wake_count += 1
		mi.last_push_body = strings.clone(req.body)
		sync.mutex_unlock(&mi.mu)
		write_http_response(sock, Http_Response{status = 200, body = `{"ok":true}`})

	case:
		write_http_response(sock, Http_Response{status = 404, body = `{"error":"not_found"}`})
	}
}

@(private)
raw_http_call :: proc(
	port: int,
	method: string,
	path: string,
	extra_headers: []string,
	body: string,
) -> (
	status: int,
	headers: map[string]string,
	set_cookies: []string,
	resp_body: string,
	ok: bool,
) {
	sock, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	if derr != nil {
		return 0, nil, nil, "", false
	}
	defer net.close(sock)

	b := strings.builder_make(0, 512, context.temp_allocator)
	fmt.sbprintf(&b, "%s %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n", method, path, port)
	has_ct := false
	for h in extra_headers {
		if strings.has_prefix(strings.to_lower(h, context.temp_allocator), "content-type:") {
			has_ct = true
		}
		fmt.sbprintf(&b, "%s\r\n", h)
	}
	if !has_ct {
		strings.write_string(&b, "Content-Type: application/json\r\n")
	}
	fmt.sbprintf(&b, "Content-Length: %d\r\nConnection: close\r\n\r\n%s", len(body), body)
	if !protocol.send_all(sock, transmute([]byte)strings.to_string(b)) {
		return 0, nil, nil, "", false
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
		return 0, nil, nil, "", false
	}
	lines := strings.split(text[:sep], "\r\n", context.temp_allocator)
	parts := strings.split(lines[0], " ", context.temp_allocator)
	if len(parts) < 2 {
		return 0, nil, nil, "", false
	}
	code, cok := strconv.parse_int(parts[1])
	if !cok {
		return 0, nil, nil, "", false
	}
	hdrs := make(map[string]string, 16, context.temp_allocator)
	cookies := make([dynamic]string, context.temp_allocator)
	for i := 1; i < len(lines); i += 1 {
		if colon := strings.index_byte(lines[i], ':'); colon > 0 {
			k := strings.to_lower(strings.trim_space(lines[i][:colon]), context.temp_allocator)
			v := strings.trim_space(lines[i][colon + 1:])
			hdrs[k] = v
			if k == "set-cookie" {
				append(&cookies, v)
			}
		}
	}
	return code, hdrs, cookies[:], text[sep + 4:], true
}

@(private)
extract_cookie_pair :: proc(set_cookies: []string, name: string) -> string {
	prefix := fmt.tprintf("%s=", name)
	for sc in set_cookies {
		semi := strings.index_byte(sc, ';')
		pair := sc[:semi] if semi >= 0 else sc
		if strings.has_prefix(pair, prefix) {
			return pair
		}
	}
	return ""
}

@(test)
test_oidc_visioffice_orgs_dms_reactions_unreads_and_backchannel_logout :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Start mock accounts.visioffice.app OIDC + Organisations server with real RS256 key.
	mi := new(Mock_Issuer)
	defer free(mi)
	testing.expect(t, rsa.private_key_generate(&mi.priv_key, 1024), "RSA test keygen should succeed")
	defer rsa.private_key_clear(&mi.priv_key)

	mi.kid = "grid-key-1"
	jwks_str, jok := protocol.export_jwks_json(&mi.priv_key, mi.kid, context.temp_allocator)
	testing.expect(t, jok)
	mi.jwks_json = jwks_str
	mi.client_id = "vgc_awen_test"
	mi.client_secret = "secret_not_logged_123"
	mi.sub = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
	mi.sid = "sid_browser_999"
	mi.email = "ryan@quarry.example"
	mi.name = "Ryan"
	mi.org_id = "11111111-2222-3333-4444-555555555555"
	mi.org_member_ok = true

	lsock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	mi.listen_sock = lsock
	bep, _ := net.bound_endpoint(lsock)
	mi.bound_port = bep.port
	mi.issuer_url = fmt.tprintf("http://127.0.0.1:%d", mi.bound_port)
	mi.running = true
	mi.thr = thread.create_and_start_with_poly_data(mi, mock_issuer_loop)
	defer {
		sync.atomic_store(&mi.running, false)
		_ = net.shutdown(mi.listen_sock, .Both)
		net.close(mi.listen_sock)
		thread.join(mi.thr)
		thread.destroy(mi.thr)
	}

	// 2. Start Awen server in AWEN_AUTH_MODE=oidc + AWEN_VISIOFFICE_ORGS=true.
	srv := new(Server)
	defer free(srv)
	err := server_init(
		srv,
		Config{
			host               = "127.0.0.1",
			port               = 0,
			auth_mode          = "oidc",
			oidc_issuer        = mi.issuer_url,
			oidc_client_id     = mi.client_id,
			oidc_client_secret = mi.client_secret,
			visioffice_orgs    = true,
			org_recheck_secs   = 1, // 1s for fast periodic membership re-check test!
			push = Push_Config{
				webhook_url    = fmt.tprintf("%s/mock-push-webhook", mi.issuer_url),
				webhook_secret = "push_sec_test",
			},
		},
	)
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	// Local bootstrap must be blocked in OIDC mode.
	st: int
	hdrs: map[string]string
	cookies: []string
	body: string
	ok: bool
	st, _, _, _, ok = raw_http_call(port, "POST", "/v1/auth/bootstrap", nil, `{"slug":"x","handle":"y"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 3. Begin login: GET /auth/login?return=/quarry-labs
	st, hdrs, cookies, _, ok = raw_http_call(port, "GET", "/auth/login?return=/quarry-labs", nil, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 302)
	loc := hdrs["location"]
	testing.expect(t, strings.contains(loc, "code_challenge_method=S256"))
	testing.expect(t, strings.contains(loc, "scope=openid+email+profile"))

	qidx := strings.index_byte(loc, '?')
	auth_q := loc[qidx + 1:]
	state := query_param(auth_q, "state")
	nonce := query_param(auth_q, "nonce")
	testing.expect(t, state != "" && nonce != "")
	sync.mutex_lock(&mi.mu)
	mi.last_nonce = nonce
	sync.mutex_unlock(&mi.mu)

	signin_cookie := extract_cookie_pair(cookies, "awen_signin")
	testing.expect(t, signin_cookie != "", "signin transaction cookie must be set")

	// 4. Complete callback: GET /auth/callback?code=c1&state=...&iss=...
	cb_path := fmt.tprintf(
		"/auth/callback?code=auth_code_1&state=%s&iss=%s",
		protocol.form_url_encode(state),
		protocol.form_url_encode(mi.issuer_url),
	)
	st, hdrs, cookies, _, ok = raw_http_call(port, "GET", cb_path, {fmt.tprintf("Cookie: %s", signin_cookie)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 302)
	testing.expect_value(t, hdrs["location"], "/quarry-labs")

	sess_cookie := extract_cookie_pair(cookies, "awen_session")
	testing.expect(t, sess_cookie != "", "opaque session cookie must be set")
	cookie_hdr := fmt.tprintf("Cookie: %s", sess_cookie)

	// 5. Verify GET /api/auth/session returns suite shape + synced VisiOffice workspace!
	st, _, _, body, ok = raw_http_call(port, "GET", "/api/auth/session", {cookie_hdr}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"signedIn":true`))
	testing.expect(t, strings.contains(body, `"quarry-labs"`))

	Sess_Resp :: struct {
		workspaces: []protocol.Workspace `json:"workspaces"`,
	}
	sr: Sess_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(sr.workspaces), 1)
	ws := sr.workspaces[0]
	testing.expect_value(t, ws.external_org_id, mi.org_id)
	testing.expect_value(t, ws.role, "owner")

	// 6. Spawn AI agent, open 1:1 DM (verify dedup), post message, add/read/remove reaction, verify server unread_count!
	st, _, _, body, ok = raw_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws.id),
		{cookie_hdr},
		`{"handle":"scout","display_name":"Scout"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agt: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agt, allocator = context.temp_allocator) == nil)

	// Create 1:1 DM with Scout agent (first call 201, second call 200 same channel ID!).
	DM_Req :: struct {
		participant_actor_ids: []string `json:"participant_actor_ids"`,
	}
	dm_bytes, _ := json.marshal(DM_Req{participant_actor_ids = {agt.actor.id}}, allocator = context.temp_allocator)
	st, _, _, body, ok = raw_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/dms", ws.id), {cookie_hdr}, string(dm_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	dm1: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &dm1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, dm1.kind, "dm")

	st, _, _, body, ok = raw_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/dms", ws.id), {cookie_hdr}, string(dm_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, dm1.id), "DM must deduplicate by dm_key")

	// Agent posts a message in the DM -> Ryan has unread_count=1 and reactions hydrate on GET /messages!
	st, _, _, body, ok = raw_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", dm1.id),
		{fmt.tprintf("Authorization: Bearer %s", agt.token)},
		`{"body":"Hello Ryan via DM"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	dm_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &dm_msg, allocator = context.temp_allocator) == nil)

	// Add reaction -> verify GET /messages hydrates reactions!
	st, _, _, _, ok = raw_http_call(port, "POST", fmt.tprintf("/v1/messages/%s/reactions", dm_msg.id), {cookie_hdr}, `{"emoji":"rocket"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	st, _, _, body, ok = raw_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/messages", dm1.id), {cookie_hdr}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"emoji":"rocket"`), "GET /messages must hydrate reactions")

	// Remove reaction
	st, _, _, _, ok = raw_http_call(port, "DELETE", fmt.tprintf("/v1/messages/%s/reactions/rocket", dm_msg.id), {cookie_hdr}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Verify unread_count == 1 on DM channel before mark-read, then 0 after!
	st, _, _, body, ok = raw_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/channels", ws.id), {cookie_hdr}, "")
	testing.expect(t, ok)
	testing.expect(t, strings.contains(body, `"unread_count":1`), "DM should report unread_count:1")

	Rd_Req :: struct {
		last_read_seq: i64 `json:"last_read_seq"`,
	}
	rd_bytes, _ := json.marshal(Rd_Req{last_read_seq = dm_msg.seq}, allocator = context.temp_allocator)
	st, _, _, _, ok = raw_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/read", dm1.id), {cookie_hdr}, string(rd_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	st, _, _, body, ok = raw_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/channels", ws.id), {cookie_hdr}, "")
	testing.expect(t, ok)
	testing.expect(t, !strings.contains(body, `"unread_count":1`), "unread_count should clear after mark-read")

	// 7. Push device registration (blind-wake APNs)
	st, _, _, body, ok = raw_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/me/push-devices?workspace_id=%s", ws.id),
		{cookie_hdr},
		`{"platform":"apns","device_token":"apns_hex_token_123"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	testing.expect(t, strings.contains(body, `"blind_wake":true`))

	// 7b. Upload attachments (human + owned AI agent) and verify VisiOffice organisation-storage reporting to Grid!
	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/uploads", dm1.id),
		{cookie_hdr, fmt.tprintf("Origin: http://127.0.0.1:%d", port)},
		`{"filename":"report.pdf","mime_type":"application/pdf","byte_size":4096}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/uploads", dm1.id),
		{fmt.tprintf("Authorization: Bearer %s", agt.token)},
		`{"filename":"agent-chart.png","mime_type":"image/png","byte_size":1024}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	rep_sent, rep_ok := report_all_visioffice_org_storage(srv)
	testing.expect_value(t, rep_sent, 1)
	testing.expect_value(t, rep_ok, 1)
	sync.mutex_lock(&mi.mu)
	testing.expect_value(t, mi.storage_reports, 1)
	testing.expect_value(t, mi.last_storage_org_id, mi.org_id)
	testing.expect_value(t, mi.last_storage_user_id, mi.sub)
	testing.expect_value(t, mi.last_storage_bytes, i64(5120))
	sync.mutex_unlock(&mi.mu)

	// 8. Cookie-authenticated WebSocket + Back-Channel Logout (RS256 logout+jwt + jti replay guard + WS close)!
	ws_sock, wserr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	testing.expect(t, wserr == nil)
	defer net.close(ws_sock)

	ws_req := fmt.tprintf(
		"GET /v1/ws?workspace_id=%s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n%s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
		ws.id,
		port,
		cookie_hdr,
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
	testing.expect(t, strings.contains(string(hs_buf[:]), "101 Switching Protocols"))
	_, hok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, hok)

	// Mint valid RS256 back-channel logout_token
	now := protocol.now_unix()
	Logout_Payload :: struct {
		iss:    string `json:"iss"`,
		aud:    string `json:"aud"`,
		iat:    i64    `json:"iat"`,
		exp:    i64    `json:"exp"`,
		jti:    string `json:"jti"`,
		sub:    string `json:"sub"`,
		sid:    string `json:"sid"`,
		events: map[string]struct{} `json:"events"`,
	}
	ev_map := make(map[string]struct{}, 1, context.temp_allocator)
	ev_map[BACKCHANNEL_LOGOUT_EVENT] = {}
	lp_bytes, _ := json.marshal(
		Logout_Payload{
			iss    = mi.issuer_url,
			aud    = mi.client_id,
			iat    = now,
			exp    = now + 120,
			jti    = "jti_unique_1",
			sub    = mi.sub,
			sid    = mi.sid,
			events = ev_map,
		},
		allocator = context.temp_allocator,
	)
	logout_jwt, lok := protocol.sign_rs256_jwt(&mi.priv_key, mi.kid, "logout+jwt", string(lp_bytes), context.temp_allocator)
	testing.expect(t, lok)

	form := fmt.tprintf("logout_token=%s", protocol.form_url_encode(logout_jwt))
	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		"/auth/backchannel-logout",
		{"Content-Type: application/x-www-form-urlencoded"},
		form,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Replay same jti must be refused with 400!
	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		"/auth/backchannel-logout",
		{"Content-Type: application/x-www-form-urlencoded"},
		form,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// Session must now be signed out!
	st, _, _, body, ok = raw_http_call(port, "GET", "/api/auth/session", {cookie_hdr}, "")
	testing.expect(t, ok)
	testing.expect(t, strings.contains(body, `"signedIn":false`))

	// WebSocket must receive Close or EOF from back-channel logout!
	close_f, cok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, !cok || close_f.opcode == .Close, "WS should close on back-channel logout")

	// 9. Native mobile handoff flow: GET /auth/login?client=native -> awen://auth/callback?code=... -> POST /auth/native/exchange -> Bearer awen_dev_*!
	st, hdrs, cookies, _, ok = raw_http_call(port, "GET", "/auth/login?client=native", nil, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 302)
	loc_nat := hdrs["location"]
	q_nat := loc_nat[strings.index_byte(loc_nat, '?') + 1:]
	sync.mutex_lock(&mi.mu)
	mi.last_nonce = query_param(q_nat, "nonce")
	sync.mutex_unlock(&mi.mu)
	sc_nat := extract_cookie_pair(cookies, "awen_signin")
	cb_nat := fmt.tprintf(
		"/auth/callback?code=auth_code_native&state=%s&iss=%s",
		protocol.form_url_encode(query_param(q_nat, "state")),
		protocol.form_url_encode(mi.issuer_url),
	)
	st, hdrs, _, _, ok = raw_http_call(port, "GET", cb_nat, {fmt.tprintf("Cookie: %s", sc_nat)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 302)
	nat_redir := hdrs["location"]
	testing.expect(t, strings.has_prefix(nat_redir, "awen://auth/callback?code="), "native callback must hand off one-time code to awen://")
	one_time_code := query_param(nat_redir[strings.index_byte(nat_redir, '?') + 1:], "code")
	testing.expect(t, one_time_code != "")

	Exch_Req :: struct {
		code:     string `json:"code"`,
		platform: string `json:"platform"`,
		label:    string `json:"label"`,
	}
	ex_bytes, _ := json.marshal(Exch_Req{code = one_time_code, platform = "ios", label = "iPhone 16"}, allocator = context.temp_allocator)
	st, _, _, body, ok = raw_http_call(port, "POST", "/auth/native/exchange", nil, string(ex_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	Exch_Resp :: struct {
		device_token:    string               `json:"device_token"`,
		device_token_id: string               `json:"device_token_id"`,
		workspaces:      []protocol.Workspace `json:"workspaces"`,
	}
	ex_resp: Exch_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ex_resp, allocator = context.temp_allocator) == nil)
	testing.expect(t, strings.has_prefix(ex_resp.device_token, "awen_dev_"))
	testing.expect_value(t, len(ex_resp.workspaces), 1)

	// One-time code cannot be replayed
	st, _, _, _, ok = raw_http_call(port, "POST", "/auth/native/exchange", nil, string(ex_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	// Device token authenticates /v1/me and /v1/me/push-devices
	dev_auth := fmt.tprintf("Authorization: Bearer %s", ex_resp.device_token)
	st, _, _, body, ok = raw_http_call(port, "GET", "/v1/me", {dev_auth, fmt.tprintf("X-Awen-Workspace: %s", ws.id)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"quarry-labs"`))

	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		"/v1/me/push-devices",
		{dev_auth, fmt.tprintf("X-Awen-Workspace: %s", ws.id)},
		`{"platform":"apns","device_token":"apns_hex_token_123","blind_wake":true}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	// Agent posts a sensitive message while Ryan is offline -> blind-wake push fires with ZERO message body!
	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", dm1.id),
		{fmt.tprintf("Authorization: Bearer %s", agt.token)},
		`{"body":"Top secret board deck numbers"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	// Wait up to 2s for async blind-wake worker thread
	got_push := false
	push_payload := ""
	for _ in 0 ..< 40 {
		sync.mutex_lock(&mi.mu)
		if mi.push_wake_count > 0 {
			got_push = true
			push_payload = mi.last_push_body
		}
		sync.mutex_unlock(&mi.mu)
		if got_push {
			break
		}
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, got_push, "offline registered mobile device must receive blind-wake push")
	testing.expect(t, strings.contains(push_payload, `"awen_wake":true`), "wake payload must set awen_wake")
	testing.expect(t, strings.contains(push_payload, `"apns_hex_token_123"`), "wake payload must target registered device")
	testing.expect(t, !strings.contains(push_payload, "Top secret"), "blind-wake push MUST NEVER include message text")

	// 9b. Native sign-out: the device token is revoked and Accounts' end_session_endpoint
	// from discovery is returned for the app to open.
	st, _, _, body, ok = raw_http_call(port, "POST", "/auth/logout", {dev_auth}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(
		t,
		strings.contains(body, fmt.tprintf(`"signout_url":"%s/oidc/end-session?client_id=`, mi.issuer_url)),
		"sign-out must use end_session_endpoint from discovery",
	)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/me", {dev_auth, fmt.tprintf("X-Awen-Workspace: %s", ws.id)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	// 9c. Sign-up is Accounts' page, not Awen's.
	st, hdrs, _, _, ok = raw_http_call(port, "GET", "/auth/signup", nil, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 302)
	testing.expect_value(t, hdrs["location"], fmt.tprintf("%s/signup", mi.issuer_url))

	// 10. Periodic membership re-check test: sign in again, then remove user from org in mock Grid!
	st, hdrs, cookies, _, ok = raw_http_call(port, "GET", "/auth/login", nil, "")
	testing.expect_value(t, st, 302)
	loc2 := hdrs["location"]
	q2 := loc2[strings.index_byte(loc2, '?') + 1:]
	sync.mutex_lock(&mi.mu)
	mi.last_nonce = query_param(q2, "nonce")
	sync.mutex_unlock(&mi.mu)
	sc2 := extract_cookie_pair(cookies, "awen_signin")
	cb2 := fmt.tprintf(
		"/auth/callback?code=auth_code_2&state=%s&iss=%s",
		protocol.form_url_encode(query_param(q2, "state")),
		protocol.form_url_encode(mi.issuer_url),
	)
	st, _, cookies, _, ok = raw_http_call(port, "GET", cb2, {fmt.tprintf("Cookie: %s", sc2)}, "")
	testing.expect_value(t, st, 302)
	sess2 := extract_cookie_pair(cookies, "awen_session")
	c2_hdr := fmt.tprintf("Cookie: %s", sess2)

	// Wait >1s so org_recheck_secs expires, then revoke org membership in mock Grid!
	time.sleep(1200 * time.Millisecond)
	sync.mutex_lock(&mi.mu)
	mi.org_member_ok = false
	sync.mutex_unlock(&mi.mu)

	st, _, _, _, ok = raw_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/channels", ws.id), {c2_hdr}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)
}

@(test)
test_org_sync_announces_added_renamed_and_reactivated_actors :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)

	sync_user :: proc(srv: ^Server, name: string, orgs: []External_Org_Spec) -> []protocol.Event {
		user, err := store_upsert_user(&srv.store, "https://issuer.test", "sub-alex", "alex@example.com", name, "")
		assert(err == "")
		events := make([dynamic]protocol.Event, context.temp_allocator)
		_ = store_sync_external_orgs(&srv.store, user, orgs, events = &events)
		return events[:]
	}
	org := []External_Org_Spec{{organisation_id = "org-live-1", name = "Live Org", role = "member"}}

	// Added: the event carries the whole actor and no channel, so everyone in the workspace gets it.
	evts := sync_user(srv, "Alex", org)
	testing.expect_value(t, len(evts), 1)
	testing.expect_value(t, evts[0].type, "actor.updated")
	testing.expect_value(t, evts[0].channel_id, "")
	added: protocol.Actor
	testing.expect(t, json.unmarshal(transmute([]byte)evts[0].payload_json, &added, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, added.display_name, "Alex")
	testing.expect_value(t, added.id, evts[0].actor_id)

	// Signing in again with nothing changed says nothing.
	testing.expect_value(t, len(sync_user(srv, "Alex", org)), 0)

	// Renamed.
	evts = sync_user(srv, "Alex P", org)
	testing.expect_value(t, len(evts), 1)
	testing.expect(t, strings.contains(evts[0].payload_json, `"Alex P"`))

	// Left, then came back.
	testing.expect_value(t, len(sync_user(srv, "Alex P", nil)), 0)
	evts = sync_user(srv, "Alex P", org)
	testing.expect_value(t, len(evts), 1)
	testing.expect_value(t, evts[0].actor_id, added.id)
}

@(test)
test_org_members_sync_adds_updates_and_removes_people :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	mi := new(Mock_Issuer)
	defer free(mi)
	lsock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	mi.listen_sock = lsock
	bep, _ := net.bound_endpoint(lsock)
	mi.bound_port = bep.port
	mi.issuer_url = fmt.tprintf("http://127.0.0.1:%d", mi.bound_port)
	mi.running = true
	mi.thr = thread.create_and_start_with_poly_data(mi, mock_issuer_loop)
	defer {
		sync.atomic_store(&mi.running, false)
		_ = net.shutdown(mi.listen_sock, .Both)
		net.close(mi.listen_sock)
		thread.join(mi.thr)
		thread.destroy(mi.thr)
	}

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0, oidc_issuer = mi.issuer_url, oidc_client_id = "c", oidc_client_secret = "s"}), "")
	server_start_async(srv)
	defer server_stop(srv)

	// The owner has signed in; Alex and Sam have not.
	owner, _ := store_upsert_user(&srv.store, mi.issuer_url, "sub-owner", "owner@example.com", "Olive", `{"plan":"bundle"}`)
	_ = store_sync_external_orgs(&srv.store, owner, {{organisation_id = "org-members-1", name = "Members Org", role = "owner"}})
	ws: protocol.Workspace
	for _, w in srv.store.workspaces {
		if w.external_org_id == "org-members-1" { ws = w }
	}

	set :: proc(mi: ^Mock_Issuer, status: int, page1, page2: string) {
		sync.mutex_lock(&mi.mu)
		mi.members_status, mi.members_page1, mi.members_page2 = status, page1, page2
		sync.mutex_unlock(&mi.mu)
	}
	// Status by display name, "" when absent.
	status_of :: proc(srv: ^Server, ws_id, name: string) -> string {
		for a in store_list_actors(&srv.store, ws_id) {
			if a.display_name == name { return a.status }
		}
		return ""
	}
	// Makes everyone look verified long ago, so a leaver is not taken for a new arrival.
	age_all :: proc(srv: ^Server) {
		for k, wm in srv.store.workspace_members {
			w := wm
			w.last_verified_at = 1
			srv.store.workspace_members[k] = w
		}
	}
	OWNER :: `{"sub":"sub-owner","name":"Olive","email":"owner@example.com","role":"owner"}`
	ALEX :: `{"sub":"sub-alex","name":"Alex","email":"alex@example.com","role":"member"}`
	SAM :: `{"sub":"sub-sam","name":"Sam","email":"sam@example.com","role":"member"}`

	// Without the permission nothing changes.
	set(mi, 403, "", "")
	testing.expect_value(t, sync_org_members(srv, ws), 403)
	testing.expect_value(t, len(store_list_actors(&srv.store, ws.id)), 1)

	// Both pages are added, and nothing is lost from the owner's sign-in.
	set(mi, 200, `{"members":[` + OWNER + `,` + ALEX + `],"next_cursor":"c2"}`, `{"members":[` + SAM + `],"next_cursor":null}`)
	testing.expect_value(t, sync_org_members(srv, ws), 200)
	testing.expect_value(t, status_of(srv, ws.id, "Alex"), "active")
	testing.expect_value(t, status_of(srv, ws.id, "Sam"), "active")
	testing.expect_value(t, len(store_list_actors(&srv.store, ws.id)), 3)
	testing.expect_value(t, srv.store.users[owner.id].entitlement_json, `{"plan":"bundle"}`)

	// A second pass with no change adds no events.
	seq := srv.store.next_seq
	testing.expect_value(t, sync_org_members(srv, ws), 200)
	testing.expect_value(t, srv.store.next_seq, seq)

	// A broken second page or an empty list removes nobody.
	age_all(srv)
	set(mi, 200, `{"members":[` + OWNER + `],"next_cursor":"c2"}`, `not json`)
	_ = sync_org_members(srv, ws)
	set(mi, 200, `{"members":[],"next_cursor":null}`, "")
	_ = sync_org_members(srv, ws)
	testing.expect_value(t, status_of(srv, ws.id, "Sam"), "active")

	// Sam leaves the organisation.
	set(mi, 200, `{"members":[` + OWNER + `,` + ALEX + `],"next_cursor":null}`, "")
	testing.expect_value(t, sync_org_members(srv, ws), 200)
	testing.expect_value(t, status_of(srv, ws.id, "Sam"), "revoked")
	testing.expect_value(t, status_of(srv, ws.id, "Alex"), "active")

	// Someone verified after the list was asked for is not removed.
	started := protocol.now_unix()
	late := []Visi_Org_Member{{sub = "sub-owner", name = "Olive", email = "owner@example.com", role = "owner"}}
	for k, wm in srv.store.workspace_members {
		w := wm
		w.last_verified_at = started
		srv.store.workspace_members[k] = w
	}
	events := make([dynamic]protocol.Event, context.temp_allocator)
	testing.expect_value(t, len(store_apply_org_members(&srv.store, mi.issuer_url, ws.id, late, started, &events)), 0)

	// Someone an admin removed in Awen stays removed.
	owner_act, alex_id: string
	for a in store_list_actors(&srv.store, ws.id) {
		if a.display_name == "Alex" { alex_id = a.id }
		if a.display_name == "Olive" { owner_act = a.id }
	}
	_, rerr := store_revoke_actor(&srv.store, srv.store.actors[owner_act], ws.id, alex_id)
	testing.expect_value(t, rerr, "")
	testing.expect_value(t, sync_org_members(srv, ws), 200)
	testing.expect_value(t, status_of(srv, ws.id, "Alex"), "revoked")

	// Sam comes back.
	set(mi, 200, `{"members":[` + OWNER + `,` + ALEX + `,` + SAM + `],"next_cursor":null}`, "")
	testing.expect_value(t, sync_org_members(srv, ws), 200)
	testing.expect_value(t, status_of(srv, ws.id, "Sam"), "active")
}
