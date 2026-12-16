#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

import "awen:pq"
import "awen:protocol"

@(private)
test_http_call_with_headers :: proc(
	port: int,
	method: string,
	path: string,
	token: string,
	extra_headers: [][2]string,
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

	b := strings.builder_make(0, 512, context.temp_allocator)
	fmt.sbprintf(&b, "%s %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n", method, path, port)
	if token != "" {
		fmt.sbprintf(&b, "Authorization: Bearer %s\r\n", token)
	}
	for h in extra_headers {
		fmt.sbprintf(&b, "%s: %s\r\n", h[0], h[1])
	}
	fmt.sbprintf(&b, "Content-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", len(body), body)
	req := strings.to_string(b)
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

@(test)
test_runtime_secret_constant_time_helper :: proc(t: ^testing.T) {
	testing.expect(t, !runtime_secret_matches("", ""))
	testing.expect(t, !runtime_secret_matches("abc", ""))
	testing.expect(t, !runtime_secret_matches("", "abc"))
	testing.expect(t, !runtime_secret_matches("wrong", "right-secret"))
	testing.expect(t, !runtime_secret_matches("right-secrex", "right-secret"))
	testing.expect(t, runtime_secret_matches("right-secret", "right-secret"))
}

@(test)
test_runtime_impersonation_auth_membership_audit_and_list :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	secret := "rt_secret_super_strong_test_value_123456"

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0, runtime_secret = secret}), "")
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	// Bootstrap workspace 1 + human Alice.
	st, body, ok := test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"rt-co","workspace_name":"Runtime Co","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	// Bootstrap workspace 2 + human Bob for workspace filtering tests.
	st, body, ok = test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"rt-other","workspace_name":"Other Co","handle":"bob","display_name":"Bob"}`,
	)
	testing.expect(t, ok && st == 201)
	boot2: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot2, allocator = context.temp_allocator) == nil)

	// Spawn hosted enabled agent (@scout), external agent (@ext), paused agent (@paused), and revoked agent (@revoked).
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"scout","display_name":"Scout","runtime":"hosted","enabled":true,"send_mode":"direct"}`,
	)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"ext","display_name":"External","runtime":"external","enabled":true}`,
	)
	testing.expect(t, ok && st == 201)
	ext_ag: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ext_ag, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"paused","display_name":"Paused","runtime":"hosted","enabled":false}`,
	)
	testing.expect(t, ok && st == 201)
	paused_ag: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &paused_ag, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"revoked","display_name":"Revoked","runtime":"hosted","enabled":true}`,
	)
	testing.expect(t, ok && st == 201)
	revoked_ag: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &revoked_ag, allocator = context.temp_allocator) == nil)

	// Revoke @revoked.
	st, _, ok = test_http_call(
		p,
		"DELETE",
		fmt.tprintf("/v1/workspaces/%s/actors/%s", boot.workspace.id, revoked_ag.actor.id),
		boot.token,
		"",
	)
	testing.expect(t, ok && st == 200)

	// Spawn a hosted agent in workspace 2 (@ws2bot).
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot2.workspace.id),
		boot2.token,
		`{"handle":"ws2bot","display_name":"WS2 Bot","runtime":"hosted","enabled":true}`,
	)
	testing.expect(t, ok && st == 201)
	ws2_ag: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ws2_ag, allocator = context.temp_allocator) == nil)

	// 1. Runtime-only agent listing endpoint: GET /v1/runtime/agents
	Runtime_List_Resp :: struct {
		agents: []Runtime_Agent_Entry `json:"agents"`,
	}

	// Rejected for missing token (401), wrong secret (401), normal human token (403), normal agent token (403).
	st, _, ok = test_http_call(p, "GET", "/v1/runtime/agents", "", "")
	testing.expect(t, ok && st == 401)
	st, _, ok = test_http_call(p, "GET", "/v1/runtime/agents", "wrong-secret", "")
	testing.expect(t, ok && st == 401)
	st, _, ok = test_http_call(p, "GET", "/v1/runtime/agents", boot.token, "")
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call(p, "GET", "/v1/runtime/agents", scout.token, "")
	testing.expect(t, ok && st == 403)

	// Allowed with runtime secret: lists ONLY active, hosted, enabled agents across workspaces.
	st, body, ok = test_http_call(p, "GET", "/v1/runtime/agents", secret, "")
	testing.expect(t, ok && st == 200)
	list_all: Runtime_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &list_all, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(list_all.agents), 2)

	// Filtered by workspace_id: returns only @scout.
	st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/runtime/agents?workspace_id=%s", boot.workspace.id), secret, "")
	testing.expect(t, ok && st == 200)
	list_ws1: Runtime_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &list_ws1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(list_ws1.agents), 1)
	testing.expect_value(t, list_ws1.agents[0].actor.id, scout.actor.id)
	testing.expect_value(t, list_ws1.agents[0].profile.runtime, "hosted")
	testing.expect(t, list_ws1.agents[0].profile.enabled)

	// 2. Impersonation succeeds for hosted + enabled @scout.
	Me_Check :: struct {
		actor:     protocol.Actor     `json:"actor"`,
		workspace: protocol.Workspace `json:"workspace"`,
	}
	st, body, ok = test_http_call_with_headers(p, "GET", "/v1/me", secret, {{"X-Awen-Act-As", scout.actor.id}}, "")
	testing.expect(t, ok && st == 200)
	me: Me_Check
	testing.expect(t, json.unmarshal(transmute([]byte)body, &me, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, me.actor.id, scout.actor.id)
	testing.expect_value(t, me.workspace.id, boot.workspace.id)

	// 3. Impersonation REJECTED for all disallowed targets & bad headers/tokens.
	// External agent -> 403
	st, _, ok = test_http_call_with_headers(p, "GET", "/v1/me", secret, {{"X-Awen-Act-As", ext_ag.actor.id}}, "")
	testing.expect(t, ok && st == 403)
	// Paused agent -> 403
	st, _, ok = test_http_call_with_headers(p, "GET", "/v1/me", secret, {{"X-Awen-Act-As", paused_ag.actor.id}}, "")
	testing.expect(t, ok && st == 403)
	// Revoked agent -> 403
	st, _, ok = test_http_call_with_headers(p, "GET", "/v1/me", secret, {{"X-Awen-Act-As", revoked_ag.actor.id}}, "")
	testing.expect(t, ok && st == 403)
	// Human target -> 403
	st, _, ok = test_http_call_with_headers(p, "GET", "/v1/me", secret, {{"X-Awen-Act-As", boot.actor.id}}, "")
	testing.expect(t, ok && st == 403)
	// Non-existent target -> 403
	st, _, ok = test_http_call_with_headers(p, "GET", "/v1/me", secret, {{"X-Awen-Act-As", "agt_does_not_exist"}}, "")
	testing.expect(t, ok && st == 403)
	// Missing X-Awen-Act-As header with valid runtime secret -> 403
	st, _, ok = test_http_call_with_headers(p, "GET", "/v1/me", secret, nil, "")
	testing.expect(t, ok && st == 403)
	// Empty X-Awen-Act-As header with valid runtime secret -> 403
	st, _, ok = test_http_call_with_headers(p, "GET", "/v1/me", secret, {{"X-Awen-Act-As", "   "}}, "")
	testing.expect(t, ok && st == 403)
	// Wrong secret with X-Awen-Act-As -> 401
	st, _, ok = test_http_call_with_headers(p, "GET", "/v1/me", "wrong-secret", {{"X-Awen-Act-As", scout.actor.id}}, "")
	testing.expect(t, ok && st == 401)
	// Normal human token with X-Awen-Act-As -> 403 (NEVER accepted!)
	st, _, ok = test_http_call_with_headers(p, "GET", "/v1/me", boot.token, {{"X-Awen-Act-As", scout.actor.id}}, "")
	testing.expect(t, ok && st == 403)
	// Normal agent token with X-Awen-Act-As -> 403 (NEVER accepted!)
	st, _, ok = test_http_call_with_headers(p, "GET", "/v1/me", scout.token, {{"X-Awen-Act-As", scout.actor.id}}, "")
	testing.expect(t, ok && st == 403)
	// Mismatched explicit X-Awen-Workspace header -> 403
	st, _, ok = test_http_call_with_headers(
		p,
		"GET",
		"/v1/me",
		secret,
		{{"X-Awen-Act-As", scout.actor.id}, {"X-Awen-Workspace", boot2.workspace.id}},
		"",
	)
	testing.expect(t, ok && st == 403)

	// 4. Channel membership is enforced on impersonated actions.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"kind":"private","name":"secret-ops","topic":"Top secret"}`,
	)
	testing.expect(t, ok && st == 201)
	priv_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &priv_ch, allocator = context.temp_allocator) == nil)

	// @scout is NOT a member of #secret-ops: read, post, draft, status all fail.
	act_as_scout := [][2]string{{"X-Awen-Act-As", scout.actor.id}}
	st, _, ok = test_http_call_with_headers(p, "GET", fmt.tprintf("/v1/channels/%s/messages", priv_ch.id), secret, act_as_scout, "")
	testing.expect(t, ok && st == 404)
	st, _, ok = test_http_call_with_headers(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", priv_ch.id),
		secret,
		act_as_scout,
		`{"body":"sneaky"}`,
	)
	testing.expect(t, ok && st == 400)
	st, _, ok = test_http_call_with_headers(
		p,
		"POST",
		"/v1/agents/me/drafts",
		secret,
		act_as_scout,
		fmt.tprintf(`{{"channel_id":"%s","body":"sneaky draft"}}`, priv_ch.id),
	)
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call_with_headers(
		p,
		"POST",
		"/v1/agents/me/status",
		secret,
		act_as_scout,
		fmt.tprintf(`{{"channel_id":"%s","state":"thinking"}}`, priv_ch.id),
	)
	testing.expect(t, ok && st == 403)

	// Add @scout to #secret-ops and #general.
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", priv_ch.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
	)
	testing.expect(t, ok && st == 200)
	st, _, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
	)
	testing.expect(t, ok && st == 200)

	// Now Alice mentions @scout in #secret-ops, and the runtime impersonates @scout to:
	// claim trigger, set status, post message, react, create draft, and ack trigger.
	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", priv_ch.id),
		boot.token,
		`{"body":"@scout status check?"}`,
	)
	testing.expect(t, ok && st == 201)
	alice_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &alice_msg, allocator = context.temp_allocator) == nil)

	// Claim trigger via impersonation.
	st, body, ok = test_http_call_with_headers(p, "GET", "/v1/agents/me/triggers?wait=0", secret, act_as_scout, "")
	testing.expect(t, ok && st == 200)
	delivery: protocol.Agent_Trigger_Delivery
	testing.expect(t, json.unmarshal(transmute([]byte)body, &delivery, allocator = context.temp_allocator) == nil)
	trig, has_trig := delivery.trigger.?
	testing.expect(t, has_trig)
	testing.expect_value(t, trig.kind, "mention")
	testing.expect_value(t, trig.channel_id, priv_ch.id)

	// Set status via impersonation.
	st, _, ok = test_http_call_with_headers(
		p,
		"POST",
		"/v1/agents/me/status",
		secret,
		act_as_scout,
		fmt.tprintf(`{{"channel_id":"%s","thread_root_id":"%s","state":"thinking","detail":"Checking"}}`, priv_ch.id, alice_msg.id),
	)
	testing.expect(t, ok && st == 200)

	// Post reply via impersonation.
	st, body, ok = test_http_call_with_headers(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", priv_ch.id),
		secret,
		act_as_scout,
		fmt.tprintf(`{{"body":"All systems green.","thread_root_id":"%s"}}`, alice_msg.id),
	)
	testing.expect(t, ok && st == 201)
	reply_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &reply_msg, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, reply_msg.author_id, scout.actor.id)
	testing.expect_value(t, reply_msg.thread_root_id, alice_msg.id)

	// Create draft via impersonation.
	st, body, ok = test_http_call_with_headers(
		p,
		"POST",
		"/v1/agents/me/drafts",
		secret,
		act_as_scout,
		fmt.tprintf(`{{"channel_id":"%s","thread_root_id":"%s","body":"Draft follow-up"}}`, priv_ch.id, alice_msg.id),
	)
	testing.expect(t, ok && st == 201)
	draft: protocol.Agent_Draft
	testing.expect(t, json.unmarshal(transmute([]byte)body, &draft, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, draft.agent_actor_id, scout.actor.id)

	// React via impersonation.
	st, _, ok = test_http_call_with_headers(
		p,
		"POST",
		fmt.tprintf("/v1/messages/%s/reactions", alice_msg.id),
		secret,
		act_as_scout,
		`{"emoji":"eyes"}`,
	)
	testing.expect(t, ok && st == 201)

	// Start jam via impersonation.
	st, body, ok = test_http_call_with_headers(
		p,
		"POST",
		fmt.tprintf("/v1/channels/%s/jams", priv_ch.id),
		secret,
		act_as_scout,
		`{"title":"Incident Sync"}`,
	)
	testing.expect(t, ok && st == 201)
	Jam_Resp :: struct {
		jam: protocol.Jam `json:"jam"`,
	}
	jam_resp: Jam_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &jam_resp, allocator = context.temp_allocator) == nil)
	testing.expect(t, jam_resp.jam.id != "")

	// Ack trigger via impersonation.
	st, _, ok = test_http_call_with_headers(
		p,
		"POST",
		fmt.tprintf("/v1/agents/me/triggers/%s/ack", trig.id),
		secret,
		act_as_scout,
		`{"result":"done"}`,
	)
	testing.expect(t, ok && st == 200)

	// 5. Verify audit logs record "via hosted runtime" for message post, draft creation, reaction, and jam start.
	Audit_Resp :: struct {
		audit_logs: []protocol.Audit_Log_Entry `json:"audit_logs"`,
	}
	st, body, ok = test_http_call(p, "GET", fmt.tprintf("/v1/workspaces/%s/audit-logs", boot.workspace.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	audits: Audit_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &audits, allocator = context.temp_allocator) == nil)

	found_msg_audit := false
	found_draft_audit := false
	found_react_audit := false
	found_jam_audit := false
	for e in audits.audit_logs {
		if e.actor_id != scout.actor.id {
			continue
		}
		if e.action == "message.created" && e.target_id == reply_msg.id && strings.contains(e.detail, "via hosted runtime") {
			found_msg_audit = true
		}
		if e.action == "agent.draft" && e.target_id == draft.id && strings.contains(e.detail, "via hosted runtime") {
			found_draft_audit = true
		}
		if e.action == "reaction.added" && e.target_id == alice_msg.id && strings.contains(e.detail, "via hosted runtime") {
			found_react_audit = true
		}
		if e.action == "jam.started" && e.target_id == jam_resp.jam.id && strings.contains(e.detail, "via hosted runtime") {
			found_jam_audit = true
		}
	}
	testing.expect(t, found_msg_audit, "expected message.created audit log via hosted runtime")
	testing.expect(t, found_draft_audit, "expected agent.draft audit log via hosted runtime")
	testing.expect(t, found_react_audit, "expected reaction.added audit log via hosted runtime")
	testing.expect(t, found_jam_audit, "expected jam.started audit log via hosted runtime")
}

@(test)
test_runtime_impersonation_disabled_when_secret_unset :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0, runtime_secret = ""}), "")
	server_start_async(srv)
	defer server_stop(srv)
	p := srv.bound_port

	st, body, ok := test_http_call(
		p,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"no-rt","workspace_name":"No RT","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		p,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"scout","display_name":"Scout"}`,
	)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	// Runtime endpoint rejected when secret unset.
	st, _, ok = test_http_call(p, "GET", "/v1/runtime/agents", "anything", "")
	testing.expect(t, ok && st == 401)
	st, _, ok = test_http_call(p, "GET", "/v1/runtime/agents", boot.token, "")
	testing.expect(t, ok && st == 403)

	// X-Awen-Act-As rejected for normal token even when secret unset.
	st, _, ok = test_http_call_with_headers(p, "GET", "/v1/me", boot.token, {{"X-Awen-Act-As", scout.actor.id}}, "")
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call_with_headers(p, "GET", "/v1/me", "bogus", {{"X-Awen-Act-As", scout.actor.id}}, "")
	testing.expect(t, ok && st == 401)
}

@(test)
test_runtime_impersonation_audit_postgres_persistence :: proc(t: ^testing.T) {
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

	secret := "rt_pg_test_secret_987654321"
	boot: Bootstrap_Result
	scout: Agent_Result
	reply_msg: protocol.Message
	draft: protocol.Agent_Draft

	// Server 1: post message and create draft via hosted runtime impersonation.
	{
		srv1 := new(Server)
		defer free(srv1)
		testing.expect_value(t, server_init(srv1, Config{host = "127.0.0.1", port = 0, database_url = db_url, runtime_secret = secret}), "")
		server_start_async(srv1)
		defer server_stop(srv1)
		p := srv1.bound_port

		st, body, ok := test_http_call(
			p,
			"POST",
			"/v1/auth/bootstrap",
			"",
			`{"slug":"rt-pg","workspace_name":"RT PG","handle":"alice","display_name":"Alice"}`,
		)
		testing.expect(t, ok && st == 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
			boot.token,
			`{"handle":"scout","display_name":"Scout","runtime":"hosted","enabled":true}`,
		)
		testing.expect(t, ok && st == 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

		st, _, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
			boot.token,
			fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
		)
		testing.expect(t, ok && st == 200)

		act_as := [][2]string{{"X-Awen-Act-As", scout.actor.id}}
		st, body, ok = test_http_call_with_headers(
			p,
			"POST",
			fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
			secret,
			act_as,
			`{"body":"Hello from hosted runtime"}`,
		)
		testing.expect(t, ok && st == 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &reply_msg, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call_with_headers(
			p,
			"POST",
			"/v1/agents/me/drafts",
			secret,
			act_as,
			fmt.tprintf(`{{"channel_id":"%s","body":"Draft from hosted runtime"}}`, boot.channel.id),
		)
		testing.expect(t, ok && st == 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &draft, allocator = context.temp_allocator) == nil)
	}

	// Server 2: restart against Postgres and verify audit entries persisted.
	{
		srv2 := new(Server)
		defer free(srv2)
		testing.expect_value(t, server_init(srv2, Config{host = "127.0.0.1", port = 0, database_url = db_url, runtime_secret = secret}), "")
		server_start_async(srv2)
		defer server_stop(srv2)
		p := srv2.bound_port

		Audit_Resp :: struct {
			audit_logs: []protocol.Audit_Log_Entry `json:"audit_logs"`,
		}
		st, body, ok := test_http_call(p, "GET", fmt.tprintf("/v1/workspaces/%s/audit-logs", boot.workspace.id), boot.token, "")
		testing.expect(t, ok && st == 200)
		audits: Audit_Resp
		testing.expect(t, json.unmarshal(transmute([]byte)body, &audits, allocator = context.temp_allocator) == nil)

		found_msg := false
		found_draft := false
		for e in audits.audit_logs {
			if e.actor_id == scout.actor.id && e.action == "message.created" && e.target_id == reply_msg.id && strings.contains(e.detail, "via hosted runtime") {
				found_msg = true
			}
			if e.actor_id == scout.actor.id && e.action == "agent.draft" && e.target_id == draft.id && strings.contains(e.detail, "via hosted runtime") {
				found_draft = true
			}
		}
		testing.expect(t, found_msg, "persisted message.created audit log via hosted runtime")
		testing.expect(t, found_draft, "persisted agent.draft audit log via hosted runtime")
	}
}
