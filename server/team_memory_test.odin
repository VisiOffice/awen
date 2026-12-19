#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

import "awen:protocol"

@(test)
test_agent_profile_memory_pages_and_glossary_defaults :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0}), "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	boot, berr := store_bootstrap(&srv.store, "mem-ws", "Memory WS", "alice", "Alice")
	testing.expect_value(t, berr, "")

	// Spawn agent with index_page_ids, playbook_page_ids, and daily_log_enabled.
	st, body, ok := test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"scout","display_name":"Scout","index_page_ids":["doc_idx_1","doc_idx_2","doc_idx_1"],"playbook_page_ids":["doc_pb_1"],"daily_log_enabled":true}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	res: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &res, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(res.profile.index_page_ids), 2)
	testing.expect_value(t, res.profile.index_page_ids[0], "doc_idx_1")
	testing.expect_value(t, res.profile.index_page_ids[1], "doc_idx_2")
	testing.expect_value(t, len(res.profile.playbook_page_ids), 1)
	testing.expect_value(t, res.profile.playbook_page_ids[0], "doc_pb_1")
	testing.expect(t, res.profile.daily_log_enabled, "daily_log_enabled persisted")

	// Default allowed tools include search_glossary (safe default) and exclude mutating glossary tools.
	testing.expect(t, agent_tool_allowed(res.profile, "search_glossary"))
	testing.expect(t, !agent_tool_allowed(res.profile, "save_glossary_term"))
	testing.expect(t, !agent_tool_allowed(res.profile, "delete_glossary_term"))
	testing.expect(t, agent_profile_allows_write_scope(res.profile, "wiki:read"))
	testing.expect(t, !agent_profile_allows_write_scope(res.profile, "wiki:write"))

	// Reject path-traversal page IDs.
	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", res.actor.id),
		boot.token,
		`{"index_page_ids":["../secret"]}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// Allow updating memory pages & clearing daily_log_enabled.
	st, body, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/agents/%s/profile", res.actor.id),
		boot.token,
		`{"index_page_ids":["doc_map"],"playbook_page_ids":[],"daily_log_enabled":false,"allowed_tools":["search_glossary","save_glossary_term"]}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	patched: protocol.Agent_Profile
	testing.expect(t, json.unmarshal(transmute([]byte)body, &patched, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(patched.index_page_ids), 1)
	testing.expect_value(t, patched.index_page_ids[0], "doc_map")
	testing.expect_value(t, len(patched.playbook_page_ids), 0)
	testing.expect(t, !patched.daily_log_enabled)
	testing.expect(t, agent_profile_allows_write_scope(patched, "wiki:write"))

	// Write page search gracefully reports configured=false when AWEN_WRITE_URL is unset.
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/agents/%s/write-pages/search?q=handbook", res.actor.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"configured":false`))
}

@(test)
test_nightly_summary_config_public_only_activity_and_runs :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)
	testing.expect_value(t, server_init(srv, Config{host = "127.0.0.1", port = 0, runtime_secret = "rt_mem_secret"}), "")
	server_start_async(srv)
	defer server_stop(srv)
	port := srv.bound_port

	boot, berr := store_bootstrap(&srv.store, "ns-ws", "Nightly WS", "alice", "Alice")
	testing.expect_value(t, berr, "")
	ws_id := boot.workspace.id
	gen_ch := boot.channel

	// Create a second public channel, a private channel, an archived public channel, and a DM.
	pub2, _, e1 := store_create_channel(&srv.store, boot.actor, ws_id, "public", "engineering", "Eng")
	testing.expect_value(t, e1, "")
	priv, _, e2 := store_create_channel(&srv.store, boot.actor, ws_id, "private", "secret-ops", "Secret")
	testing.expect_value(t, e2, "")
	arch, _, e3 := store_create_channel(&srv.store, boot.actor, ws_id, "public", "old-proj", "Old")
	testing.expect_value(t, e3, "")

	// Spawn hosted agent and add to ALL channels (including private & archived) + DM.
	ag, _, e4 := store_create_agent_with_profile(&srv.store, boot.actor, ws_id, "scribe", "Scribe")
	testing.expect_value(t, e4, "")
	for cid in ([]string{gen_ch.id, pub2.id, priv.id, arch.id}) {
		_, merr := store_add_member(&srv.store, boot.actor, cid, ag.actor.id, "member")
		testing.expect_value(t, merr, "")
	}
	dm_ch, _, _, e5 := store_create_or_get_dm(&srv.store, boot.actor, ws_id, {ag.actor.id})
	testing.expect_value(t, e5, "")

	// Archive `arch` channel via HTTP route.
	st, _, ok := test_http_call(port, "PATCH", fmt.tprintf("/v1/channels/%s", arch.id), boot.token, `{"archived":true}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Post messages in every channel.
	_, _, _, _ = store_post_message(&srv.store, boot.actor, gen_ch.id, "Public general note", "", "")
	_, _, _, _ = store_post_message(&srv.store, boot.actor, pub2.id, "Working on billing v2", "", "")
	_, _, _, _ = store_post_message(&srv.store, boot.actor, priv.id, "PRIVATE SECRET SALARY DATA", "", "")
	_, _, _, _ = store_post_message(&srv.store, boot.actor, dm_ch.id, "DM PERSONAL SECRET", "", "")

	// Configure workspace nightly summary via admin PATCH.
	var_body := ""
	st, var_body, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/workspaces/%s/nightly-summary", ws_id),
		boot.token,
		fmt.tprintf(`{{"enabled":true,"agent_actor_id":"%s","cron_expr":"0 2 * * *","timezone":"UTC","max_tokens_per_run":25000,"max_tokens_per_channel":6000}}`, ag.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	cfg: protocol.Nightly_Summary_Config
	testing.expect(t, json.unmarshal(transmute([]byte)var_body, &cfg, allocator = context.temp_allocator) == nil)
	testing.expect(t, cfg.enabled)
	testing.expect_value(t, cfg.agent_actor_id, ag.actor.id)
	testing.expect(t, cfg.automation_id != "", "linked Agent_Automation created")
	testing.expect_value(t, cfg.max_tokens_per_run, i32(25000))

	// Runtime public-activity endpoint MUST strictly exclude private, archived, and DM channels.
	st, var_body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/runtime/workspaces/%s/public-activity?since=0&agent_id=%s", ws_id, ag.actor.id),
		"rt_mem_secret",
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(var_body, "Public general note"), "includes public #general")
	testing.expect(t, strings.contains(var_body, "Working on billing v2"), "includes public #engineering")
	testing.expect(t, !strings.contains(var_body, "PRIVATE SECRET"), "never exposes private channels")
	testing.expect(t, !strings.contains(var_body, "DM PERSONAL"), "never exposes DMs")
	testing.expect(t, !strings.contains(var_body, "old-proj"), "never exposes archived channels")

	// Admin Run Now dispatches an automation_run trigger for the agent.
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/nightly-summary/run-now", ws_id),
		boot.token,
		"{}",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 202)

	// Runtime records a run + updates it with Write changes; config cutoff advances.
	st, var_body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/runtime/workspaces/%s/nightly-summary/runs", ws_id),
		"rt_mem_secret",
		fmt.tprintf(`{{"agent_actor_id":"%s","trigger_id":"trg_1","cutoff_from":0,"cutoff_to":123456}}`, ag.actor.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	run_created: protocol.Nightly_Summary_Run
	testing.expect(t, json.unmarshal(transmute([]byte)var_body, &run_created, allocator = context.temp_allocator) == nil)
	testing.expect(t, run_created.id != "")

	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/runtime/workspaces/%s/nightly-summary/runs/%s", ws_id, run_created.id),
		"rt_mem_secret",
		`{"status":"completed","cutoff_to":123456,"channels_scanned":2,"channels_skipped":0,"tokens_used":950,"changes":[{"document_id":"doc_1","title":"Daily · 2026-12-19","url":"https://app.visiwrite.app/docs/doc_1","kind":"channel_note","status":"updated"}],"errors":[]}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Admin GET returns updated cutoff + run history with Write links.
	st, var_body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/nightly-summary", ws_id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(var_body, `"last_message_cutoff_at":123456`))
	testing.expect(t, strings.contains(var_body, "https://app.visiwrite.app/docs/doc_1"))
}
