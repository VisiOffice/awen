#+test
package server

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"

import "awen:httpclient"
import "awen:pq"
import "awen:protocol"

// Mock Accounts HTTP server implementing VisiGrid/VisiGrid-api#201 `POST /api/apps/agent-token`.
@(private = "file")
Mock_Accounts_Server :: struct {
	mu:                 sync.Mutex,
	expected_path:      string,
	expected_basic_hdr: string,
	call_count:         int,
	last_path:          string,
	last_auth_hdr:      string,
	last_body:          string,
	next_status:        int,
	next_error_code:    string,
	next_expires_in:    i64,
	next_expires_at:    i64,
	omit_expiry_fields: bool, // forces server to fall back to JWT payload `exp`
	next_jwt_exp:       i64,
	token_prefix:       string,
	listen_sock:        net.TCP_Socket,
	bound_port:         int,
	running:            bool,
	thr:                ^thread.Thread,
}

@(private = "file")
mock_accounts_loop :: proc(ma: ^Mock_Accounts_Server) {
	for sync.atomic_load(&ma.running) {
		sock, _, err := net.accept_tcp(ma.listen_sock)
		if err != nil {
			if !sync.atomic_load(&ma.running) {
				break
			}
			continue
		}
		mock_accounts_handle(ma, sock)
		net.close(sock)
	}
}

@(private = "file")
mock_accounts_handle :: proc(ma: ^Mock_Accounts_Server, sock: net.TCP_Socket) {
	defer free_all(context.temp_allocator)
	req, ok := read_http_request(sock)
	if !ok {
		return
	}

	sync.mutex_lock(&ma.mu)
	exp_path := ma.expected_path if ma.expected_path != "" else DEFAULT_ACCOUNTS_AGENT_TOKEN_PATH
	exp_basic := ma.expected_basic_hdr
	status := ma.next_status if ma.next_status != 0 else 200
	err_code := ma.next_error_code
	expires_in := ma.next_expires_in if ma.next_expires_in > 0 else 300
	expires_at := ma.next_expires_at
	omit_expiry := ma.omit_expiry_fields
	jwt_exp := ma.next_jwt_exp
	prefix := ma.token_prefix if ma.token_prefix != "" else "mock_write_jwt_secret"

	ma.call_count += 1
	seq := ma.call_count
	ma.last_path = strings.clone(req.path)
	ma.last_auth_hdr = strings.clone(req.headers["authorization"] or_else "")
	ma.last_body = strings.clone(req.body)
	sync.mutex_unlock(&ma.mu)

	if req.method != "POST" || req.path != exp_path {
		write_http_response(sock, Http_Response{status = 404, body = `{"error":"not_found"}`})
		return
	}

	if exp_basic != "" && req.headers["authorization"] != exp_basic {
		write_http_response(sock, Http_Response{status = 401, body = `{"error":"invalid_client"}`})
		return
	}

	if status != 200 {
		body := fmt.tprintf(`{{"error":"%s"}}`, err_code) if err_code != "" else `{"error":"refused"}`
		write_http_response(sock, Http_Response{status = status, body = body})
		return
	}

	// Build a realistic 3-segment JWT-shaped token (header.payload.sig) with `exp`.
	eff_exp := jwt_exp
	if eff_exp <= 0 {
		eff_exp = expires_at if expires_at > 0 else protocol.now_unix() + expires_in
	}
	hdr_json := string(`{"alg":"RS256","typ":"at+jwt","kid":"k1"}`)
	hdr_b64 := base64.encode(transmute([]byte)hdr_json, base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
	pay_json := fmt.tprintf(`{{"exp":%d,"jti":"%s_%d"}}`, eff_exp, prefix, seq)
	pay_b64 := base64.encode(transmute([]byte)pay_json, base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
	sig_b64 := fmt.tprintf("%s_sig_%d", prefix, seq)
	raw_tok := fmt.tprintf("%s.%s.%s", hdr_b64, pay_b64, sig_b64)

	if omit_expiry {
		resp := fmt.tprintf(`{{"access_token":"%s","token_type":"Bearer"}}`, raw_tok)
		write_http_response(sock, Http_Response{status = 200, body = resp})
		return
	}
	if expires_at > 0 {
		resp := fmt.tprintf(`{{"access_token":"%s","token_type":"Bearer","expires_at":%d}}`, raw_tok, expires_at)
		write_http_response(sock, Http_Response{status = 200, body = resp})
		return
	}
	resp := fmt.tprintf(`{{"access_token":"%s","token_type":"Bearer","expires_in":%d}}`, raw_tok, expires_in)
	write_http_response(sock, Http_Response{status = 200, body = resp})
}

@(private = "file")
mock_accounts_start :: proc(ma: ^Mock_Accounts_Server) -> bool {
	sock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if lerr != nil {
		return false
	}
	bound, berr := net.bound_endpoint(sock)
	if berr != nil {
		net.close(sock)
		return false
	}
	ma.listen_sock = sock
	ma.bound_port = bound.port
	ma.running = true
	ma.thr = thread.create_and_start_with_poly_data(ma, mock_accounts_loop)
	return true
}

@(private = "file")
mock_accounts_stop :: proc(ma: ^Mock_Accounts_Server) {
	sync.atomic_store(&ma.running, false)
	_ = net.shutdown(ma.listen_sock, .Both)
	net.close(ma.listen_sock)
	if ma.thr != nil {
		thread.join(ma.thr)
		thread.destroy(ma.thr)
		ma.thr = nil
	}
}

// Helper to create an OIDC-backed human member in an org workspace and return their actor + device token.
@(private = "file")
setup_accounts_org_member :: proc(
	t: ^testing.T,
	srv: ^Server,
	issuer: string,
	org_id: string,
	sub: string,
	email: string,
	display_name: string,
	role: string,
) -> (
	ws_id: string,
	actor: protocol.Actor,
	dev_token: string,
) {
	u, uerr := store_upsert_user(&srv.store, issuer, sub, email, display_name, `{"plan":"bundle"}`)
	testing.expect_value(t, uerr, "")
	_ = store_sync_external_orgs(&srv.store, u, {External_Org_Spec{organisation_id = org_id, name = "Wiki Org", role = role}})

	ws_list := store_list_user_workspaces(&srv.store, u.id)
	testing.expect(t, len(ws_list) >= 1)
	ws_id = ws_list[0].id

	_, act, _, found := store_get_workspace_member(&srv.store, ws_id, u.id)
	testing.expect(t, found)
	actor = act

	code, cerr := store_create_native_code(&srv.store, u.id, "sid_test", "awen://auth/callback")
	testing.expect_value(t, cerr, "")
	tok, _, _, ex_err := store_exchange_native_code(&srv.store, code, "test", "test-cli")
	testing.expect_value(t, ex_err, "")
	dev_token = tok
	return
}

@(test)
test_accounts_agent_link_profile_crud_and_rbac :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	rt_secret := "rt_secret_profile_link_test"
	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0, runtime_secret = rt_secret}), "")
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	issuer := "https://accounts.example.test"
	ws_id, _, owner_tok := setup_accounts_org_member(t, srv, issuer, "org_link_1", "sub_owner", "owner@ex.test", "Owner", "member")
	_, _, admin_tok := setup_accounts_org_member(t, srv, issuer, "org_link_1", "sub_admin", "admin@ex.test", "Admin", "admin")
	_, _, other_tok := setup_accounts_org_member(t, srv, issuer, "org_link_1", "sub_other", "other@ex.test", "Other", "member")

	// 1. Create agent without accounts_agent_id -> null in JSON.
	st, body, ok := test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		owner_tok,
		`{"handle":"wikibot","display_name":"Wiki Bot"}`,
	)
	testing.expect(t, ok && st == 201)
	ag: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ag, allocator = context.temp_allocator) == nil)
	_, has_init := ag.profile.accounts_agent_id.?
	testing.expect(t, !has_init, "default accounts_agent_id should be nil")
	testing.expect(t, strings.contains(body, `"accounts_agent_id":null`), "unlinked profile should serialize null")

	// 2. Non-admin owner CANNOT set accounts_agent_id via PATCH (403), but CAN still update other fields.
	st, _, ok = test_http_call(
		p,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", ag.actor.id),
		owner_tok,
		`{"accounts_agent_id":"agt_acc_001"}`,
	)
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call(
		p,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", ag.actor.id),
		owner_tok,
		`{"instructions":"Stay helpful"}`,
	)
	testing.expect(t, ok && st == 200)

	// 2b. Workspace admin CAN set accounts_agent_id via PATCH.
	st, body, ok = test_http_call(
		p,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", ag.actor.id),
		admin_tok,
		`{"accounts_agent_id":"agt_acc_001"}`,
	)
	testing.expect(t, ok && st == 200)
	prof: protocol.Agent_Profile
	testing.expect(t, json.unmarshal(transmute([]byte)body, &prof, allocator = context.temp_allocator) == nil)
	aid, has_aid := prof.accounts_agent_id.?
	testing.expect(t, has_aid && aid == "agt_acc_001")

	// 3. Visible in GET /v1/agents/:id/profile and GET /v1/runtime/agents.
	st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/agents/%s/profile", ag.actor.id), other_tok, "")
	testing.expect(t, ok && st == 200)
	prof2: protocol.Agent_Profile
	testing.expect(t, json.unmarshal(transmute([]byte)body, &prof2, allocator = context.temp_allocator) == nil)
	aid2, has_aid2 := prof2.accounts_agent_id.?
	testing.expect(t, has_aid2 && aid2 == "agt_acc_001")

	st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/runtime/agents?workspace_id=%s", ws_id), rt_secret, "")
	testing.expect(t, ok && st == 200)
	testing.expect(t, strings.contains(body, `"accounts_agent_id":"agt_acc_001"`))

	// 4. Non-admin owner, non-owner regular member, and agent itself cannot PATCH or clear accounts_agent_id (403).
	st, _, ok = test_http_call(p, "PATCH", fmt.tprintf("/v1/agents/%s/profile", ag.actor.id), owner_tok, `{"accounts_agent_id":"agt_owner_hijack"}`)
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call(p, "PATCH", fmt.tprintf("/v1/agents/%s/profile", ag.actor.id), owner_tok, `{"accounts_agent_id":null}`)
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call(p, "PATCH", fmt.tprintf("/v1/agents/%s/profile", ag.actor.id), other_tok, `{"accounts_agent_id":"agt_hijack"}`)
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call(p, "PATCH", fmt.tprintf("/v1/agents/%s/profile", ag.actor.id), ag.token, `{"accounts_agent_id":"agt_self"}`)
	testing.expect(t, ok && st == 403)

	// 5. Workspace admin CAN update accounts_agent_id.
	st, body, ok = test_http_call(p, "PATCH", fmt.tprintf("/v1/agents/%s/profile", ag.actor.id), admin_tok, `{"accounts_agent_id":"agt_acc_002"}`)
	testing.expect(t, ok && st == 200)
	prof3: protocol.Agent_Profile
	testing.expect(t, json.unmarshal(transmute([]byte)body, &prof3, allocator = context.temp_allocator) == nil)
	aid3, has_aid3 := prof3.accounts_agent_id.?
	testing.expect(t, has_aid3 && aid3 == "agt_acc_002")

	// 6. Validation rejects invalid characters or non-string.
	st, _, ok = test_http_call(p, "PATCH", fmt.tprintf("/v1/agents/%s/profile", ag.actor.id), admin_tok, `{"accounts_agent_id":"bad id with space"}`)
	testing.expect(t, ok && st == 400)
	st, _, ok = test_http_call(p, "PATCH", fmt.tprintf("/v1/agents/%s/profile", ag.actor.id), admin_tok, `{"accounts_agent_id":123}`)
	testing.expect(t, ok && st == 400)

	// 7. Unlinking with null as workspace admin clears accounts_agent_id back to nil.
	st, body, ok = test_http_call(p, "PATCH", fmt.tprintf("/v1/agents/%s/profile", ag.actor.id), admin_tok, `{"accounts_agent_id":null}`)
	testing.expect(t, ok && st == 200)
	prof4: protocol.Agent_Profile
	testing.expect(t, json.unmarshal(transmute([]byte)body, &prof4, allocator = context.temp_allocator) == nil)
	_, has_aid4 := prof4.accounts_agent_id.?
	testing.expect(t, !has_aid4)

	// 8. Creating an agent with accounts_agent_id directly is restricted to workspace admins (403 for non-admin).
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		owner_tok,
		`{"handle":"hijackbot","display_name":"Hijack Bot","accounts_agent_id":"agt_direct_9"}`,
	)
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		owner_tok,
		`{"handle":"hijackbot2","display_name":"Hijack Bot 2","profile":{"accounts_agent_id":"agt_direct_9"}}`,
	)
	testing.expect(t, ok && st == 403)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		admin_tok,
		`{"handle":"directbot","display_name":"Direct Bot","accounts_agent_id":"agt_direct_9"}`,
	)
	testing.expect(t, ok && st == 201)
	ag2: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ag2, allocator = context.temp_allocator) == nil)
	daid, has_daid := ag2.profile.accounts_agent_id.?
	testing.expect(t, has_daid && daid == "agt_direct_9")
}

@(test)
test_accounts_write_token_ctx_channel_intersection_dm_group_dm_and_scheduled :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ma := new(Mock_Accounts_Server)
	defer free(ma)
	ma.expected_basic_hdr = strings.trim_prefix(httpclient.basic_auth_header("awen_cid", "awen_csec"), "Authorization: ")
	ma.token_prefix = "SUPER_SECRET_WRITE_TOK"
	testing.expect(t, mock_accounts_start(ma))
	defer mock_accounts_stop(ma)

	rt_secret := "rt_secret_ctx_test_12345"
	accounts_url := fmt.tprintf("http://127.0.0.1:%d", ma.bound_port)

	srv := new(Server)
	defer free(srv)
	err := server_init(
		srv,
		Config{
			host               = "127.0.0.1",
			port               = 0,
			runtime_secret     = rt_secret,
			accounts_base_url  = accounts_url,
			oidc_client_id     = "awen_cid",
			oidc_client_secret = "awen_csec",
		},
	)
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	ws_id, alice, alice_tok := setup_accounts_org_member(t, srv, accounts_url, "org_ctx_1", "usr_sub_alice", "alice@ex.test", "Alice", "owner")
	_, bob, bob_tok := setup_accounts_org_member(t, srv, accounts_url, "org_ctx_1", "usr_sub_bob", "bob@ex.test", "Bob", "member")

	// Find #general channel id.
	general_id := ""
	{
		sync.mutex_lock(&srv.store.mu)
		for _, ch in srv.store.channels {
			if ch.workspace_id == ws_id && ch.name == "general" {
				general_id = strings.clone(ch.id, context.temp_allocator)
				break
			}
		}
		sync.mutex_unlock(&srv.store.mu)
	}
	testing.expect(t, general_id != "")

	// Spawn hosted agent linked to Accounts agent `agt_wiki_01`.
	st, body, ok := test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		alice_tok,
		`{"handle":"wiki","display_name":"Wiki Agent","runtime":"hosted","accounts_agent_id":"agt_wiki_01"}`,
	)
	testing.expect(t, ok && st == 201)
	ag: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ag, allocator = context.temp_allocator) == nil)

	// Create channels:
	//   #general (public): Alice, Bob, @wiki
	//   #eng (private): Alice, @wiki (Bob NOT in it)
	//   #exec (private): Alice, @wiki (Bob NOT in it — tests cross-private-channel isolation!)
	//   #design (private): Alice, Bob (@wiki NOT in it)
	//   #ops (private): Bob, @wiki (Alice NOT in it)
	//   #pub-unjoined (public): Alice, @wiki explicit members (Bob NOT in channel_members)
	//   #archived-priv (private, archived): Alice, @wiki
	_, add_err := store_add_member(&srv.store, alice, general_id, ag.actor.id, "member")
	testing.expect_value(t, add_err, "")

	eng_ch, _, ch_err := store_create_channel(&srv.store, alice, ws_id, "private", "eng", "Engineering")
	testing.expect_value(t, ch_err, "")
	_, add_err = store_add_member(&srv.store, alice, eng_ch.id, ag.actor.id, "member")
	testing.expect_value(t, add_err, "")

	exec_ch, _, ch_err_exec := store_create_channel(&srv.store, alice, ws_id, "private", "exec", "Executive")
	testing.expect_value(t, ch_err_exec, "")
	_, add_err = store_add_member(&srv.store, alice, exec_ch.id, ag.actor.id, "member")
	testing.expect_value(t, add_err, "")

	design_ch, _, ch_err2 := store_create_channel(&srv.store, alice, ws_id, "private", "design", "Design")
	testing.expect_value(t, ch_err2, "")
	_, add_err = store_add_member(&srv.store, alice, design_ch.id, bob.id, "member")
	testing.expect_value(t, add_err, "")

	ops_ch, _, ch_err3 := store_create_channel(&srv.store, bob, ws_id, "private", "ops", "Ops")
	testing.expect_value(t, ch_err3, "")
	_, add_err = store_add_member(&srv.store, bob, ops_ch.id, ag.actor.id, "member")
	testing.expect_value(t, add_err, "")

	pub_unjoined, _, ch_err4 := store_create_channel(&srv.store, alice, ws_id, "public", "pub-unjoined", "Public Unjoined")
	testing.expect_value(t, ch_err4, "")
	_, add_err = store_add_member(&srv.store, alice, pub_unjoined.id, ag.actor.id, "member")
	testing.expect_value(t, add_err, "")

	pub_no_agent, _, ch_err4b := store_create_channel(&srv.store, alice, ws_id, "public", "pub-no-agent", "Public No Agent")
	testing.expect_value(t, ch_err4b, "")

	archived_ch, _, ch_err5 := store_create_channel(&srv.store, alice, ws_id, "private", "archived-priv", "Old")
	testing.expect_value(t, ch_err5, "")
	_, add_err = store_add_member(&srv.store, alice, archived_ch.id, ag.actor.id, "member")
	testing.expect_value(t, add_err, "")
	_, _, arch_err := store_update_channel(&srv.store, alice, archived_ch.id, false, "", false, "", true, true)
	testing.expect_value(t, arch_err, "")

	// Open 1:1 DM (Alice + @wiki) AND Group DM (Alice + Bob + @wiki).
	dm_ch, _, _, dm_err := store_create_or_get_dm(&srv.store, alice, ws_id, {ag.actor.id})
	testing.expect_value(t, dm_err, "")
	testing.expect_value(t, dm_ch.kind, "dm")

	gdm_ch, _, _, gdm_err := store_create_or_get_dm(&srv.store, alice, ws_id, {bob.id, ag.actor.id})
	testing.expect_value(t, gdm_err, "")
	testing.expect_value(t, gdm_ch.kind, "group_dm")

	claim_and_request :: proc(
		t: ^testing.T,
		port: int,
		rt_secret: string,
		agent_id: string,
		scope: string,
	) -> (
		status: int,
		resp_body: string,
		trigger_id: string,
	) {
		st_c, body_c, ok_c := test_http_call_with_headers(
			port,
			"GET",
			"/v1/agents/me/triggers?wait=0",
			rt_secret,
			{{"X-Awen-Act-As", agent_id}},
			"",
		)
		testing.expect(t, ok_c && st_c == 200)
		deliv: protocol.Agent_Trigger_Delivery
		testing.expect(t, json.unmarshal(transmute([]byte)body_c, &deliv, allocator = context.temp_allocator) == nil)
		tr, has_tr := deliv.trigger.?
		testing.expect(t, has_tr, "expected a pending trigger to claim")
		trigger_id = tr.id

		st_w, body_w, ok_w := test_http_call_with_headers(
			port,
			"POST",
			"/v1/runtime/write-token",
			rt_secret,
			{{"X-Awen-Act-As", agent_id}},
			fmt.tprintf(`{{"trigger_id":"%s","scope":"%s"}}`, tr.id, scope),
		)
		testing.expect(t, ok_w)
		return st_w, body_w, trigger_id
	}

	ack_trigger :: proc(t: ^testing.T, port: int, rt_secret: string, agent_id: string, tid: string) {
		st_a, _, ok_a := test_http_call_with_headers(
			port,
			"POST",
			fmt.tprintf("/v1/agents/me/triggers/%s/ack", tid),
			rt_secret,
			{{"X-Awen-Act-As", agent_id}},
			`{"result":"done"}`,
		)
		testing.expect(t, ok_a && st_a == 200)
	}

	Accounts_Req_Parsed :: struct {
		agent_id:        string `json:"agent_id"`,
		audience:        string `json:"audience"`,
		scope:           string `json:"scope"`,
		sub:             string `json:"sub"`,
		ctx:             struct {
			channels: []string `json:"channels"`,
			personal: bool     `json:"personal"`,
			mode:     string   `json:"mode"`,
		} `json:"context"`,
	}

	contains_str :: proc(items: []string, target: string) -> bool {
		for s in items {
			if s == target {
				return true
			}
		}
		return false
	}

	// --- Case A: Private channel trigger isolation (Alice mentions @wiki in #eng) ---
	// Must include ONLY #eng + non-archived public channels where @wiki is a member; MUST EXCLUDE #exec!
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", eng_ch.id), alice_tok, `{"body":"@wiki check the roadmap"}`)
	testing.expect(t, ok && st == 201)

	st_a, body_a, tid_a := claim_and_request(t, p, rt_secret, ag.actor.id, "wiki:read")
	testing.expect_value(t, st_a, 200)
	wt_a: Write_Token_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body_a, &wt_a, allocator = context.temp_allocator) == nil)
	testing.expect(t, strings.contains(wt_a.token, "SUPER_SECRET_WRITE_TOK"))
	testing.expect(t, wt_a.expires_at > protocol.now_unix())

	sync.mutex_lock(&ma.mu)
	last_body_a := strings.clone(ma.last_body, context.temp_allocator)
	last_auth_a := strings.clone(ma.last_auth_hdr, context.temp_allocator)
	sync.mutex_unlock(&ma.mu)

	testing.expect_value(t, last_auth_a, ma.expected_basic_hdr)
	testing.expect(t, !strings.contains(last_body_a, `"personal"`), "channel trigger must never set personal even when 1:1 DM exists")

	parsed_a: Accounts_Req_Parsed
	testing.expect(t, json.unmarshal(transmute([]byte)last_body_a, &parsed_a, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, parsed_a.agent_id, "agt_wiki_01")
	expect_accounts_body_keys_only(t, last_body_a)
	testing.expect_value(t, parsed_a.audience, "write")
	testing.expect_value(t, parsed_a.scope, "wiki:read")
	testing.expect_value(t, parsed_a.sub, "usr_sub_alice")
	testing.expect_value(t, parsed_a.ctx.mode, "asked")
	testing.expect_value(t, parsed_a.ctx.personal, false)
	testing.expect_value(t, len(parsed_a.ctx.channels), 3)
	testing.expect(t, contains_str(parsed_a.ctx.channels, general_id))
	testing.expect(t, contains_str(parsed_a.ctx.channels, eng_ch.id))
	testing.expect(t, contains_str(parsed_a.ctx.channels, pub_unjoined.id))
	testing.expect(t, !contains_str(parsed_a.ctx.channels, exec_ch.id), "other private channel #exec must be excluded when asked in #eng")
	testing.expect(t, !contains_str(parsed_a.ctx.channels, design_ch.id), "agent is not in #design")
	testing.expect(t, !contains_str(parsed_a.ctx.channels, pub_no_agent.id), "agent is not an explicit member of #pub-no-agent")
	testing.expect(t, !contains_str(parsed_a.ctx.channels, ops_ch.id), "Alice is not in #ops")
	testing.expect(t, !contains_str(parsed_a.ctx.channels, archived_ch.id), "archived channels excluded")
	testing.expect(t, !contains_str(parsed_a.ctx.channels, dm_ch.id), "DM ids excluded from channels")
	testing.expect(t, !contains_str(parsed_a.ctx.channels, gdm_ch.id), "group DM ids excluded from channels")
	ack_trigger(t, p, rt_secret, ag.actor.id, tid_a)

	// --- Case B: Public channel trigger (Bob mentions @wiki in #pub-unjoined) ---
	// NEVER include any private channel (even #ops where both Bob & @wiki are members).
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", pub_unjoined.id), bob_tok, `{"body":"@wiki status?"}`)
	testing.expect(t, ok && st == 201)

	st_b, _, tid_b := claim_and_request(t, p, rt_secret, ag.actor.id, "wiki:read")
	testing.expect_value(t, st_b, 200)

	sync.mutex_lock(&ma.mu)
	last_body_b := strings.clone(ma.last_body, context.temp_allocator)
	sync.mutex_unlock(&ma.mu)

	parsed_b: Accounts_Req_Parsed
	testing.expect(t, json.unmarshal(transmute([]byte)last_body_b, &parsed_b, allocator = context.temp_allocator) == nil)
	expect_accounts_body_keys_only(t, last_body_b)
	testing.expect_value(t, parsed_b.sub, "usr_sub_bob")
	testing.expect_value(t, parsed_b.ctx.mode, "asked")
	testing.expect_value(t, parsed_b.ctx.personal, false)
	testing.expect_value(t, len(parsed_b.ctx.channels), 2)
	testing.expect(t, contains_str(parsed_b.ctx.channels, general_id))
	testing.expect(t, contains_str(parsed_b.ctx.channels, pub_unjoined.id))
	testing.expect(t, !contains_str(parsed_b.ctx.channels, ops_ch.id), "private channel #ops must be excluded on public channel turn")
	testing.expect(t, !contains_str(parsed_b.ctx.channels, eng_ch.id), "private channel #eng excluded")
	testing.expect(t, !contains_str(parsed_b.ctx.channels, exec_ch.id), "private channel #exec excluded")
	ack_trigger(t, p, rt_secret, ag.actor.id, tid_b)

	// --- Case C: 1:1 DM between Alice and @wiki -> personal = true + all shared public & private channels ---
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", dm_ch.id), alice_tok, `{"body":"check my personal notes"}`)
	testing.expect(t, ok && st == 201)

	st_c, _, tid_c := claim_and_request(t, p, rt_secret, ag.actor.id, "wiki:read")
	testing.expect_value(t, st_c, 200)

	sync.mutex_lock(&ma.mu)
	last_body_c := strings.clone(ma.last_body, context.temp_allocator)
	sync.mutex_unlock(&ma.mu)

	parsed_c: Accounts_Req_Parsed
	testing.expect(t, json.unmarshal(transmute([]byte)last_body_c, &parsed_c, allocator = context.temp_allocator) == nil)
	expect_accounts_body_keys_only(t, last_body_c)
	testing.expect_value(t, parsed_c.sub, "usr_sub_alice")
	testing.expect_value(t, parsed_c.ctx.mode, "asked")
	testing.expect_value(t, parsed_c.ctx.personal, true)
	testing.expect(t, strings.contains(last_body_c, `"personal":true`))
	testing.expect_value(t, len(parsed_c.ctx.channels), 4)
	testing.expect(t, contains_str(parsed_c.ctx.channels, general_id))
	testing.expect(t, contains_str(parsed_c.ctx.channels, pub_unjoined.id))
	testing.expect(t, contains_str(parsed_c.ctx.channels, eng_ch.id))
	testing.expect(t, contains_str(parsed_c.ctx.channels, exec_ch.id))
	testing.expect(t, !contains_str(parsed_c.ctx.channels, ops_ch.id))
	testing.expect(t, !contains_str(parsed_c.ctx.channels, dm_ch.id))
	ack_trigger(t, p, rt_secret, ag.actor.id, tid_c)

	// --- Case D: Group DM (Alice + Bob + @wiki) -> personal MUST be false/omitted AND NO private channels ---
	// Also verifies default read-only profile rejects wiki:write with 403 tool_not_allowed before enabling write tools.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", gdm_ch.id), alice_tok, `{"body":"team sync notes"}`)
	testing.expect(t, ok && st == 201)

	st_d_denied, body_d_denied, tid_d := claim_and_request(t, p, rt_secret, ag.actor.id, "wiki:write")
	testing.expect_value(t, st_d_denied, 403)
	testing.expect(t, strings.contains(body_d_denied, `"tool_not_allowed"`))
	testing.expect(t, !strings.contains(body_d_denied, `"admin_notice":true`))

	// Enable write tools on @wiki so wiki:write succeeds for Cases D & E.
	st, _, ok = test_http_call(
		p,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", ag.actor.id),
		alice_tok,
		`{"allowed_tools":["search_pages","read_page","edit_page"]}`,
	)
	testing.expect(t, ok && st == 200)

	st_d, _, ok_d := test_http_call_with_headers(
		p,
		"POST",
		"/v1/runtime/write-token",
		rt_secret,
		{{"X-Awen-Act-As", ag.actor.id}},
		fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:write"}}`, tid_d),
	)
	testing.expect(t, ok_d && st_d == 200)

	sync.mutex_lock(&ma.mu)
	last_body_d := strings.clone(ma.last_body, context.temp_allocator)
	sync.mutex_unlock(&ma.mu)

	parsed_d: Accounts_Req_Parsed
	testing.expect(t, json.unmarshal(transmute([]byte)last_body_d, &parsed_d, allocator = context.temp_allocator) == nil)
	expect_accounts_body_keys_only(t, last_body_d)
	testing.expect_value(t, parsed_d.sub, "usr_sub_alice")
	testing.expect_value(t, parsed_d.ctx.mode, "asked")
	testing.expect_value(t, parsed_d.ctx.personal, false)
	testing.expect(t, !strings.contains(last_body_d, `"personal"`), "group DM must NOT set personal")
	testing.expect_value(t, len(parsed_d.ctx.channels), 2)
	testing.expect(t, contains_str(parsed_d.ctx.channels, general_id))
	testing.expect(t, contains_str(parsed_d.ctx.channels, pub_unjoined.id))
	testing.expect(t, !contains_str(parsed_d.ctx.channels, eng_ch.id), "private channel #eng must be excluded on group DM turn")
	testing.expect(t, !contains_str(parsed_d.ctx.channels, exec_ch.id), "private channel #exec must be excluded on group DM turn")
	testing.expect(t, !contains_str(parsed_d.ctx.channels, ops_ch.id), "private channel #ops must be excluded on group DM turn")
	ack_trigger(t, p, rt_secret, ag.actor.id, tid_d)

	// --- Case E: Scheduled mode (automation_run) -> NO sub, NO personal, mode=scheduled, channels=[automation channel] ---
	auto, aerr := store_create_automation(&srv.store, alice, ws_id, ag.actor.id, "0 9 * * *", "UTC", eng_ch.id, "Nightly update", true)
	testing.expect_value(t, aerr, "")
	_, _, rerr := store_run_automation_now(&srv.store, alice, auto.id)
	testing.expect_value(t, rerr, "")

	st_e, body_e, tid_e := claim_and_request(t, p, rt_secret, ag.actor.id, "wiki:write")
	testing.expect_value(t, st_e, 200)
	wt_e: Write_Token_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body_e, &wt_e, allocator = context.temp_allocator) == nil)

	sync.mutex_lock(&ma.mu)
	last_body_e := strings.clone(ma.last_body, context.temp_allocator)
	sync.mutex_unlock(&ma.mu)

	testing.expect(t, !strings.contains(last_body_e, `"sub"`), "scheduled run must omit sub")
	testing.expect(t, !strings.contains(last_body_e, `"personal"`), "scheduled run must omit personal")
	parsed_e: Accounts_Req_Parsed
	testing.expect(t, json.unmarshal(transmute([]byte)last_body_e, &parsed_e, allocator = context.temp_allocator) == nil)
	expect_accounts_body_keys_only(t, last_body_e)
	testing.expect_value(t, parsed_e.sub, "")
	testing.expect_value(t, parsed_e.ctx.mode, "scheduled")
	testing.expect_value(t, parsed_e.ctx.personal, false)
	testing.expect_value(t, len(parsed_e.ctx.channels), 1)
	testing.expect_value(t, parsed_e.ctx.channels[0], eng_ch.id)
	ack_trigger(t, p, rt_secret, ag.actor.id, tid_e)

	// --- Case G: Asker removed from private trigger_ch BEFORE claim -> 403 asker_not_in_channel ---
	_, add_bob_err := store_add_member(&srv.store, alice, eng_ch.id, bob.id, "member")
	testing.expect_value(t, add_bob_err, "")
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", eng_ch.id), bob_tok, `{"body":"@wiki read secret"}`)
	testing.expect(t, ok && st == 201)
	_, rem_err := store_remove_member(&srv.store, alice, eng_ch.id, bob.id)
	testing.expect_value(t, rem_err, "")
	st_g, body_g, tid_g := claim_and_request(t, p, rt_secret, ag.actor.id, "wiki:read")
	testing.expect_value(t, st_g, 403)
	testing.expect(t, strings.contains(body_g, `"asker_not_in_channel"`))
	ack_trigger(t, p, rt_secret, ag.actor.id, tid_g)

	// --- Case F: Verify NO token values or client secrets were ever logged in audit_logs or events ---
	sync.mutex_lock(&srv.store.mu)
	issued_audit_count := 0
	refused_audit_count := 0
	for entry in srv.store.audit_logs {
		testing.expect(t, !strings.contains(entry.detail, "SUPER_SECRET_WRITE_TOK"), "audit log must never contain token value")
		testing.expect(t, !strings.contains(entry.detail, wt_a.token), "audit log must never contain token A")
		testing.expect(t, !strings.contains(entry.detail, wt_e.token), "audit log must never contain token E")
		testing.expect(t, !strings.contains(entry.detail, "awen_csec"), "audit log must never contain client secret")
		testing.expect(t, !strings.contains(entry.detail, eng_ch.id), "audit log must not log context channel IDs")
		if entry.action == "agent.write_token_issued" {
			issued_audit_count += 1
		}
		if entry.action == "agent.write_token_refused" {
			refused_audit_count += 1
		}
	}
	for evt in srv.store.events {
		testing.expect(t, !strings.contains(evt.payload_json, "SUPER_SECRET_WRITE_TOK"), "event log must never contain token value")
		testing.expect(t, !strings.contains(evt.payload_json, "awen_csec"), "event log must never contain client secret")
	}
	sync.mutex_unlock(&srv.store.mu)
	testing.expect(t, issued_audit_count >= 5, "expected metadata-only audit entries for issued Write tokens")
	testing.expect(t, refused_audit_count >= 1, "expected audit entry for tool_not_allowed refusal")
}

@(test)
test_accounts_write_token_refusal_code_mapping :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ma := new(Mock_Accounts_Server)
	defer free(ma)
	testing.expect(t, mock_accounts_start(ma))
	defer mock_accounts_stop(ma)

	rt_secret := "rt_secret_refusals_test"
	accounts_url := fmt.tprintf("http://127.0.0.1:%d", ma.bound_port)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host                       = "127.0.0.1",
				port                       = 0,
				runtime_secret             = rt_secret,
				trigger_claim_timeout_secs = 600,
				accounts_base_url          = accounts_url,
				oidc_client_id             = "awen_cid",
				oidc_client_secret         = "awen_csec",
			},
		),
		"",
	)
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	ws_id, alice, alice_tok := setup_accounts_org_member(t, srv, accounts_url, "org_ref_1", "usr_sub_alice", "alice@ex.test", "Alice", "owner")

	ch, _, ch_err := store_create_channel(&srv.store, alice, ws_id, "public", "docs", "Docs")
	testing.expect_value(t, ch_err, "")

	st, body, ok := test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		alice_tok,
		`{"handle":"refbot","display_name":"Ref Bot","runtime":"hosted","accounts_agent_id":"agt_ref_1"}`,
	)
	testing.expect(t, ok && st == 201)
	ag: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ag, allocator = context.temp_allocator) == nil)
	_, add_err := store_add_member(&srv.store, alice, ch.id, ag.actor.id, "member")
	testing.expect_value(t, add_err, "")

	// Enqueue and claim one trigger we reuse across refusal checks.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", ch.id), alice_tok, `{"body":"@refbot help"}`)
	testing.expect(t, ok && st == 201)
	deliv, found, derr := store_claim_next_trigger(&srv.store, ag.actor)
	testing.expect(t, found && derr == "")
	tr, has_tr := deliv.trigger.?
	testing.expect(t, has_tr)

	Refusal_Case :: struct {
		upstream_status: int,
		upstream_code:   string,
		want_status:     int,
		want_code:       string,
		want_admin:      bool,
	}

	cases := [11]Refusal_Case{
		{403, "agent_disabled", 403, "accounts_agent_disabled", true},
		{404, "agent_not_found", 404, "accounts_agent_not_found", true},
		{403, "agent_wrong_org", 403, "accounts_agent_wrong_org", true},
		{403, "agent_not_enabled_for_calling_app", 403, "accounts_agent_not_enabled_for_awen", true},
		{403, "agent_not_enabled_for_audience", 403, "accounts_agent_not_enabled_for_write", true},
		{403, "scope_not_allowed", 403, "accounts_scope_not_allowed", true},
		{403, "sub_not_member", 403, "accounts_sub_not_member", false},
		{403, "member_app_not_allowed", 403, "accounts_member_app_not_allowed", false},
		{403, "app_not_permitted", 403, "accounts_app_not_permitted", true},
		{400, "invalid_context", 400, "accounts_invalid_context", false},
		{401, "invalid_client", 502, "accounts_auth_failed", true},
	}

	Err_Body :: struct {
		error:          string `json:"error"`,
		code:           string `json:"code"`,
		accounts_error: string `json:"accounts_error"`,
		admin_notice:   bool   `json:"admin_notice"`,
	}

	for tc in cases {
		sync.mutex_lock(&ma.mu)
		ma.next_status = tc.upstream_status
		ma.next_error_code = tc.upstream_code
		sync.mutex_unlock(&ma.mu)

		st_w, body_w, ok_w := test_http_call_with_headers(
			p,
			"POST",
			"/v1/runtime/write-token",
			rt_secret,
			{{"X-Awen-Act-As", ag.actor.id}},
			fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read"}}`, tr.id),
		)
		testing.expect(t, ok_w)
		testing.expect_value(t, st_w, tc.want_status)

		eb: Err_Body
		testing.expect(t, json.unmarshal(transmute([]byte)body_w, &eb, allocator = context.temp_allocator) == nil)
		testing.expect_value(t, eb.code, tc.want_code)
		testing.expect_value(t, eb.accounts_error, tc.upstream_code)
		testing.expect_value(t, eb.admin_notice, tc.want_admin)
		testing.expect(t, len(eb.error) > 10, "expected clear human-readable refusal message")
	}

	// Unknown upstream refusal code maps cleanly to accounts_token_refused.
	sync.mutex_lock(&ma.mu)
	ma.next_status = 403
	ma.next_error_code = "some_future_refusal"
	sync.mutex_unlock(&ma.mu)
	st_u, body_u, ok_u := test_http_call_with_headers(
		p,
		"POST",
		"/v1/runtime/write-token",
		rt_secret,
		{{"X-Awen-Act-As", ag.actor.id}},
		fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read"}}`, tr.id),
	)
	testing.expect(t, ok_u && st_u == 403)
	eb_u: Err_Body
	testing.expect(t, json.unmarshal(transmute([]byte)body_u, &eb_u, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, eb_u.code, "accounts_token_refused")
	testing.expect_value(t, eb_u.accounts_error, "some_future_refusal")
}

@(test)
test_accounts_write_token_caching_expiry_and_invalidation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ma := new(Mock_Accounts_Server)
	defer free(ma)
	ma.next_expires_in = 300
	ma.token_prefix = "CACHE_TOK"
	testing.expect(t, mock_accounts_start(ma))
	defer mock_accounts_stop(ma)

	rt_secret := "rt_secret_cache_test"
	accounts_url := fmt.tprintf("http://127.0.0.1:%d", ma.bound_port)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host                       = "127.0.0.1",
				port                       = 0,
				runtime_secret             = rt_secret,
				trigger_claim_timeout_secs = 600,
				accounts_base_url          = accounts_url,
				oidc_client_id             = "awen_cid",
				oidc_client_secret         = "awen_csec",
			},
		),
		"",
	)
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	ws_id, alice, alice_tok := setup_accounts_org_member(t, srv, accounts_url, "org_cache_1", "usr_sub_alice", "alice@ex.test", "Alice", "owner")
	ch, _, ch_err := store_create_channel(&srv.store, alice, ws_id, "public", "cache-ch", "Cache")
	testing.expect_value(t, ch_err, "")

	st, body, ok := test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		alice_tok,
		`{"handle":"cachebot","display_name":"Cache Bot","runtime":"hosted","accounts_agent_id":"agt_cache_1","allowed_tools":["search_pages","read_page","edit_page"]}`,
	)
	testing.expect(t, ok && st == 201)
	ag: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ag, allocator = context.temp_allocator) == nil)
	_, add_err := store_add_member(&srv.store, alice, ch.id, ag.actor.id, "member")
	testing.expect_value(t, add_err, "")

	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", ch.id), alice_tok, `{"body":"@cachebot ping"}`)
	testing.expect(t, ok && st == 201)

	t0 := i64(1_700_000_000)
	deliv, found, derr := store_claim_next_trigger(&srv.store, ag.actor, claim_timeout_secs = 600, now_override = t0)
	testing.expect(t, found && derr == "")
	tr, has_tr := deliv.trigger.?
	testing.expect(t, has_tr)

	// 1. Initial call at t0 -> calls Mock Accounts (exp = t0 + 300).
	res1, err1 := server_request_write_token_for_trigger(srv, ag.actor.id, tr.id, "wiki:read", now_override = t0)
	testing.expect_value(t, err1.code, "")
	testing.expect_value(t, err1.message, "")
	testing.expect_value(t, err1.http_status, 0)
	testing.expect_value(t, res1.expires_at, t0 + 300)
	testing.expect_value(t, ma.call_count, 1)

	// 2. Repeated call at t0 + 269 (31s before exp) -> cache HIT!
	res2, err2 := server_request_write_token_for_trigger(srv, ag.actor.id, tr.id, "wiki:read", now_override = t0 + 269)
	testing.expect_value(t, err2.http_status, 0)
	testing.expect_value(t, res2.token, res1.token)
	testing.expect_value(t, ma.call_count, 1)

	// 3. Different scope (wiki:write) -> cache MISS!
	res3, err3 := server_request_write_token_for_trigger(srv, ag.actor.id, tr.id, "wiki:write", now_override = t0 + 10)
	testing.expect_value(t, err3.http_status, 0)
	testing.expect(t, res3.token != res1.token)
	testing.expect_value(t, ma.call_count, 2)

	// 4. At t0 + 270 (30s before exp, inside refresh margin) -> refreshes from Accounts!
	res4, err4 := server_request_write_token_for_trigger(srv, ag.actor.id, tr.id, "wiki:read", now_override = t0 + 270)
	testing.expect_value(t, err4.http_status, 0)
	testing.expect(t, res4.token != res1.token)
	testing.expect_value(t, res4.expires_at, t0 + 570)
	testing.expect_value(t, ma.call_count, 3)

	// 5. Profile PATCH invalidates cached tokens for that agent.
	st, _, ok = test_http_call(
		p,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", ag.actor.id),
		alice_tok,
		`{"accounts_agent_id":"agt_cache_2"}`,
	)
	testing.expect(t, ok && st == 200)

	// Also test JWT `exp` fallback when Accounts omits expires_in / expires_at.
	sync.mutex_lock(&ma.mu)
	ma.omit_expiry_fields = true
	ma.next_jwt_exp = t0 + 900
	sync.mutex_unlock(&ma.mu)

	res5, err5 := server_request_write_token_for_trigger(srv, ag.actor.id, tr.id, "wiki:read", now_override = t0 + 275)
	testing.expect_value(t, err5.http_status, 0)
	testing.expect_value(t, res5.expires_at, t0 + 900)
	testing.expect_value(t, ma.call_count, 4)
	sync.mutex_lock(&ma.mu)
	testing.expect(t, !strings.contains(ma.last_body, `"organisation_id"`), "Accounts rejects unknown fields such as organisation_id")
	expect_accounts_body_keys_only(t, ma.last_body)
	sync.mutex_unlock(&ma.mu)

	// 6. Revoking the agent (or its owner via cascade) immediately invalidates cached Write tokens.
	sync.mutex_lock(&srv.write_tokens.mu)
	testing.expect(t, len(srv.write_tokens.entries) >= 1)
	sync.mutex_unlock(&srv.write_tokens.mu)

	st, _, ok = test_http_call(p, "DELETE", fmt.tprintf("/v1/workspaces/%s/actors/%s", ws_id, alice.id), alice_tok, "")
	testing.expect(t, ok && st == 200)

	sync.mutex_lock(&srv.write_tokens.mu)
	for _, entry in srv.write_tokens.entries {
		testing.expect(t, entry.agent_actor_id != ag.actor.id, "revoked agent's cached Write tokens must be invalidated")
	}
	sync.mutex_unlock(&srv.write_tokens.mu)
}

@(test)
test_accounts_write_token_security_boundaries_and_custom_config :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ma := new(Mock_Accounts_Server)
	defer free(ma)
	ma.expected_path = "/custom/agent-token"
	testing.expect(t, mock_accounts_start(ma))
	defer mock_accounts_stop(ma)

	rt_secret := "rt_secret_security_test"
	accounts_url := fmt.tprintf("http://127.0.0.1:%d", ma.bound_port)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host                       = "127.0.0.1",
				port                       = 0,
				runtime_secret             = rt_secret,
				trigger_claim_timeout_secs = 60,
				accounts_base_url          = accounts_url,
				accounts_agent_token_path  = "/custom/agent-token",
				accounts_write_audience    = "https://app.visiwrite.app",
				oidc_client_id             = "awen_cid",
				oidc_client_secret         = "awen_csec",
			},
		),
		"",
	)
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	ws_id, alice, alice_tok := setup_accounts_org_member(t, srv, accounts_url, "org_sec_1", "usr_sub_alice", "alice@ex.test", "Alice", "owner")
	ch, _, ch_err := store_create_channel(&srv.store, alice, ws_id, "public", "sec-ch", "Sec")
	testing.expect_value(t, ch_err, "")

	// Agent A (linked) and Agent B (unlinked).
	st, body, ok := test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		alice_tok,
		`{"handle":"agenta","display_name":"Agent A","runtime":"hosted","accounts_agent_id":"agt_a"}`,
	)
	testing.expect(t, ok && st == 201)
	ag_a: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ag_a, allocator = context.temp_allocator) == nil)
	_, _ = store_add_member(&srv.store, alice, ch.id, ag_a.actor.id, "member")

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		alice_tok,
		`{"handle":"agentb","display_name":"Agent B","runtime":"hosted"}`,
	)
	testing.expect(t, ok && st == 201)
	ag_b: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ag_b, allocator = context.temp_allocator) == nil)
	_, _ = store_add_member(&srv.store, alice, ch.id, ag_b.actor.id, "member")

	// Mention both agents -> creates pending triggers for both.
	st, _, ok = test_http_call(p, "POST", fmt.tprintf("/v1/channels/%s/messages", ch.id), alice_tok, `{"body":"@agenta @agentb hello"}`)
	testing.expect(t, ok && st == 201)

	// Find Agent A's pending trigger ID before claiming.
	pending_tid_a := ""
	{
		sync.mutex_lock(&srv.store.mu)
		for tid, tr in srv.store.agent_triggers {
			if tr.agent_actor_id == ag_a.actor.id {
				pending_tid_a = strings.clone(tid, context.temp_allocator)
				break
			}
		}
		sync.mutex_unlock(&srv.store.mu)
	}
	testing.expect(t, pending_tid_a != "")

	// 1. Auth checks: missing secret -> 401; normal human/agent token -> 403; missing X-Awen-Act-As -> 403.
	st, _, ok = test_http_call(p, "POST", "/v1/runtime/write-token", "", fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read"}}`, pending_tid_a))
	testing.expect(t, ok && st == 401)
	st, _, ok = test_http_call_with_headers(p, "POST", "/v1/runtime/write-token", alice_tok, {{"X-Awen-Act-As", ag_a.actor.id}}, fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read"}}`, pending_tid_a))
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call_with_headers(p, "POST", "/v1/runtime/write-token", ag_a.token, {{"X-Awen-Act-As", ag_a.actor.id}}, fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read"}}`, pending_tid_a))
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call(p, "POST", "/v1/runtime/write-token", rt_secret, fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read"}}`, pending_tid_a))
	testing.expect(t, ok && st == 403)

	// 2. Unclaimed (pending) trigger -> 409 trigger_not_claimed.
	st, body, ok = test_http_call_with_headers(
		p,
		"POST",
		"/v1/runtime/write-token",
		rt_secret,
		{{"X-Awen-Act-As", ag_a.actor.id}},
		fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read"}}`, pending_tid_a),
	)
	testing.expect(t, ok && st == 409)
	testing.expect(t, strings.contains(body, `"trigger_not_claimed"`))

	// Claim Agent A's trigger and Agent B's trigger.
	deliv_a, found_a, _ := store_claim_next_trigger(&srv.store, ag_a.actor)
	testing.expect(t, found_a)
	tr_a, _ := deliv_a.trigger.?

	deliv_b, found_b, _ := store_claim_next_trigger(&srv.store, ag_b.actor)
	testing.expect(t, found_b)
	tr_b, _ := deliv_b.trigger.?

	// 3. Worker cannot pass ctx / context / sub / channels / personal / mode / agent_id / organisation_id / audience -> 400.
	forbidden_payloads := [6]string{
		fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read","ctx":{{"personal":true}}}}`, tr_a.id),
		fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read","context":{{"channels":["ch_secret"]}}}}`, tr_a.id),
		fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read","sub":"usr_someone_else"}}`, tr_a.id),
		fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read","personal":true}}`, tr_a.id),
		fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read","mode":"scheduled"}}`, tr_a.id),
		fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read","organisation_id":"org_other"}}`, tr_a.id),
	}
	for payload in forbidden_payloads {
		st, body, ok = test_http_call_with_headers(p, "POST", "/v1/runtime/write-token", rt_secret, {{"X-Awen-Act-As", ag_a.actor.id}}, payload)
		testing.expect(t, ok && st == 400)
		testing.expect(t, strings.contains(body, `"client_context_forbidden"`))
	}

	// 4. Invalid or multiple scopes rejected (400).
	st, _, ok = test_http_call_with_headers(p, "POST", "/v1/runtime/write-token", rt_secret, {{"X-Awen-Act-As", ag_a.actor.id}}, fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read wiki:write"}}`, tr_a.id))
	testing.expect(t, ok && st == 400)
	st, _, ok = test_http_call_with_headers(p, "POST", "/v1/runtime/write-token", rt_secret, {{"X-Awen-Act-As", ag_a.actor.id}}, fmt.tprintf(`{{"trigger_id":"%s","scope":"documents:list"}}`, tr_a.id))
	testing.expect(t, ok && st == 400)

	// 5. Unlinked agent (Agent B) -> 422 agent_not_linked + admin_notice:true.
	st, body, ok = test_http_call_with_headers(p, "POST", "/v1/runtime/write-token", rt_secret, {{"X-Awen-Act-As", ag_b.actor.id}}, fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read"}}`, tr_b.id))
	testing.expect(t, ok && st == 422)
	testing.expect(t, strings.contains(body, `"agent_not_linked"`))
	testing.expect(t, strings.contains(body, `"admin_notice":true`))

	// 6. Link Agent B, then try to use Agent A's trigger while acting as Agent B -> 403 trigger_wrong_agent.
	_, _, perr := store_update_agent_profile(&srv.store, alice, ag_b.actor.id, Agent_Profile_Patch{has_accounts_agent_id = true, accounts_agent_id = "agt_b"})
	testing.expect_value(t, perr, "")
	st, body, ok = test_http_call_with_headers(p, "POST", "/v1/runtime/write-token", rt_secret, {{"X-Awen-Act-As", ag_b.actor.id}}, fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read"}}`, tr_a.id))
	testing.expect(t, ok && st == 403)
	testing.expect(t, strings.contains(body, `"trigger_wrong_agent"`))

	// 7. Custom endpoint path and custom Write audience succeed for Agent A's own claimed trigger.
	st, body, ok = test_http_call_with_headers(p, "POST", "/v1/runtime/write-token", rt_secret, {{"X-Awen-Act-As", ag_a.actor.id}}, fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read"}}`, tr_a.id))
	testing.expect(t, ok && st == 200)
	sync.mutex_lock(&ma.mu)
	testing.expect_value(t, ma.last_path, "/custom/agent-token")
	testing.expect(t, strings.contains(ma.last_body, `"audience":"https://app.visiwrite.app"`))
	testing.expect(t, !strings.contains(ma.last_body, `"organisation_id"`), "Accounts rejects unknown fields such as organisation_id")
	expect_accounts_body_keys_only(t, ma.last_body)
	sync.mutex_unlock(&ma.mu)

	// 7b. Profile allowed_tools enforcement: default read-only profile rejects wiki:write with 403 tool_not_allowed,
	// and empty allowed_tools: [] rejects both wiki:read and wiki:write.
	_, wt_denied := server_request_write_token_for_trigger(srv, ag_a.actor.id, tr_a.id, "wiki:write")
	testing.expect_value(t, wt_denied.http_status, 403)
	testing.expect_value(t, wt_denied.code, "tool_not_allowed")
	testing.expect_value(t, wt_denied.admin_notice, false)

	empty_tools := make([]string, 0, context.temp_allocator)
	_, _, perr_empty := store_update_agent_profile(&srv.store, alice, ag_a.actor.id, Agent_Profile_Patch{has_allowed_tools = true, allowed_tools = empty_tools})
	testing.expect_value(t, perr_empty, "")
	_, rd_denied := server_request_write_token_for_trigger(srv, ag_a.actor.id, tr_a.id, "wiki:read")
	testing.expect_value(t, rd_denied.http_status, 403)
	testing.expect_value(t, rd_denied.code, "tool_not_allowed")
	_, _, perr_reset := store_update_agent_profile(&srv.store, alice, ag_a.actor.id, Agent_Profile_Patch{has_allowed_tools = true, allowed_tools = nil})
	testing.expect_value(t, perr_reset, "")

	// 8. Claim-expired trigger is rejected (409 trigger_claim_expired).
	_, exp_err := server_request_write_token_for_trigger(srv, ag_a.actor.id, tr_a.id, "wiki:read", now_override = tr_a.claimed_at + 61)
	testing.expect_value(t, exp_err.http_status, 409)
	testing.expect_value(t, exp_err.code, "trigger_claim_expired")

	// 9. Completed trigger is rejected (409 trigger_not_claimed).
	_, aerr := store_ack_trigger(&srv.store, ag_a.actor, tr_a.id, "done")
	testing.expect_value(t, aerr, "")
	st, body, ok = test_http_call_with_headers(p, "POST", "/v1/runtime/write-token", rt_secret, {{"X-Awen-Act-As", ag_a.actor.id}}, fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read"}}`, tr_a.id))
	testing.expect(t, ok && st == 409)
	testing.expect(t, strings.contains(body, `"trigger_not_claimed"`))

	// 10. Local workspace without external_org_id -> 422 workspace_not_linked_to_accounts (asked AND scheduled!).
	boot, berr := store_bootstrap(&srv.store, "local-ws", "Local WS", "localbob", "Local Bob")
	testing.expect_value(t, berr, "")
	local_ag, _, laerr := store_create_agent_with_profile(
		&srv.store,
		boot.actor,
		boot.workspace.id,
		"locbot",
		"Loc Bot",
		Agent_Profile_Patch{has_accounts_agent_id = true, accounts_agent_id = "agt_loc"},
	)
	testing.expect_value(t, laerr, "")
	_, _ = store_add_member(&srv.store, boot.actor, boot.channel.id, local_ag.actor.id, "member")
	_, _, _, merr := store_post_message(&srv.store, boot.actor, boot.channel.id, "@locbot hi", "", "")
	testing.expect_value(t, merr, "")
	deliv_l, found_l, _ := store_claim_next_trigger(&srv.store, local_ag.actor)
	testing.expect(t, found_l)
	tr_l, _ := deliv_l.trigger.?
	_, lerr := server_request_write_token_for_trigger(srv, local_ag.actor.id, tr_l.id, "wiki:read")
	testing.expect_value(t, lerr.http_status, 422)
	testing.expect_value(t, lerr.code, "workspace_not_linked_to_accounts")
	testing.expect_value(t, lerr.admin_notice, true)
	_, _ = store_ack_trigger(&srv.store, local_ag.actor, tr_l.id, "done")

	local_auto, lauto_err := store_create_automation(&srv.store, boot.actor, boot.workspace.id, local_ag.actor.id, "0 9 * * *", "UTC", boot.channel.id, "Local sched", true)
	testing.expect_value(t, lauto_err, "")
	_, _, lrun_err := store_run_automation_now(&srv.store, boot.actor, local_auto.id)
	testing.expect_value(t, lrun_err, "")
	deliv_ls, found_ls, _ := store_claim_next_trigger(&srv.store, local_ag.actor)
	testing.expect(t, found_ls)
	tr_ls, _ := deliv_ls.trigger.?
	_, lserr := server_request_write_token_for_trigger(srv, local_ag.actor.id, tr_ls.id, "wiki:read")
	testing.expect_value(t, lserr.http_status, 422)
	testing.expect_value(t, lserr.code, "workspace_not_linked_to_accounts")
	testing.expect_value(t, lserr.admin_notice, true)

	// 11. Org-linked workspace human without Accounts subject -> 422 asker_not_linked_to_accounts.
	unlinked_human := protocol.Actor{
		id           = protocol.new_id("act"),
		workspace_id = strings.clone(ws_id),
		kind         = "human",
		handle       = "nosub",
		display_name = "No Sub",
		status       = "active",
		created_at   = protocol.now_unix(),
	}
	sync.mutex_lock(&srv.store.mu)
	srv.store.actors[unlinked_human.id] = unlinked_human
	sync.mutex_unlock(&srv.store.mu)
	_, _, _, uh_merr := store_post_message(&srv.store, unlinked_human, ch.id, "@agenta hello without sub", "", "")
	testing.expect_value(t, uh_merr, "")
	deliv_uh, found_uh, _ := store_claim_next_trigger(&srv.store, ag_a.actor)
	testing.expect(t, found_uh)
	tr_uh, _ := deliv_uh.trigger.?
	_, uh_tok_err := server_request_write_token_for_trigger(srv, ag_a.actor.id, tr_uh.id, "wiki:read")
	testing.expect_value(t, uh_tok_err.http_status, 422)
	testing.expect_value(t, uh_tok_err.code, "asker_not_linked_to_accounts")
}

@(test)
test_accounts_agent_link_postgres_persistence :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	pg_test_lock()
	db_url, has_db := os.lookup_env("AWEN_TEST_DATABASE_URL", context.temp_allocator)
	if !has_db || db_url == "" {
		db_url, has_db = os.lookup_env("AWEN_DATABASE_URL", context.temp_allocator)
	}
	if !has_db || db_url == "" {
		return
	}

	{
		conn, cerr := pq.connect(db_url)
		testing.expect_value(t, cerr, "")
		defer pq.close(conn)
		testing.expect_value(t, pg_run_migrations(conn), "")
		testing.expect_value(t, pq.exec_sql(conn, "TRUNCATE TABLE workspaces CASCADE"), "")
	}

	ws_id: string
	owner_tok: string
	agent_id: string

	// Phase 1: Create agent and link accounts_agent_id.
	{
		srv1 := new(Server)
		defer free(srv1)
		testing.expect_value(t, server_init(srv1, Config{host = "127.0.0.1", port = 0, database_url = db_url}), "")
		server_start_async(srv1)
		defer server_stop(srv1)
		p := srv1.bound_port

		st, body, ok := test_http_call(p, "POST", "/v1/auth/bootstrap", "", `{"slug":"pg-acc","workspace_name":"PG Acc","handle":"alice","display_name":"Alice"}`)
		testing.expect(t, ok && st == 201)
		boot: Bootstrap_Result
		testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)
		ws_id = strings.clone(boot.workspace.id)
		owner_tok = strings.clone(boot.token)

		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
			owner_tok,
			`{"handle":"pgwiki","display_name":"PG Wiki","accounts_agent_id":"agt_pg_persisted_1"}`,
		)
		testing.expect(t, ok && st == 201)
		ag: Agent_Result
		testing.expect(t, json.unmarshal(transmute([]byte)body, &ag, allocator = context.temp_allocator) == nil)
		agent_id = strings.clone(ag.actor.id)
	}

	// Phase 2: Restart server, verify accounts_agent_id hydrated, then unlink to null.
	{
		srv2 := new(Server)
		defer free(srv2)
		testing.expect_value(t, server_init(srv2, Config{host = "127.0.0.1", port = 0, database_url = db_url}), "")
		server_start_async(srv2)
		defer server_stop(srv2)
		p := srv2.bound_port

		st, body, ok := test_http_call(p, "GET", fmt.tprintf("/v1/agents/%s/profile", agent_id), owner_tok, "")
		testing.expect(t, ok && st == 200)
		prof: protocol.Agent_Profile
		testing.expect(t, json.unmarshal(transmute([]byte)body, &prof, allocator = context.temp_allocator) == nil)
		aid, has_aid := prof.accounts_agent_id.?
		testing.expect(t, has_aid && aid == "agt_pg_persisted_1")

		// Unlink via PATCH null.
		st, body, ok = test_http_call(p, "PATCH", fmt.tprintf("/v1/agents/%s/profile", agent_id), owner_tok, `{"accounts_agent_id":null}`)
		testing.expect(t, ok && st == 200)
		prof_unlinked: protocol.Agent_Profile
		testing.expect(t, json.unmarshal(transmute([]byte)body, &prof_unlinked, allocator = context.temp_allocator) == nil)
		_, has_unlinked := prof_unlinked.accounts_agent_id.?
		testing.expect(t, !has_unlinked)
	}

	// Phase 3: Restart again, verify NULL persisted.
	{
		srv3 := new(Server)
		defer free(srv3)
		testing.expect_value(t, server_init(srv3, Config{host = "127.0.0.1", port = 0, database_url = db_url}), "")
		server_start_async(srv3)
		defer server_stop(srv3)
		p := srv3.bound_port

		st, body, ok := test_http_call(p, "GET", fmt.tprintf("/v1/agents/%s/profile", agent_id), owner_tok, "")
		testing.expect(t, ok && st == 200)
		prof: protocol.Agent_Profile
		testing.expect(t, json.unmarshal(transmute([]byte)body, &prof, allocator = context.temp_allocator) == nil)
		_, has_aid := prof.accounts_agent_id.?
		testing.expect(t, !has_aid)
	}
}

@(test)
test_accounts_write_token_context_size_cap_and_no_store_header :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Verify encode_accounts_context_json enforces Accounts' 2 KiB context cap while retaining trigger's channel.
	many := make([]string, 150, context.temp_allocator)
	for i := 0; i < 150; i += 1 {
		many[i] = fmt.tprintf("ch_long_channel_identifier_%04d", i)
	}
	priority := many[149]
	encoded := encode_accounts_context_json(
		Write_Token_Context{channels = many, personal = false, mode = "asked"},
		priority,
		context.temp_allocator,
	)
	testing.expect(t, len(encoded) <= MAX_ACCOUNTS_CONTEXT_BYTES, "encoded context must not exceed 2 KiB")
	testing.expect(t, strings.contains(encoded, priority), "priority trigger channel must be preserved under truncation")
	testing.expect(t, !strings.contains(encoded, `"personal"`), "personal=false should be omitted")

	// 2. Verify empty channels serializes as [] (not null) and scheduled mode omits personal even if set defensively.
	empty_ctx := encode_accounts_context_json(
		Write_Token_Context{channels = nil, personal = false, mode = "scheduled"},
		"",
		context.temp_allocator,
	)
	testing.expect_value(t, empty_ctx, `{"channels":[],"mode":"scheduled"}`)

	// 3. Verify POST /v1/runtime/write-token sets Cache-Control: no-store on both 200 and error responses.
	ma := new(Mock_Accounts_Server)
	defer free(ma)
	testing.expect(t, mock_accounts_start(ma))
	defer mock_accounts_stop(ma)

	rt_secret := "rt_secret_nostore_test"
	accounts_url := fmt.tprintf("http://127.0.0.1:%d", ma.bound_port)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(
		t,
		server_init(
			srv,
			Config{
				host               = "127.0.0.1",
				port               = 0,
				runtime_secret     = rt_secret,
				accounts_base_url  = accounts_url,
				oidc_client_id     = "awen_cid",
				oidc_client_secret = "awen_csec",
			},
		),
		"",
	)
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	ws_id, alice, alice_tok := setup_accounts_org_member(t, srv, accounts_url, "org_ns_1", "usr_sub_alice", "alice@ex.test", "Alice", "owner")
	ch, _, _ := store_create_channel(&srv.store, alice, ws_id, "public", "ns-ch", "NS")

	st, body, ok := test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		alice_tok,
		`{"handle":"nsbot","display_name":"NS Bot","runtime":"hosted","accounts_agent_id":"agt_ns_1"}`,
	)
	testing.expect(t, ok && st == 201)
	ag: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ag, allocator = context.temp_allocator) == nil)
	_, _ = store_add_member(&srv.store, alice, ch.id, ag.actor.id, "member")
	_, _, _, _ = store_post_message(&srv.store, alice, ch.id, "@nsbot hi", "", "")
	deliv, found, _ := store_claim_next_trigger(&srv.store, ag.actor)
	testing.expect(t, found)
	tr, _ := deliv.trigger.?

	st_ok, hdrs_ok, _, _, rok := raw_http_call(
		p,
		"POST",
		"/v1/runtime/write-token",
		{fmt.tprintf("Authorization: Bearer %s", rt_secret), fmt.tprintf("X-Awen-Act-As: %s", ag.actor.id)},
		fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read"}}`, tr.id),
	)
	testing.expect(t, rok && st_ok == 200)
	testing.expect_value(t, hdrs_ok["cache-control"], "no-store")

	st_err, hdrs_err, _, _, rerr := raw_http_call(
		p,
		"POST",
		"/v1/runtime/write-token",
		{fmt.tprintf("Authorization: Bearer %s", rt_secret), fmt.tprintf("X-Awen-Act-As: %s", ag.actor.id)},
		fmt.tprintf(`{{"trigger_id":"%s","scope":"invalid:scope"}}`, tr.id),
	)
	testing.expect(t, rerr && st_err == 400)
	testing.expect_value(t, hdrs_err["cache-control"], "no-store")

	// Early validation errors (bad JSON, missing X-Awen-Act-As) also emit Cache-Control: no-store.
	st_badjson, hdrs_badjson, _, _, rbok := raw_http_call(
		p,
		"POST",
		"/v1/runtime/write-token",
		{fmt.tprintf("Authorization: Bearer %s", rt_secret), fmt.tprintf("X-Awen-Act-As: %s", ag.actor.id)},
		`{not-valid-json`,
	)
	testing.expect(t, rbok && st_badjson == 400)
	testing.expect_value(t, hdrs_badjson["cache-control"], "no-store")

	st_noact, hdrs_noact, _, _, rnaok := raw_http_call(
		p,
		"POST",
		"/v1/runtime/write-token",
		{fmt.tprintf("Authorization: Bearer %s", rt_secret)},
		fmt.tprintf(`{{"trigger_id":"%s","scope":"wiki:read"}}`, tr.id),
	)
	testing.expect(t, rnaok && st_noact == 403)
	testing.expect_value(t, hdrs_noact["cache-control"], "no-store")

	_, _ = store_ack_trigger(&srv.store, ag.actor, tr.id, "done")

	// 4. Truncation cache-key test: two triggers with >2 KiB of shared public channels and different
	// trigger.channel_id MUST NOT share a stale truncated cache entry.
	extra_chs := make([]protocol.Channel, 110, context.temp_allocator)
	for i := 0; i < 110; i += 1 {
		c_i, _, c_err := store_create_channel(&srv.store, alice, ws_id, "public", fmt.tprintf("trunc-ch-%03d", i), "")
		testing.expect_value(t, c_err, "")
		_, m_err := store_add_member(&srv.store, alice, c_i.id, ag.actor.id, "member")
		testing.expect_value(t, m_err, "")
		extra_chs[i] = c_i
	}

	// Pick two channels whose IDs are guaranteed to fall outside each other's truncated prefix:
	// sort by ID and take the two lexicographically last channels (index 108 and 109).
	sorted_ids := make([]string, len(extra_chs), context.temp_allocator)
	for c_i, i in extra_chs {
		sorted_ids[i] = c_i.id
	}
	// Simple insertion sort to avoid adding another import.
	for i := 1; i < len(sorted_ids); i += 1 {
		key := sorted_ids[i]
		j := i - 1
		for j >= 0 && sorted_ids[j] > key {
			sorted_ids[j + 1] = sorted_ids[j]
			j -= 1
		}
		sorted_ids[j + 1] = key
	}
	ch_tail_1 := sorted_ids[len(sorted_ids) - 2]
	ch_tail_2 := sorted_ids[len(sorted_ids) - 1]

	sync.mutex_lock(&ma.mu)
	calls_before := ma.call_count
	sync.mutex_unlock(&ma.mu)

	_, _, _, m1err := store_post_message(&srv.store, alice, ch_tail_1, "@nsbot check tail 1", "", "")
	testing.expect_value(t, m1err, "")
	d1, f1, _ := store_claim_next_trigger(&srv.store, ag.actor)
	testing.expect(t, f1)
	tr1, _ := d1.trigger.?
	res_t1, err_t1 := server_request_write_token_for_trigger(srv, ag.actor.id, tr1.id, "wiki:read")
	testing.expect_value(t, err_t1.http_status, 0)
	sync.mutex_lock(&ma.mu)
	calls_after_1 := ma.call_count
	body_t1 := strings.clone(ma.last_body, context.temp_allocator)
	sync.mutex_unlock(&ma.mu)
	testing.expect_value(t, calls_after_1, calls_before + 1)
	testing.expect(t, strings.contains(body_t1, ch_tail_1), "first truncated context must contain ch_tail_1")
	testing.expect(t, !strings.contains(body_t1, ch_tail_2), "ch_tail_2 should have been truncated out of first context")
	_, _ = store_ack_trigger(&srv.store, ag.actor, tr1.id, "done")

	_, _, _, m2err := store_post_message(&srv.store, alice, ch_tail_2, "@nsbot check tail 2", "", "")
	testing.expect_value(t, m2err, "")
	d2, f2, _ := store_claim_next_trigger(&srv.store, ag.actor)
	testing.expect(t, f2)
	tr2, _ := d2.trigger.?
	res_t2, err_t2 := server_request_write_token_for_trigger(srv, ag.actor.id, tr2.id, "wiki:read")
	testing.expect_value(t, err_t2.http_status, 0)
	testing.expect(t, res_t2.token != res_t1.token, "second truncated trigger must NOT reuse stale cached token from ch_tail_1")
	sync.mutex_lock(&ma.mu)
	calls_after_2 := ma.call_count
	body_t2 := strings.clone(ma.last_body, context.temp_allocator)
	sync.mutex_unlock(&ma.mu)
	testing.expect_value(t, calls_after_2, calls_before + 2)
	testing.expect(t, strings.contains(body_t2, ch_tail_2), "second truncated context must contain ch_tail_2")
	testing.expect(t, !strings.contains(body_t2, ch_tail_1), "ch_tail_1 should have been truncated out of second context")
	_, _ = store_ack_trigger(&srv.store, ag.actor, tr2.id, "done")

	// 5. Verify Write_Token_Cache frees all heap allocations (zero leaks on overwrite, expiry, invalidation, destroy).
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		context.allocator = mem.tracking_allocator(&track)
		cache: Write_Token_Cache
		write_token_cache_init(&cache)
		k1 := write_token_cache_key("agt_1", "acc_1", "org_1", "write", "wiki:read", "auth0|user1", `{"channels":["ch_1"],"mode":"asked"}`)
		k2 := write_token_cache_key("agt_1", "acc_1", "org_1", "write", "wiki:write", "auth0|user1", `{"channels":["ch_1"],"mode":"asked"}`)
		k3 := write_token_cache_key("agt_2", "acc_2", "org_1", "write", "wiki:read", "auth0|user2", `{"channels":["ch_2"],"mode":"asked"}`)
		// Put + overwrite k1
		write_token_cache_put(&cache, k1, "agt_1", "tok_v1", 2000, 1000)
		write_token_cache_put(&cache, k1, "agt_1", "tok_v2", 2100, 1000)
		// Put k2 (will expire on get) and k3 (will be pruned / destroyed)
		write_token_cache_put(&cache, k2, "agt_1", "tok_k2", 1100, 1000)
		write_token_cache_put(&cache, k3, "agt_2", "tok_k3", 2500, 1000)
		// Expire k2 via get
		_, hit_expired := write_token_cache_get(&cache, k2, 1080)
		testing.expect(t, !hit_expired)
		// Invalidate agt_1 (frees k1)
		write_token_cache_invalidate_agent(&cache, "agt_1")
		// Destroy frees remaining k3 and map
		write_token_cache_destroy(&cache)
	}
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// Accounts' POST /api/apps/agent-token answers 422 to unknown fields, so the request
// body may only carry agent_id, audience, scope, sub and context.
@(private = "file")
expect_accounts_body_keys_only :: proc(t: ^testing.T, body: string, loc := #caller_location) {
	val, perr := json.parse(transmute([]byte)body, allocator = context.temp_allocator)
	testing.expect(t, perr == .None, "Accounts request body must be JSON", loc = loc)
	obj, is_obj := val.(json.Object)
	testing.expect(t, is_obj, "Accounts request body must be a JSON object", loc = loc)
	for k in obj {
		switch k {
		case "agent_id", "audience", "scope", "sub", "context":
		case:
			testing.expectf(t, false, "unexpected field %q in Accounts agent-token request", k, loc = loc)
		}
	}
}

// Every refusal code in VisiGrid-api docs/agent-tokens.md maps to a specific error.
@(test)
test_accounts_refusal_codes_from_docs_are_mapped :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	Case :: struct {
		raw:    string,
		status: int,
		code:   string,
	}
	cases := []Case{
		{"app_not_permitted", 403, ""},
		{"multiple_scopes", 400, "accounts_scope_not_allowed"},
		{"invalid_scope", 400, "accounts_scope_not_allowed"},
		{"invalid_context", 400, "accounts_invalid_context"},
		{"unknown_agent", 404, "accounts_agent_not_found"},
		{"unknown_audience", 400, "accounts_unknown_audience"},
		{"agent_disabled", 403, "accounts_agent_disabled"},
		{"agent_not_enabled_for_app", 403, "accounts_agent_not_enabled_for_awen"},
		{"agent_not_enabled_for_audience", 403, "accounts_agent_not_enabled_for_write"},
		{"scope_not_allowed", 403, "accounts_scope_not_allowed"},
		{"sub_not_member", 403, "accounts_sub_not_member"},
		{"member_app_not_allowed", 403, "accounts_member_app_not_allowed"},
	}
	for c in cases {
		e := map_accounts_refusal_code(c.raw, c.status)
		testing.expectf(t, e.code != "accounts_token_refused", "%s fell through to the generic refusal", c.raw)
		if c.code != "" {
			testing.expect_value(t, e.code, c.code)
		}
	}
}
