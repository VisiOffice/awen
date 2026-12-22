#+test
package server

import "core:crypto/rsa"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "awen:protocol"

@(private)
Integrations_Mock_Accounts :: struct {
	mu:                  sync.Mutex,
	priv_key:            rsa.Private_Key,
	kid:                 string,
	jwks_json:           string,
	issuer_url:          string,
	client_id:           string,
	client_secret:       string,
	members_by_org:      map[string]string,
	members_fetch_count: int,
	listen_sock:         net.TCP_Socket,
	bound_port:          int,
	running:             bool,
	thr:                 ^thread.Thread,
}

@(private)
integrations_mock_loop :: proc(m: ^Integrations_Mock_Accounts) {
	for sync.atomic_load(&m.running) {
		sock, _, err := net.accept_tcp(m.listen_sock)
		if err != nil {
			if !sync.atomic_load(&m.running) {
				break
			}
			continue
		}
		integrations_mock_handle(m, sock)
		net.close(sock)
	}
}

@(private)
integrations_mock_handle :: proc(m: ^Integrations_Mock_Accounts, sock: net.TCP_Socket) {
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
				issuer                 = m.issuer_url,
				authorization_endpoint = fmt.tprintf("%s/oidc/authorize", m.issuer_url),
				token_endpoint         = fmt.tprintf("%s/oidc/token", m.issuer_url),
				jwks_uri               = fmt.tprintf("%s/oidc/jwks", m.issuer_url),
				userinfo_endpoint      = fmt.tprintf("%s/oidc/userinfo", m.issuer_url),
				end_session_endpoint   = fmt.tprintf("%s/oidc/end-session", m.issuer_url),
			},
			allocator = context.temp_allocator,
		)
		write_http_response(sock, Http_Response{status = 200, body = string(b)})

	case "/oidc/jwks":
		sync.mutex_lock(&m.mu)
		jwks := m.jwks_json
		sync.mutex_unlock(&m.mu)
		write_http_response(sock, Http_Response{status = 200, body = jwks})

	case:
		// Handle GET /api/apps/organisations/<org_id>/members
		prefix :: "/api/apps/organisations/"
		suffix :: "/members"
		if strings.has_prefix(req.path, prefix) && strings.has_suffix(req.path, suffix) {
			if _, has_auth := req.headers["authorization"]; !has_auth {
				write_http_response(sock, Http_Response{status = 401, body = `{"error":"invalid_client"}`})
				return
			}
			org_id := req.path[len(prefix):len(req.path) - len(suffix)]
			sync.mutex_lock(&m.mu)
			m.members_fetch_count += 1
			body, found := m.members_by_org[org_id]
			sync.mutex_unlock(&m.mu)
			if !found {
				write_http_response(sock, Http_Response{status = 404, body = `{"error":"not_found"}`})
				return
			}
			write_http_response(sock, Http_Response{status = 200, body = body})
			return
		}
		write_http_response(sock, Http_Response{status = 404, body = `{"error":"not_found"}`})
	}
}

@(private)
integrations_start_mock_accounts :: proc(t: ^testing.T) -> ^Integrations_Mock_Accounts {
	m := new(Integrations_Mock_Accounts)
	m.members_by_org = make(map[string]string)
	testing.expect(t, rsa.private_key_generate(&m.priv_key, 1024), "RSA test keygen should succeed")
	m.kid = "acct-bridge-key-1"
	jwks_str, jok := protocol.export_jwks_json(&m.priv_key, m.kid, context.allocator)
	testing.expect(t, jok)
	m.jwks_json = jwks_str
	m.client_id = "vgc_awen_bridge_test"
	m.client_secret = "secret_bridge_test_123"

	lsock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	m.listen_sock = lsock
	bep, _ := net.bound_endpoint(lsock)
	m.bound_port = bep.port
	m.issuer_url = fmt.aprintf("http://127.0.0.1:%d", m.bound_port)
	m.running = true
	m.thr = thread.create_and_start_with_poly_data(m, integrations_mock_loop)
	return m
}

@(private)
integrations_stop_mock_accounts :: proc(m: ^Integrations_Mock_Accounts) {
	sync.atomic_store(&m.running, false)
	_ = net.shutdown(m.listen_sock, .Both)
	net.close(m.listen_sock)
	thread.join(m.thr)
	thread.destroy(m.thr)
	rsa.private_key_clear(&m.priv_key)
	delete(m.jwks_json)
	delete(m.issuer_url)
	delete(m.members_by_org)
	free(m)
}

@(private)
sign_bridge_jwt :: proc(
	t: ^testing.T,
	priv_key: ^rsa.Private_Key,
	kid: string,
	payload_json: string,
	typ := "at+jwt",
) -> string {
	tok, ok := protocol.sign_rs256_jwt(priv_key, kid, typ, payload_json, context.temp_allocator)
	testing.expect(t, ok, "sign_rs256_jwt should succeed")
	return tok
}

@(private)
seed_org_user :: proc(
	t: ^testing.T,
	srv: ^Server,
	issuer: string,
	sub: string,
	email: string,
	name: string,
	org_id: string,
	org_name: string,
	role: string,
) -> (
	ws: protocol.Workspace,
	actor: protocol.Actor,
) {
	user, uerr := store_upsert_user(&srv.store, issuer, sub, email, name, `{"plan":"bundle"}`)
	testing.expect_value(t, uerr, "")
	_ = store_sync_external_orgs(
		&srv.store,
		user,
		{External_Org_Spec{organisation_id = org_id, name = org_name, role = role}},
	)
	found_ws, wok := store_find_workspace_by_external_org(&srv.store, org_id)
	testing.expect(t, wok)
	_, act, _, mok := store_get_workspace_member(&srv.store, found_ws.id, user.id)
	testing.expect(t, mok)
	return found_ws, act
}

@(private)
integrations_bearer_header :: proc(tok: string) -> string {
	return fmt.tprintf("Authorization: Bearer %s", tok)
}

@(test)
test_integrations_jwt_auth_and_org_isolation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	mock := integrations_start_mock_accounts(t)
	defer integrations_stop_mock_accounts(mock)

	// Separate untrusted RSA keypair for bad-signature test.
	bad_key: rsa.Private_Key
	testing.expect(t, rsa.private_key_generate(&bad_key, 1024))
	defer rsa.private_key_clear(&bad_key)

	srv := new(Server)
	defer free(srv)
	err := server_init(
		srv,
		Config{
			host               = "127.0.0.1",
			port               = 0,
			auth_mode          = "oidc",
			oidc_issuer        = mock.issuer_url,
			oidc_client_id     = mock.client_id,
			oidc_client_secret = mock.client_secret,
			visioffice_orgs    = true,
		},
	)
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	// Seed Org A (owner + regular member) and Org B (owner).
	ws_a, _ := seed_org_user(t, srv, mock.issuer_url, "sub-admin-a", "alice@orga.example", "Alice", "org-a", "Org A", "owner")
	_, _ = seed_org_user(t, srv, mock.issuer_url, "sub-member-a", "bob@orga.example", "Bob", "org-a", "Org A", "member")
	ws_b, admin_b := seed_org_user(t, srv, mock.issuer_url, "sub-admin-b", "carol@orgb.example", "Carol", "org-b", "Org B", "owner")

	ch_b, _, ch_b_err := store_create_channel(&srv.store, admin_b, ws_b.id, "public", "orgb-alerts", "Org B alerts")
	testing.expect_value(t, ch_b_err, "")

	// Also seed a self-hosted / unlinked workspace to prove manual external agent tokens are unaffected.
	local_boot, berr := store_bootstrap(&srv.store, "selfhosted", "Self Hosted", "localadmin", "Local Admin")
	testing.expect_value(t, berr, "")
	manual_agt, _, mag_err := store_create_agent_with_profile(
		&srv.store,
		local_boot.actor,
		local_boot.workspace.id,
		"manual-bot",
		"Manual Bot",
		Agent_Profile_Patch{has_runtime = true, runtime = "external"},
	)
	testing.expect_value(t, mag_err, "")

	now := protocol.now_unix()

	// 1. Missing Authorization header -> 401
	st, _, _, _, ok := raw_http_call(port, "GET", "/v1/integrations/channels", nil, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	// 2. Malformed JWT -> 401
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {"Authorization: Bearer not.a.jwt"}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	// 3. Bad signature (signed by untrusted key with matching kid) -> 401
	valid_payload := fmt.tprintf(
		`{{"iss":"%s","sub":"sub-admin-a","aud":"awen","scope":"bridge:manage","organisation_id":"org-a","iat":%d,"exp":%d}}`,
		mock.issuer_url,
		now,
		now + 300,
	)
	bad_sig_tok := sign_bridge_jwt(t, &bad_key, mock.kid, valid_payload)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(bad_sig_tok)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	// 4. Expired token -> 401
	exp_payload := fmt.tprintf(
		`{{"iss":"%s","sub":"sub-admin-a","aud":"awen","scope":"bridge:manage","organisation_id":"org-a","iat":%d,"exp":%d}}`,
		mock.issuer_url,
		now - 120,
		now - 10,
	)
	exp_tok := sign_bridge_jwt(t, &mock.priv_key, mock.kid, exp_payload)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(exp_tok)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	// 5. Future nbf / iat beyond clock skew -> 401
	future_nbf := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"%s","sub":"sub-admin-a","aud":"awen","scope":"bridge:manage","organisation_id":"org-a","iat":%d,"nbf":%d,"exp":%d}}`,
			mock.issuer_url,
			now,
			now + 120,
			now + 300,
		),
	)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(future_nbf)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	// 5b. Tighten typ allowlist: JWT (ID token), empty typ, and logout+jwt -> 401; application/at+jwt -> 200
	for bad_typ in ([]string{"JWT", "", "logout+jwt", "application/logout+jwt"}) {
		bad_typ_tok := sign_bridge_jwt(t, &mock.priv_key, mock.kid, valid_payload, typ = bad_typ)
		st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(bad_typ_tok)}, "")
		testing.expect(t, ok)
		testing.expect_value(t, st, 401)
	}
	app_at_tok := sign_bridge_jwt(t, &mock.priv_key, mock.kid, valid_payload, typ = "application/at+jwt")
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(app_at_tok)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// 5c. Tighten lifetime & iat checks: missing iat, exp <= iat, and lifetime > MAX_INTEGRATION_TOKEN_LIFETIME_SECS -> 401
	missing_iat_tok := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"%s","sub":"sub-admin-a","aud":"awen","scope":"bridge:manage","organisation_id":"org-a","exp":%d}}`,
			mock.issuer_url,
			now + 300,
		),
	)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(missing_iat_tok)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	long_lived_tok := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"%s","sub":"sub-admin-a","aud":"awen","scope":"bridge:manage","organisation_id":"org-a","iat":%d,"exp":%d}}`,
			mock.issuer_url,
			now,
			now + MAX_INTEGRATION_TOKEN_LIFETIME_SECS + 120,
		),
	)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(long_lived_tok)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	// 6. Within 30s clock skew on nbf/iat -> 200
	skew_tok := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"%s","sub":"sub-admin-a","aud":"awen","scope":"bridge:manage","organisation_id":"org-a","iat":%d,"nbf":%d,"exp":%d}}`,
			mock.issuer_url,
			now + 10,
			now + 10,
			now + 300,
		),
	)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(skew_tok)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// 7. Wrong issuer -> 401
	wrong_iss := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"https://evil.example","sub":"sub-admin-a","aud":"awen","scope":"bridge:manage","organisation_id":"org-a","iat":%d,"exp":%d}}`,
			now,
			now + 300,
		),
	)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(wrong_iss)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	// 8. Wrong audience -> 401
	wrong_aud := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"%s","sub":"sub-admin-a","aud":["write","comms"],"scope":"bridge:manage","organisation_id":"org-a","iat":%d,"exp":%d}}`,
			mock.issuer_url,
			now,
			now + 300,
		),
	)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(wrong_aud)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	// 9. Missing or wrong bridge:manage scope -> 403
	wrong_scope := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"%s","sub":"sub-admin-a","aud":"awen","scope":"openid bridge:manage_extra","organisation_id":"org-a","iat":%d,"exp":%d}}`,
			mock.issuer_url,
			now,
			now + 300,
		),
	)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(wrong_scope)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 10. Array aud + array scope -> 200
	arr_tok := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"%s","sub":"sub-admin-a","aud":["comms","awen"],"scope":["openid","bridge:manage"],"organisation_id":"org-a","iat":%d,"exp":%d}}`,
			mock.issuer_url,
			now,
			now + 300,
		),
	)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(arr_tok)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// 11. Wrong / unknown organisation_id -> 403
	wrong_org := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"%s","sub":"sub-admin-a","aud":"awen","scope":"bridge:manage","organisation_id":"org-does-not-exist","iat":%d,"exp":%d}}`,
			mock.issuer_url,
			now,
			now + 300,
		),
	)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(wrong_org)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 12. Non-admin sub in Org A -> 403
	member_tok := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"%s","sub":"sub-member-a","aud":"awen","scope":"bridge:manage","organisation_id":"org-a","iat":%d,"exp":%d}}`,
			mock.issuer_url,
			now,
			now + 300,
		),
	)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(member_tok)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 13. Strict org isolation: Org A admin cannot provision into Org B channel or revoke Org B bridge.
	tok_a := sign_bridge_jwt(t, &mock.priv_key, mock.kid, valid_payload)
	tok_b := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"%s","sub":"sub-admin-b","aud":"awen","scope":"bridge:manage","organisation_id":"org-b","iat":%d,"exp":%d}}`,
			mock.issuer_url,
			now,
			now + 300,
		),
	)

	// Org B provisions its own bridge cleanly.
	body_b: string
	st, _, _, body_b, ok = raw_http_call(
		port,
		"POST",
		"/v1/integrations/bridge",
		{integrations_bearer_header(tok_b)},
		fmt.tprintf(`{{"handle":"visicomms","display_name":"VisiComms","channel_ids":["%s"]}}`, ch_b.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	prov_b: Bridge_Provision_Response
	testing.expect(t, json.unmarshal(transmute([]byte)body_b, &prov_b, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, prov_b.workspace_id, ws_b.id)

	// Org A tries to list channels: must NOT see Org B's channel.
	body_a: string
	st, _, _, body_a, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(tok_a)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body_a, ws_a.id))
	testing.expect(t, !strings.contains(body_a, ch_b.id), "Org A must not see Org B channels")

	// Org A tries to provision into Org B's channel -> 403
	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		"/v1/integrations/bridge",
		{integrations_bearer_header(tok_a)},
		fmt.tprintf(`{{"handle":"visicomms","display_name":"VisiComms","channel_ids":["%s"]}}`, ch_b.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Org A tries to revoke Org B's bridge agent -> 403
	st, _, _, _, ok = raw_http_call(
		port,
		"DELETE",
		fmt.tprintf("/v1/integrations/bridge/%s", prov_b.agent_actor_id),
		{integrations_bearer_header(tok_a)},
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Org B's bridge token must still be active after Org A's failed cross-org revoke attempt.
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/me", {integrations_bearer_header(prov_b.token)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// 14. Self-hosted / unlinked workspace manual external agent token still works normally.
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/me", {integrations_bearer_header(manual_agt.token)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// 15. JWKS key rotation: signing with a new kid triggers automatic JWKS refetch and succeeds.
	rot_key: rsa.Private_Key
	testing.expect(t, rsa.private_key_generate(&rot_key, 1024))
	defer rsa.private_key_clear(&rot_key)
	rot_jwks, rj_ok := protocol.export_jwks_json(&rot_key, "acct-bridge-key-2", context.allocator)
	testing.expect(t, rj_ok)
	sync.mutex_lock(&mock.mu)
	delete(mock.jwks_json)
	mock.jwks_json = rot_jwks
	sync.mutex_unlock(&mock.mu)

	rot_tok := sign_bridge_jwt(t, &rot_key, "acct-bridge-key-2", valid_payload)

	// An unknown kid right after a fetch is refused without refetching, so made-up kids
	// can't force a JWKS fetch on every request.
	sync.mutex_lock(&srv.oidc.mu)
	srv.oidc.last_jwks_fetch = protocol.now_unix()
	sync.mutex_unlock(&srv.oidc.mu)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(rot_tok)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	// Once the refetch interval has passed, the new kid triggers a refetch and succeeds.
	sync.mutex_lock(&srv.oidc.mu)
	srv.oidc.last_jwks_fetch = protocol.now_unix() - JWKS_REFETCH_MIN_SECS - 1
	sync.mutex_unlock(&srv.oidc.mu)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/integrations/channels", {integrations_bearer_header(rot_tok)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
}

@(test)
test_integrations_channels_provisioning_rotation_revoke_and_audit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	mock := integrations_start_mock_accounts(t)
	defer integrations_stop_mock_accounts(mock)

	srv := new(Server)
	defer free(srv)
	err := server_init(
		srv,
		Config{
			host               = "127.0.0.1",
			port               = 0,
			auth_mode          = "oidc",
			oidc_issuer        = mock.issuer_url,
			oidc_client_id     = mock.client_id,
			oidc_client_secret = mock.client_secret,
			visioffice_orgs    = true,
		},
	)
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	ws, admin := seed_org_user(t, srv, mock.issuer_url, "sub-admin", "admin@acme.example", "Admin", "org-acme", "Acme", "admin")
	_, member := seed_org_user(t, srv, mock.issuer_url, "sub-member", "member@acme.example", "Member", "org-acme", "Acme", "member")

	// Find default #general channel
	general_id := ""
	for cid, ch in srv.store.channels {
		if ch.workspace_id == ws.id && ch.name == "general" {
			general_id = cid
			break
		}
	}
	testing.expect(t, general_id != "")

	ch_support, _, e1 := store_create_channel(&srv.store, admin, ws.id, "public", "support", "Customer support")
	testing.expect_value(t, e1, "")
	ch_ops_priv, _, e2 := store_create_channel(&srv.store, admin, ws.id, "private", "ops-private", "Admin private")
	testing.expect_value(t, e2, "")
	ch_secret_priv, _, e3 := store_create_channel(&srv.store, member, ws.id, "private", "secret-private", "Member-only private")
	testing.expect_value(t, e3, "")
	ch_archived, _, e4 := store_create_channel(&srv.store, admin, ws.id, "public", "old-archived", "Archived channel")
	testing.expect_value(t, e4, "")
	_, _, e5 := store_update_channel(&srv.store, admin, ch_archived.id, false, "", false, "", true, true)
	testing.expect_value(t, e5, "")
	ch_dm, _, _, e6 := store_create_or_get_dm(&srv.store, admin, ws.id, {member.id})
	testing.expect_value(t, e6, "")

	// Hosted agent in same workspace (must NOT be revokable or hijacked via bridge endpoint)
	hosted_agt, _, h_err := store_create_agent_with_profile(
		&srv.store,
		admin,
		ws.id,
		"hosted-helper",
		"Hosted Helper",
		Agent_Profile_Patch{has_runtime = true, runtime = "hosted"},
	)
	testing.expect_value(t, h_err, "")

	// Someone's own external agent (not created by the bridge): must not be adopted or revoked.
	own_ext_agt, _, oe_err := store_create_agent_with_profile(
		&srv.store,
		member,
		ws.id,
		"members-bot",
		"Member's Bot",
		Agent_Profile_Patch{has_runtime = true, runtime = "external"},
	)
	testing.expect_value(t, oe_err, "")

	now := protocol.now_unix()
	admin_jwt := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"%s","sub":"sub-admin","aud":"awen","scope":"openid bridge:manage","organisation_id":"org-acme","iat":%d,"exp":%d}}`,
			mock.issuer_url,
			now,
			now + 300,
		),
	)
	auth_hdr := integrations_bearer_header(admin_jwt)

	// 1. GET /v1/integrations/channels
	st, hdrs, _, body, ok := raw_http_call(port, "GET", "/v1/integrations/channels", {auth_hdr}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect_value(t, hdrs["cache-control"], "no-store")

	Channels_Resp :: struct {
		workspace_id: string             `json:"workspace_id"`,
		channels:     []protocol.Channel `json:"channels"`,
	}
	ch_resp: Channels_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ch_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, ch_resp.workspace_id, ws.id)
	testing.expect_value(t, len(ch_resp.channels), 3)
	testing.expect_value(t, ch_resp.channels[0].name, "general")
	testing.expect_value(t, ch_resp.channels[1].name, "ops-private")
	testing.expect_value(t, ch_resp.channels[2].name, "support")
	testing.expect(t, !strings.contains(body, ch_secret_priv.id), "inaccessible private channel must be excluded")
	testing.expect(t, !strings.contains(body, ch_archived.id), "archived channel must be excluded")
	testing.expect(t, !strings.contains(body, ch_dm.id), "DM channel must be excluded")

	// 2. Reject inaccessible private channel, archived channel, DM, human handle collision, hosted agent collision
	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		"/v1/integrations/bridge",
		{auth_hdr},
		fmt.tprintf(`{{"handle":"visicomms","display_name":"VisiComms","channel_ids":["%s"]}}`, ch_secret_priv.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		"/v1/integrations/bridge",
		{auth_hdr},
		fmt.tprintf(`{{"handle":"visicomms","display_name":"VisiComms","channel_ids":["%s"]}}`, ch_archived.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		"/v1/integrations/bridge",
		{auth_hdr},
		fmt.tprintf(`{{"handle":"visicomms","display_name":"VisiComms","channel_ids":["%s"]}}`, ch_dm.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		"/v1/integrations/bridge",
		{auth_hdr},
		fmt.tprintf(`{{"handle":"%s","display_name":"Hijack","channel_ids":["%s"]}}`, admin.handle, ch_support.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 409)

	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		"/v1/integrations/bridge",
		{auth_hdr},
		fmt.tprintf(`{{"handle":"hosted-helper","display_name":"Hijack","channel_ids":["%s"]}}`, ch_support.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 409)

	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		"/v1/integrations/bridge",
		{auth_hdr},
		fmt.tprintf(`{{"handle":"members-bot","display_name":"Hijack","channel_ids":["%s"],"rotate_token":true}}`, ch_support.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 409)

	// 3. First provisioning call using singular `channel_id` (backwards-compat review fix)
	st, hdrs, _, body, ok = raw_http_call(
		port,
		"POST",
		"/v1/integrations/bridge",
		{auth_hdr},
		fmt.tprintf(`{{"handle":"visicomms","display_name":"VisiComms","channel_id":"%s"}}`, ch_support.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	testing.expect_value(t, hdrs["cache-control"], "no-store")

	p1: Bridge_Provision_Response
	testing.expect(t, json.unmarshal(transmute([]byte)body, &p1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, p1.created, true)
	testing.expect_value(t, p1.token_rotated, true)
	testing.expect(t, strings.has_prefix(p1.token, "awen_"), "must mint awen bearer token")
	testing.expect_value(t, p1.agent_actor_id, p1.actor.id)
	testing.expect_value(t, p1.actor.owner_actor_id, admin.id)
	testing.expect_value(t, p1.actor.status, "active")
	testing.expect_value(t, p1.profile.runtime, "external")
	testing.expect_value(t, p1.profile.enabled, true)
	_, has_budget := p1.profile.daily_turn_budget.?
	testing.expect(t, !has_budget, "daily_turn_budget must be nil (unlimited)")
	testing.expect_value(t, p1.channel_id, ch_support.id)
	testing.expect_value(t, len(p1.channel_ids), 1)
	testing.expect_value(t, p1.channel_ids[0], ch_support.id)

	token1 := strings.clone(p1.token, context.temp_allocator)
	agent_id := strings.clone(p1.agent_actor_id, context.temp_allocator)

	// Token 1 authenticates and can post in #support, but not yet in #ops-private.
	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", ch_support.id),
		{integrations_bearer_header(token1)},
		`{"body":"New ticket #101"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	st, _, _, body, ok = raw_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", ch_ops_priv.id),
		{integrations_bearer_header(token1)},
		`{"body":"Not a member yet"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)
	testing.expect(t, strings.contains(body, "channel not found"))

	// 4. Second idempotent call adding #ops-private WITHOUT rotate_token: keeps token1 live!
	st, _, _, body, ok = raw_http_call(
		port,
		"POST",
		"/v1/integrations/bridge",
		{auth_hdr},
		fmt.tprintf(`{{"handle":"visicomms","display_name":"VisiComms Bridge","channel_ids":["%s"]}}`, ch_ops_priv.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	p2: Bridge_Provision_Response
	testing.expect(t, json.unmarshal(transmute([]byte)body, &p2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, p2.created, false)
	testing.expect_value(t, p2.token_rotated, false)
	testing.expect_value(t, p2.token, "")
	testing.expect_value(t, p2.agent_actor_id, agent_id)
	testing.expect_value(t, p2.actor.display_name, "VisiComms Bridge")
	testing.expect_value(t, p2.channel_id, ch_ops_priv.id)
	testing.expect_value(t, len(p2.channel_ids), 2)

	// Token 1 still works and can now post in #ops-private!
	st, _, _, _, ok = raw_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", ch_ops_priv.id),
		{integrations_bearer_header(token1)},
		`{"body":"Escalation in ops-private"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	// 5. Third call with rotate_token: true adds #general and rotates token (invalidating token1).
	st, _, _, body, ok = raw_http_call(
		port,
		"POST",
		"/v1/integrations/bridge",
		{auth_hdr},
		fmt.tprintf(`{{"handle":"visicomms","display_name":"VisiComms Bridge","channel_ids":["%s"],"rotate_token":true}}`, general_id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	p3: Bridge_Provision_Response
	testing.expect(t, json.unmarshal(transmute([]byte)body, &p3, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, p3.created, false)
	testing.expect_value(t, p3.token_rotated, true)
	testing.expect(t, p3.token != "" && p3.token != token1, "rotated token must be fresh")
	testing.expect_value(t, len(p3.channel_ids), 3)
	token2 := strings.clone(p3.token, context.temp_allocator)

	// Old token1 must be rejected; new token2 must work.
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/me", {integrations_bearer_header(token1)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/me", {integrations_bearer_header(token2)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// 6. Connect a real WebSocket as the bridge agent using token2 to verify disconnect on DELETE.
	ws_sock, ws_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	testing.expect(t, ws_err == nil)
	defer net.close(ws_sock)
	upgrade := fmt.tprintf(
		"GET /v1/ws HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nAuthorization: Bearer %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
		port,
		token2,
	)
	testing.expect(t, protocol.send_all(ws_sock, transmute([]byte)upgrade))
	ws_buf: [1024]byte
	n_ws, r_ws_err := net.recv_tcp(ws_sock, ws_buf[:])
	testing.expect(t, r_ws_err == nil && n_ws > 0)
	testing.expect(t, strings.contains(string(ws_buf[:n_ws]), "101 Switching Protocols"))
	// Give hub a moment to register client if hello hasn't arrived yet.
	time.sleep(20 * time.Millisecond)

	// 7. DELETE rejects human actor, hosted agent, and unknown actor ID.
	st, _, _, _, ok = raw_http_call(port, "DELETE", fmt.tprintf("/v1/integrations/bridge/%s", admin.id), {auth_hdr}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	st, _, _, _, ok = raw_http_call(port, "DELETE", fmt.tprintf("/v1/integrations/bridge/%s", hosted_agt.actor.id), {auth_hdr}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	st, _, _, _, ok = raw_http_call(port, "DELETE", fmt.tprintf("/v1/integrations/bridge/%s", own_ext_agt.actor.id), {auth_hdr}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	st, _, _, _, ok = raw_http_call(port, "DELETE", "/v1/integrations/bridge/agt_nonexistent", {auth_hdr}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	// 8. DELETE revokes bridge agent, invalidates token2, and disconnects WS.
	st, _, _, body, ok = raw_http_call(port, "DELETE", fmt.tprintf("/v1/integrations/bridge/%s", agent_id), {auth_hdr}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	rev_resp: Bridge_Revoke_Response
	testing.expect(t, json.unmarshal(transmute([]byte)body, &rev_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, rev_resp.ok, true)
	testing.expect_value(t, rev_resp.agent_actor_id, agent_id)

	// Token2 must now be rejected.
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/me", {integrations_bearer_header(token2)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	// Bridge agent WS must no longer be online in hub.
	online_after := hub_online_actor_ids(&srv.hub, ws.id)
	still_online := false
	for id in online_after {
		if id == agent_id {
			still_online = true
		}
	}
	testing.expect(t, !still_online, "revoked bridge WS session must be disconnected")

	// 9. Re-provisioning a previously revoked bridge agent reactivates it with a fresh token (old tokens stay dead!).
	st, _, _, body, ok = raw_http_call(
		port,
		"POST",
		"/v1/integrations/bridge",
		{auth_hdr},
		fmt.tprintf(`{{"handle":"visicomms","display_name":"VisiComms","channel_ids":["%s"]}}`, ch_support.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	p4: Bridge_Provision_Response
	testing.expect(t, json.unmarshal(transmute([]byte)body, &p4, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, p4.created, false)
	testing.expect_value(t, p4.token_rotated, true)
	testing.expect(t, p4.token != "" && p4.token != token1 && p4.token != token2)
	token3 := strings.clone(p4.token, context.temp_allocator)

	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/me", {integrations_bearer_header(token1)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/me", {integrations_bearer_header(token2)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)
	st, _, _, _, ok = raw_http_call(port, "GET", "/v1/me", {integrations_bearer_header(token3)}, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// 10. Audit logs recorded under acting admin (and never leak bearer tokens).
	logs, lerr := store_list_audit_logs(&srv.store, admin, ws.id, 100)
	testing.expect_value(t, lerr, "")
	prov_count := 0
	rev_count := 0
	for entry in logs {
		testing.expect(t, !strings.contains(entry.detail, token1), "audit log must never contain bearer token")
		testing.expect(t, !strings.contains(entry.detail, token2), "audit log must never contain bearer token")
		testing.expect(t, !strings.contains(entry.detail, token3), "audit log must never contain bearer token")
		if entry.action == "integration.bridge_provisioned" && entry.actor_id == admin.id && entry.target_id == agent_id {
			prov_count += 1
		}
		if entry.action == "integration.bridge_revoked" && entry.actor_id == admin.id && entry.target_id == agent_id {
			rev_count += 1
		}
	}
	testing.expect_value(t, prov_count, 4)
	testing.expect_value(t, rev_count, 1)
}

@(test)
test_integrations_presync_fresh_org_admin_lookup :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	mock := integrations_start_mock_accounts(t)
	defer integrations_stop_mock_accounts(mock)

	// Accounts has owner, fresh-admin (not yet in Awen workspace_members), and fresh-member.
	sync.mutex_lock(&mock.mu)
	mock.members_by_org["org-presync"] = `{"members":[{"sub":"sub-owner-1","name":"Owner One","email":"owner@presync.example","role":"owner"},{"sub":"sub-fresh-admin","name":"Fresh Admin","email":"freshadmin@presync.example","role":"admin"},{"sub":"sub-fresh-member","name":"Fresh Member","email":"freshmember@presync.example","role":"member"}],"next_cursor":""}`
	sync.mutex_unlock(&mock.mu)

	srv := new(Server)
	defer free(srv)
	err := server_init(
		srv,
		Config{
			host               = "127.0.0.1",
			port               = 0,
			auth_mode          = "oidc",
			oidc_issuer        = mock.issuer_url,
			oidc_client_id     = mock.client_id,
			oidc_client_secret = mock.client_secret,
			visioffice_orgs    = true,
		},
	)
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	// Only sub-owner-1 has signed into Awen so far; sub-fresh-admin is NOT yet in workspace_members.
	ws, _ := seed_org_user(t, srv, mock.issuer_url, "sub-owner-1", "owner@presync.example", "Owner One", "org-presync", "PreSync Org", "owner")

	general_id := ""
	for cid, ch in srv.store.channels {
		if ch.workspace_id == ws.id && ch.name == "general" {
			general_id = cid
			break
		}
	}
	testing.expect(t, general_id != "")

	now := protocol.now_unix()
	fresh_admin_jwt := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"%s","sub":"sub-fresh-admin","aud":"awen","scope":"bridge:manage","organisation_id":"org-presync","iat":%d,"exp":%d}}`,
			mock.issuer_url,
			now,
			now + 300,
		),
	)

	// 1. Fresh org admin hits GET /v1/integrations/channels before 5-min sync ran -> triggers one-shot sync and succeeds!
	st, _, _, body, ok := raw_http_call(
		port,
		"GET",
		"/v1/integrations/channels",
		{integrations_bearer_header(fresh_admin_jwt)},
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, general_id))

	sync.mutex_lock(&mock.mu)
	fetches_after_first := mock.members_fetch_count
	sync.mutex_unlock(&mock.mu)
	testing.expect_value(t, fetches_after_first, 1)

	// 2. Subsequent POST /v1/integrations/bridge finds fresh admin already synced (no redundant fetch).
	st, _, _, body, ok = raw_http_call(
		port,
		"POST",
		"/v1/integrations/bridge",
		{integrations_bearer_header(fresh_admin_jwt)},
		fmt.tprintf(`{{"handle":"visicomms","display_name":"VisiComms","channel_ids":["%s"]}}`, general_id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	prov: Bridge_Provision_Response
	testing.expect(t, json.unmarshal(transmute([]byte)body, &prov, allocator = context.temp_allocator) == nil)
	testing.expect(t, prov.actor.owner_actor_id != "", "fresh admin actor must own provisioned bridge")

	sync.mutex_lock(&mock.mu)
	fetches_after_second := mock.members_fetch_count
	sync.mutex_unlock(&mock.mu)
	testing.expect_value(t, fetches_after_second, 1)

	// 3. Fresh non-admin member (synced with role="member") is still rejected with 403.
	fresh_member_jwt := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"%s","sub":"sub-fresh-member","aud":"awen","scope":"bridge:manage","organisation_id":"org-presync","iat":%d,"exp":%d}}`,
			mock.issuer_url,
			now,
			now + 300,
		),
	)
	st, _, _, _, ok = raw_http_call(
		port,
		"GET",
		"/v1/integrations/channels",
		{integrations_bearer_header(fresh_member_jwt)},
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 4. Stranger not in Accounts org members list is rejected with 403, and repeated misses
	//    within INTEGRATION_ORG_SYNC_COOLDOWN_SECS are throttled (no extra outbound Accounts fetch).
	stranger_jwt := sign_bridge_jwt(
		t,
		&mock.priv_key,
		mock.kid,
		fmt.tprintf(
			`{{"iss":"%s","sub":"sub-stranger","aud":"awen","scope":"bridge:manage","organisation_id":"org-presync","iat":%d,"exp":%d}}`,
			mock.issuer_url,
			now,
			now + 300,
		),
	)
	for _ in 0 ..< 3 {
		st, _, _, _, ok = raw_http_call(
			port,
			"GET",
			"/v1/integrations/channels",
			{integrations_bearer_header(stranger_jwt)},
			"",
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 403)
	}
	sync.mutex_lock(&mock.mu)
	fetches_after_stranger := mock.members_fetch_count
	sync.mutex_unlock(&mock.mu)
	testing.expect_value(t, fetches_after_stranger, 1)

	// 5. Provisioned integration-bridge agent is allowed to attach external_thread metadata
	//    even without explicitly listing "external_threads" in allowed_tools.
	st, _, _, body, ok = raw_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", general_id),
		{integrations_bearer_header(prov.token)},
		`{"body":"Live visitor chat","external_thread":{"app":"visicomms","channel":"chat","label":"Website chat","state":"waiting"}}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	testing.expect(t, strings.contains(body, `"external_thread"`))
}
