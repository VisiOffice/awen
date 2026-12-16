#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "awen:pq"
import "awen:protocol"

@(test)
test_agent_profile_create_defaults_and_custom_fields :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	// Bootstrap workspace + owner
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"prof-acme","workspace_name":"Prof Acme","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)
	ws_id := boot.workspace.id

	// 1. Create agent with NO profile fields -> gets safe defaults
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		boot.token,
		`{"handle":"defaultbot","display_name":"Default Bot"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	def_res: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &def_res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, def_res.profile.actor_id, def_res.actor.id)
	testing.expect_value(t, def_res.profile.workspace_id, ws_id)
	testing.expect_value(t, def_res.profile.instructions, "")
	testing.expect_value(t, def_res.profile.model, "")
	testing.expect_value(t, def_res.profile.autonomy, "on_request")
	testing.expect_value(t, def_res.profile.send_mode, "draft")
	testing.expect_value(t, def_res.profile.runtime, "hosted")
	testing.expect_value(t, def_res.profile.enabled, true)
	_, has_def_budget := def_res.profile.daily_turn_budget.?
	testing.expect(t, !has_def_budget, "default daily_turn_budget should be nil")
	_, has_def_tools := def_res.profile.allowed_tools.?
	testing.expect(t, !has_def_tools, "default allowed_tools should be nil (safe default set)")

	// 2. Create agent with flat optional profile fields
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		boot.token,
		`{
			"handle": "scout",
			"display_name": "Scout",
			"instructions": "You are Scout, our research agent. Answer with sources.",
			"model": "anthropic/claude-sonnet-4-6",
			"autonomy": "suggest",
			"send_mode": "direct",
			"runtime": "external",
			"enabled": false,
			"daily_turn_budget": 40,
			"allowed_tools": ["read_messages", "search", "post_message", "search"]
		}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	scout_res: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout_res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, scout_res.profile.instructions, "You are Scout, our research agent. Answer with sources.")
	testing.expect_value(t, scout_res.profile.model, "anthropic/claude-sonnet-4-6")
	testing.expect_value(t, scout_res.profile.autonomy, "suggest")
	testing.expect_value(t, scout_res.profile.send_mode, "direct")
	testing.expect_value(t, scout_res.profile.runtime, "external")
	testing.expect_value(t, scout_res.profile.enabled, false)
	scout_budget, has_scout_budget := scout_res.profile.daily_turn_budget.?
	testing.expect(t, has_scout_budget)
	testing.expect_value(t, scout_budget, i32(40))
	scout_tools, has_scout_tools := scout_res.profile.allowed_tools.?
	testing.expect(t, has_scout_tools)
	testing.expect_value(t, len(scout_tools), 3) // deduplicated
	testing.expect_value(t, scout_tools[0], "read_messages")
	testing.expect_value(t, scout_tools[1], "search")
	testing.expect_value(t, scout_tools[2], "post_message")

	// 3. Create agent with nested profile object and openai-compatible provider prefix
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		boot.token,
		`{
			"handle": "localbot",
			"display_name": "Local Bot",
			"profile": {
				"instructions": "Run on local vLLM.",
				"model": "openai-compatible/meta-llama/llama-3.3-70b",
				"autonomy": "act",
				"daily_turn_budget": 0
			}
		}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	local_res: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &local_res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, local_res.profile.model, "openai-compatible/meta-llama/llama-3.3-70b")
	testing.expect_value(t, local_res.profile.autonomy, "act")
	local_budget, has_local_budget := local_res.profile.daily_turn_budget.?
	testing.expect(t, has_local_budget)
	testing.expect_value(t, local_budget, i32(0))

	// 4. Invalid profile fields are rejected with 400 and do not create the agent actor
	bad_payloads := [?]string{
		`{"handle":"bad1","model":"claude-sonnet-4-6"}`,
		`{"handle":"bad2","model":"anthropic/"}`,
		`{"handle":"bad3","model":"Anthropic/claude"}`,
		`{"handle":"bad4","autonomy":"yolo"}`,
		`{"handle":"bad5","send_mode":"whisper"}`,
		`{"handle":"bad6","runtime":"local"}`,
		`{"handle":"bad7","daily_turn_budget":-5}`,
		`{"handle":"bad8","allowed_tools":["bad tool!"]}`,
	}
	for payload in bad_payloads {
		st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/agents", ws_id), boot.token, payload)
		testing.expect(t, ok)
		testing.expect_value(t, st, 400)
	}

	// Verify none of bad1..bad8 were created
	actors := store_list_actors(&srv.store, ws_id)
	for a in actors {
		testing.expect(t, !strings.has_prefix(a.handle, "bad"), "invalid create must not persist agent actor")
	}
}

@(test)
test_agent_profile_rbac_owner_admin_member_and_cross_workspace :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	// Provision managed org workspace #1 with owner, admin, member1 (agent owner), and member2 (other member)
	u_owner, _ := store_upsert_user(&srv.store, "https://accounts.example.test", "sub-o", "o@example.test", "Owner", "{}")
	u_admin, _ := store_upsert_user(&srv.store, "https://accounts.example.test", "sub-a", "a@example.test", "Admin", "{}")
	u_mem1, _ := store_upsert_user(&srv.store, "https://accounts.example.test", "sub-m1", "m1@example.test", "Member One", "{}")
	u_mem2, _ := store_upsert_user(&srv.store, "https://accounts.example.test", "sub-m2", "m2@example.test", "Member Two", "{}")
	u_out, _ := store_upsert_user(&srv.store, "https://accounts.example.test", "sub-out", "out@example.test", "Outsider", "{}")

	_ = store_sync_external_orgs(&srv.store, u_owner, {{organisation_id = "org-prof-1", name = "Org One", role = "owner"}})
	_ = store_sync_external_orgs(&srv.store, u_admin, {{organisation_id = "org-prof-1", name = "Org One", role = "admin"}})
	_ = store_sync_external_orgs(&srv.store, u_mem1, {{organisation_id = "org-prof-1", name = "Org One", role = "member"}})
	_ = store_sync_external_orgs(&srv.store, u_mem2, {{organisation_id = "org-prof-1", name = "Org One", role = "member"}})
	_ = store_sync_external_orgs(&srv.store, u_out, {{organisation_id = "org-prof-2", name = "Org Two", role = "owner"}})

	ws_id := store_list_user_workspaces(&srv.store, u_owner.id)[0].id

	mint_tok :: proc(s: ^Store, uid, sid: string) -> string {
		code, _ := store_create_native_code(s, uid, sid, "awen://cb")
		tok, _, _, _ := store_exchange_native_code(s, code, "desktop", sid)
		return tok
	}
	tok_admin := mint_tok(&srv.store, u_admin.id, "sid-a")
	tok_mem1 := mint_tok(&srv.store, u_mem1.id, "sid-m1")
	tok_mem2 := mint_tok(&srv.store, u_mem2.id, "sid-m2")
	tok_out := mint_tok(&srv.store, u_out.id, "sid-out")

	// Member 1 spawns their own agent
	st, body, ok := test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		tok_mem1,
		`{"handle":"m1bot","display_name":"M1 Bot","instructions":"Initial role"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agt: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agt, allocator = context.temp_allocator) == nil)
	profile_path := fmt.tprintf("/v1/agents/%s/profile", agt.actor.id)

	// 1. Owner (member1) can GET and PATCH their agent's profile
	st, body, ok = test_http_call(port, "GET", profile_path, tok_mem1, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"instructions":"Initial role"`))

	st, body, ok = test_http_call(
		port,
		"PATCH",
		profile_path,
		tok_mem1,
		`{"instructions":"Owner updated instructions","model":"openai/gpt-4o","autonomy":"suggest"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	prof: protocol.Agent_Profile
	testing.expect(t, json.unmarshal(transmute([]byte)body, &prof, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, prof.instructions, "Owner updated instructions")
	testing.expect_value(t, prof.model, "openai/gpt-4o")
	testing.expect_value(t, prof.autonomy, "suggest")

	// 2. Non-owner, non-admin workspace member (member2) is REJECTED on PATCH (403)
	st, _, ok = test_http_call(port, "PATCH", profile_path, tok_mem2, `{"instructions":"Unauthorized edit"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Member2 CAN read profile for workspace transparency (200)
	st, body, ok = test_http_call(port, "GET", profile_path, tok_mem2, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, "Owner updated instructions"))

	// 3. Agent itself CANNOT PATCH its own profile (403), but CAN GET via id or /me/profile (200)
	st, _, ok = test_http_call(port, "PATCH", profile_path, agt.token, `{"allowed_tools":["post_message"]}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	st, body, ok = test_http_call(port, "GET", "/v1/agents/me/profile", agt.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, agt.actor.id))

	// 4. Workspace admin CAN edit another member's agent profile (200)
	st, body, ok = test_http_call(
		port,
		"PATCH",
		profile_path,
		tok_admin,
		`{"send_mode":"direct","daily_turn_budget":100}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	admin_prof: protocol.Agent_Profile
	testing.expect(t, json.unmarshal(transmute([]byte)body, &admin_prof, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, admin_prof.send_mode, "direct")
	testing.expect_value(t, admin_prof.instructions, "Owner updated instructions") // preserved!
	abudget, has_abudget := admin_prof.daily_turn_budget.?
	testing.expect(t, has_abudget)
	testing.expect_value(t, abudget, i32(100))

	// 5. Outsider (different workspace) must NEVER see or edit the profile
	st, _, ok = test_http_call(port, "GET", profile_path, tok_out, "")
	testing.expect(t, ok)
	testing.expect(t, st == 403 || st == 404, "outsider must not access another workspace's agent profile")

	st, _, ok = test_http_call(port, "PATCH", profile_path, tok_out, `{"enabled":false}`)
	testing.expect(t, ok)
	testing.expect(t, st == 403 || st == 404, "outsider must not edit another workspace's agent profile")

	// Also verify outsider using a plain workspace-scoped actor token (not device token) gets 404
	ws_out_boot, berr := store_bootstrap(&srv.store, "other-standalone", "Other", "otherhuman", "Other Human")
	testing.expect_value(t, berr, "")
	st, _, ok = test_http_call(port, "GET", profile_path, ws_out_boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)
	st, _, ok = test_http_call(port, "PATCH", profile_path, ws_out_boot.token, `{"enabled":false}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	// 6. Calling profile endpoint on a human actor returns 404
	st, _, ok = test_http_call(port, "GET", fmt.tprintf("/v1/agents/%s/profile", agt.actor.owner_actor_id), tok_admin, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	// 7. Verify agent.profile_updated events and audit logs were recorded
	Events_Resp :: struct {
		events: []protocol.Event `json:"events"`,
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/events?after_seq=0", ws_id), tok_admin, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	evts: Events_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &evts, allocator = context.temp_allocator) == nil)
	profile_evt_count := 0
	for e in evts.events {
		if e.type == "agent.profile_updated" {
			profile_evt_count += 1
		}
	}
	// 1 on create + 1 by owner + 1 by admin = 3
	testing.expect_value(t, profile_evt_count, 3)

	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/audit-logs?limit=50", ws_id), tok_admin, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"action":"agent.profile_updated"`))
}

@(test)
test_agent_profile_pause_resume_and_nullable_resets :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"pause-ws","workspace_name":"Pause WS","handle":"owner","display_name":"Owner"}`,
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
		`{"handle":"worker","model":"google/gemini-2.5-pro","daily_turn_budget":50,"allowed_tools":["read_messages","post_message"]}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agt: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agt, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, agt.profile.enabled, true)

	profile_path := fmt.tprintf("/v1/agents/%s/profile", agt.actor.id)

	// Pause agent without revoking
	st, body, ok = test_http_call(port, "PATCH", profile_path, boot.token, `{"enabled":false}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	paused: protocol.Agent_Profile
	testing.expect(t, json.unmarshal(transmute([]byte)body, &paused, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, paused.enabled, false)
	testing.expect_value(t, paused.model, "google/gemini-2.5-pro")

	// Agent identity is still active (paused != revoked)
	st, _, ok = test_http_call(port, "GET", "/v1/me", agt.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Resume agent
	st, body, ok = test_http_call(port, "PATCH", profile_path, boot.token, `{"enabled":true}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	resumed: protocol.Agent_Profile
	testing.expect(t, json.unmarshal(transmute([]byte)body, &resumed, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, resumed.enabled, true)

	// Clear nullable fields back to defaults
	st, body, ok = test_http_call(
		port,
		"PATCH",
		profile_path,
		boot.token,
		`{"model":null,"daily_turn_budget":null,"allowed_tools":null}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	cleared: protocol.Agent_Profile
	testing.expect(t, json.unmarshal(transmute([]byte)body, &cleared, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, cleared.model, "")
	_, has_b := cleared.daily_turn_budget.?
	testing.expect(t, !has_b, "daily_turn_budget should be nil after null reset")
	_, has_t := cleared.allowed_tools.?
	testing.expect(t, !has_t, "allowed_tools should be nil after null reset")
}

@(test)
test_agent_profile_helpers_and_default_allowed_tools :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: Store
	testing.expect_value(t, store_init(&s), "")
	defer store_destroy(&s)

	boot, berr := store_bootstrap(&s, "tools-ws", "Tools WS", "owner", "Owner")
	testing.expect_value(t, berr, "")

	// Helper returns false for human actor or unknown actor
	_, human_ok := agent_profile_get(&s, boot.actor.id)
	testing.expect(t, !human_ok, "agent_profile_get must return false for human actors")
	_, missing_ok := agent_profile_get(&s, "agt_does_not_exist")
	testing.expect(t, !missing_ok, "agent_profile_get must return false for unknown actors")

	// Spawn agent with default profile (allowed_tools = nil)
	agt, aerr := store_create_agent(&s, boot.actor, boot.workspace.id, "scout", "Scout")
	testing.expect_value(t, aerr, "")

	prof, pok := agent_profile_get(&s, agt.actor.id)
	testing.expect(t, pok, "agent_profile_get should succeed for agent")

	// Default safe set allows: read_messages, search, reply_in_thread, react, set_status, create_draft
	testing.expect(t, agent_tool_allowed(prof, "read_messages"))
	testing.expect(t, agent_tool_allowed(prof, "search"))
	testing.expect(t, agent_tool_allowed(prof, "reply_in_thread"))
	testing.expect(t, agent_tool_allowed(prof, "react"))
	testing.expect(t, agent_tool_allowed(prof, "set_status"))
	testing.expect(t, agent_tool_allowed(prof, "create_draft"))

	// Opt-in tools are denied by default
	testing.expect(t, !agent_tool_allowed(prof, "post_message"))
	testing.expect(t, !agent_tool_allowed(prof, "start_jam"))
	testing.expect(t, !agent_tool_allowed(prof, "create_automation"))
	testing.expect(t, !agent_tool_allowed(prof, "delete_message"))
	testing.expect(t, !agent_tool_allowed(prof, ""))

	eff := agent_profile_effective_allowed_tools(prof)
	testing.expect_value(t, len(eff), len(DEFAULT_AGENT_ALLOWED_TOOLS))

	// Explicit custom allowlist overrides defaults
	custom_tools := []string{"read_messages", "post_message", "start_jam"}
	updated, _, uerr := store_update_agent_profile(
		&s,
		boot.actor,
		agt.actor.id,
		Agent_Profile_Patch{has_allowed_tools = true, allowed_tools = custom_tools},
	)
	testing.expect_value(t, uerr, "")
	testing.expect(t, agent_tool_allowed(updated, "read_messages"))
	testing.expect(t, agent_tool_allowed(updated, "post_message"))
	testing.expect(t, agent_tool_allowed(updated, "start_jam"))
	testing.expect(t, !agent_tool_allowed(updated, "react"))
	testing.expect(t, !agent_tool_allowed(updated, "search"))

	// Explicit empty allowlist `[]` denies ALL tools (including safe defaults)
	empty_tools := []string{}
	locked_down, _, lerr := store_update_agent_profile(
		&s,
		boot.actor,
		agt.actor.id,
		Agent_Profile_Patch{has_allowed_tools = true, allowed_tools = empty_tools},
	)
	testing.expect_value(t, lerr, "")
	testing.expect(t, !agent_tool_allowed(locked_down, "read_messages"))
	testing.expect(t, !agent_tool_allowed(locked_down, "search"))
	testing.expect_value(t, len(agent_profile_effective_allowed_tools(locked_down)), 0)

	// Resetting allowed_tools to nil restores safe defaults
	restored, _, rerr := store_update_agent_profile(
		&s,
		boot.actor,
		agt.actor.id,
		Agent_Profile_Patch{has_allowed_tools = true, allowed_tools = nil},
	)
	testing.expect_value(t, rerr, "")
	testing.expect(t, agent_tool_allowed(restored, "read_messages"))
	testing.expect(t, agent_tool_allowed(restored, "create_draft"))
	testing.expect(t, !agent_tool_allowed(restored, "post_message"))
}

@(test)
test_agent_profile_postgres_persistence :: proc(t: ^testing.T) {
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

	boot: Bootstrap_Result
	agt_default: Agent_Result
	agt_custom: Agent_Result
	agt_empty_tools: Agent_Result

	// Phase 1: Create and update profiles on Server #1
	{
		srv1 := new(Server)
		defer free(srv1)
		testing.expect_value(t, server_init(srv1, Config{host = "127.0.0.1", port = 0, database_url = db_url}), "")
		server_start_async(srv1)
		defer server_stop(srv1)

		p := srv1.bound_port
		st, body, ok := test_http_call(p, "POST", "/v1/auth/bootstrap", "", `{"slug":"pg-prof","handle":"owner"}`)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
			boot.token,
			`{"handle":"pgdef"}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &agt_default, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
			boot.token,
			`{"handle":"pgcust","instructions":"PG Scout","model":"anthropic/claude-sonnet-4-6","autonomy":"act","send_mode":"direct","runtime":"external","enabled":false,"daily_turn_budget":42,"allowed_tools":["read_messages","post_message"]}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &agt_custom, allocator = context.temp_allocator) == nil)

		st, body, ok = test_http_call(
			p,
			"POST",
			fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
			boot.token,
			`{"handle":"pgempty","daily_turn_budget":0,"allowed_tools":[]}`,
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 201)
		testing.expect(t, json.unmarshal(transmute([]byte)body, &agt_empty_tools, allocator = context.temp_allocator) == nil)
	}

	// Phase 2: Hydrate fresh Server #2 from Postgres and verify all profile fields survived
	{
		srv2 := new(Server)
		defer free(srv2)
		testing.expect_value(t, server_init(srv2, Config{host = "127.0.0.1", port = 0, database_url = db_url}), "")
		server_start_async(srv2)
		defer server_stop(srv2)

		p1, ok1 := agent_profile_get(&srv2.store, agt_default.actor.id)
		testing.expect(t, ok1)
		testing.expect_value(t, p1.autonomy, "on_request")
		testing.expect_value(t, p1.send_mode, "draft")
		testing.expect_value(t, p1.runtime, "hosted")
		testing.expect_value(t, p1.enabled, true)
		_, has_b1 := p1.daily_turn_budget.?
		testing.expect(t, !has_b1)
		_, has_t1 := p1.allowed_tools.?
		testing.expect(t, !has_t1)
		testing.expect(t, agent_tool_allowed(p1, "read_messages"))
		testing.expect(t, !agent_tool_allowed(p1, "post_message"))

		p2, ok2 := agent_profile_get(&srv2.store, agt_custom.actor.id)
		testing.expect(t, ok2)
		testing.expect_value(t, p2.instructions, "PG Scout")
		testing.expect_value(t, p2.model, "anthropic/claude-sonnet-4-6")
		testing.expect_value(t, p2.autonomy, "act")
		testing.expect_value(t, p2.send_mode, "direct")
		testing.expect_value(t, p2.runtime, "external")
		testing.expect_value(t, p2.enabled, false)
		b2, has_b2 := p2.daily_turn_budget.?
		testing.expect(t, has_b2)
		testing.expect_value(t, b2, i32(42))
		testing.expect(t, agent_tool_allowed(p2, "post_message"))
		testing.expect(t, !agent_tool_allowed(p2, "react"))

		p3, ok3 := agent_profile_get(&srv2.store, agt_empty_tools.actor.id)
		testing.expect(t, ok3)
		b3, has_b3 := p3.daily_turn_budget.?
		testing.expect(t, has_b3)
		testing.expect_value(t, b3, i32(0))
		t3, has_t3 := p3.allowed_tools.?
		testing.expect(t, has_t3)
		testing.expect_value(t, len(t3), 0)
		testing.expect(t, !agent_tool_allowed(p3, "read_messages"))
	}
}
