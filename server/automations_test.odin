#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:time"
import "core:time/datetime"

import "awen:protocol"

@(private)
make_utc_unix :: proc(year: i64, month, day, hour, minute, second: int) -> i64 {
	dt, err := datetime.components_to_datetime(year, month, day, hour, minute, second)
	assert(err == .None)
	tm, ok := time.datetime_to_time(dt)
	assert(ok)
	return time.to_unix_seconds(tm)
}

@(test)
test_cron_parse_and_next_run :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Every minute: strictly after boundary and mid-minute
	base := make_utc_unix(2026, 6, 15, 10, 0, 0) // Monday 2026-06-15 10:00:00 UTC
	next, err := cron_next_run_str("* * * * *", "UTC", base)
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 6, 15, 10, 1, 0))

	next, err = cron_next_run_str("* * * * *", "UTC", base + 37)
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 6, 15, 10, 1, 0))

	// 2. Step expressions: */15 and 5/15
	next, err = cron_next_run_str("*/15 * * * *", "UTC", make_utc_unix(2026, 6, 15, 10, 14, 59))
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 6, 15, 10, 15, 0))

	next, err = cron_next_run_str("*/15 * * * *", "UTC", make_utc_unix(2026, 6, 15, 10, 15, 0))
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 6, 15, 10, 30, 0))

	next, err = cron_next_run_str("5/15 * * * *", "UTC", make_utc_unix(2026, 6, 15, 10, 6, 0))
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 6, 15, 10, 20, 0))

	// 3. Weekly Monday 09:00 ("0 9 * * 1" and "0 9 * * MON")
	// 2026-06-15 is Monday; after 10:00 UTC -> next Monday 2026-06-22 09:00 UTC
	next, err = cron_next_run_str("0 9 * * 1", "UTC", base)
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 6, 22, 9, 0, 0))

	next_mon, err_mon := cron_next_run_str("0 9 * * MON", "UTC", base)
	testing.expect_value(t, err_mon, "")
	testing.expect_value(t, next_mon, next)

	// 4. Ranges + lists + month/weekday names + Sunday as 7
	// Friday 2026-06-19 18:00 UTC -> next MON-FRI at 08:30 is Monday 2026-06-22 08:30 UTC
	fri_eve := make_utc_unix(2026, 6, 19, 18, 0, 0)
	next, err = cron_next_run_str("30 8,17 * * MON-FRI", "UTC", fri_eve)
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 6, 22, 8, 30, 0))

	// Sunday as 7: after Friday 2026-06-19 18:00 -> Sunday 2026-06-21 12:00 UTC
	next, err = cron_next_run_str("0 12 * * 7", "UTC", fri_eve)
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 6, 21, 12, 0, 0))

	// Month names: 1st of JAN or JUL
	next, err = cron_next_run_str("0 0 1 JAN,JUL *", "UTC", base)
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 7, 1, 0, 0, 0))

	// 5. Vixie DOM/DOW OR semantics when both are restricted
	// After 2026-06-15 10:00 (Monday the 15th): "0 0 17 * MON" matches Wednesday June 17 (dom=17) BEFORE Monday June 22 (dow=MON)
	next, err = cron_next_run_str("0 0 17 * MON", "UTC", base)
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 6, 17, 0, 0, 0))

	// 6. Leap year Feb 29
	next, err = cron_next_run_str("0 0 29 2 *", "UTC", make_utc_unix(2025, 3, 1, 0, 0, 0))
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2028, 2, 29, 0, 0, 0))

	// 7. Standard macros
	next, err = cron_next_run_str("@hourly", "UTC", make_utc_unix(2026, 6, 15, 10, 5, 0))
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 6, 15, 11, 0, 0))

	next, err = cron_next_run_str("@daily", "UTC", make_utc_unix(2026, 6, 15, 10, 5, 0))
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 6, 16, 0, 0, 0))

	next, err = cron_next_run_str("@monthly", "UTC", make_utc_unix(2026, 6, 15, 10, 5, 0))
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 7, 1, 0, 0, 0))

	// 8. Fixed UTC offsets (-06:00 and +05:30 and UTC+2)
	// 09:00 at -06:00 == 15:00 UTC
	next, err = cron_next_run_str("0 9 * * *", "-06:00", make_utc_unix(2026, 6, 15, 14, 0, 0))
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 6, 15, 15, 0, 0))

	// 09:00 at +05:30 == 03:30 UTC
	next, err = cron_next_run_str("0 9 * * *", "+05:30", make_utc_unix(2026, 6, 15, 3, 0, 0))
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 6, 15, 3, 30, 0))

	// 09:00 at UTC+2 == 07:00 UTC
	next, err = cron_next_run_str("0 9 * * *", "UTC+2", make_utc_unix(2026, 6, 15, 6, 0, 0))
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 6, 15, 7, 0, 0))

	// 9. IANA timezone with DST (America/Chicago: CST=-06:00 in Jan, CDT=-05:00 in Jul)
	// Winter: Monday 2026-01-05 09:00 America/Chicago == 15:00 UTC
	next, err = cron_next_run_str("0 9 * * 1", "America/Chicago", make_utc_unix(2026, 1, 5, 14, 0, 0))
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 1, 5, 15, 0, 0))

	// Summer: Monday 2026-07-06 09:00 America/Chicago == 14:00 UTC
	next, err = cron_next_run_str("0 9 * * 1", "America/Chicago", make_utc_unix(2026, 7, 6, 13, 0, 0))
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 7, 6, 14, 0, 0))

	// DST spring-forward gap: 2026-03-08 02:30 does not exist in America/Chicago;
	// daily "30 2 * * *" after 2026-03-08 01:00 CST (07:00 UTC) must skip March 8 and land on 2026-03-09 02:30 CDT (07:30 UTC).
	next, err = cron_next_run_str("30 2 * * *", "America/Chicago", make_utc_unix(2026, 3, 8, 7, 0, 0))
	testing.expect_value(t, err, "")
	testing.expect_value(t, next, make_utc_unix(2026, 3, 9, 7, 30, 0))

	// 10. Invalid cron expressions rejected
	bad_exprs := []string{
		"",
		"* * * *",
		"* * * * * *",
		"60 * * * *",
		"* 24 * * *",
		"* * 0 * *",
		"* * 32 * *",
		"* * * 13 *",
		"* * * * 8",
		"*/0 * * * *",
		"10-5 * * * *",
		"1,,2 * * * *",
		"abc * * * *",
	}
	for expr in bad_exprs {
		_, perr := cron_parse(expr)
		testing.expectf(t, perr != "", "expected cron_parse(%q) to fail", expr)
	}

	// Impossible calendar date (Feb 31) rejected by cron_next_run
	_, imp_err := cron_next_run_str("0 0 31 2 *", "UTC", base)
	testing.expect(t, imp_err != "", "Feb 31 should have no upcoming run time")

	// 11. Invalid / unsafe timezones rejected
	bad_tzs := []string{
		"../etc/passwd",
		"/etc/passwd",
		"local",
		"Mars/Olympus",
		"+15:00",
		"-14:30",
		"+05:60",
	}
	for bad_tz in bad_tzs {
		_, terr := cron_validate_timezone(bad_tz)
		testing.expectf(t, terr != "", "expected cron_validate_timezone(%q) to fail", bad_tz)
	}
}

@(test)
test_automation_crud_and_permissions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(
		srv,
		Config{
			host               = "127.0.0.1",
			port               = 0,
			livekit_url        = "ws://localhost:7880",
			livekit_api_key    = "awen_test_key",
			livekit_api_secret = "awen_test_secret_32_bytes_minimum!!",
		},
	)
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	// Provision managed workspace with admin (alice), agent owner member (bob), and unrelated member (carol).
	u_admin, _ := store_upsert_user(&srv.store, "https://accounts.example.test", "sub-a", "alice@example.test", "Alice Admin", "{}")
	u_bob, _ := store_upsert_user(&srv.store, "https://accounts.example.test", "sub-b", "bob@example.test", "Bob Owner", "{}")
	u_carol, _ := store_upsert_user(&srv.store, "https://accounts.example.test", "sub-c", "carol@example.test", "Carol Member", "{}")

	_ = store_sync_external_orgs(&srv.store, u_admin, {{organisation_id = "org-auto-1", name = "Auto Org", role = "admin"}})
	_ = store_sync_external_orgs(&srv.store, u_bob, {{organisation_id = "org-auto-1", name = "Auto Org", role = "member"}})
	_ = store_sync_external_orgs(&srv.store, u_carol, {{organisation_id = "org-auto-1", name = "Auto Org", role = "member"}})

	ws_list := store_list_user_workspaces(&srv.store, u_admin.id)
	testing.expect_value(t, len(ws_list), 1)
	ws_id := ws_list[0].id

	code_a, _ := store_create_native_code(&srv.store, u_admin.id, "sid-a", "awen://cb")
	tok_admin, _, _, _ := store_exchange_native_code(&srv.store, code_a, "desktop", "admin")

	code_b, _ := store_create_native_code(&srv.store, u_bob.id, "sid-b", "awen://cb")
	tok_bob, _, _, _ := store_exchange_native_code(&srv.store, code_b, "desktop", "bob")

	code_c, _ := store_create_native_code(&srv.store, u_carol.id, "sid-c", "awen://cb")
	tok_carol, _, _, _ := store_exchange_native_code(&srv.store, code_c, "desktop", "carol")

	// Find #general and create a second channel #leads
	Channels_Resp :: struct {
		channels: []protocol.Channel `json:"channels"`,
	}
	st, body, ok := test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/channels", ws_id), tok_admin, "")
	testing.expect(t, ok && st == 200)
	ch_resp: Channels_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ch_resp, allocator = context.temp_allocator) == nil)
	gen_id := ch_resp.channels[0].id

	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/channels", ws_id), tok_bob, `{"name":"leads","kind":"public"}`)
	testing.expect(t, ok && st == 201)
	leads_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &leads_ch, allocator = context.temp_allocator) == nil)

	// Bob spawns an agent
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		tok_bob,
		`{"handle":"weekly-bot","display_name":"Weekly Bot"}`,
	)
	testing.expect(t, ok && st == 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	create_payload := fmt.tprintf(
		`{{"agent_actor_id":"%s","schedule":"0 9 * * 1","timezone":"America/Chicago","channel_id":"%s","prompt":"Summarize last week in #eng and post to #leads."}}`,
		agent.actor.id,
		leads_ch.id,
	)

	// 1. Fails when agent is NOT yet an explicit member of target channel (even though channel is public!)
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/automations", ws_id), tok_bob, create_payload)
	testing.expect(t, ok)
	testing.expectf(t, st == 400, "expected 400 when agent not channel member, got %d: %s", st, body)
	testing.expect(t, strings.contains(body, "member"))

	// Add agent as explicit member of #leads
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", leads_ch.id),
		tok_bob,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, agent.actor.id),
	)
	testing.expect(t, ok && st == 200)

	// 2. Non-owner, non-admin (carol) and the agent itself are forbidden from creating
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/automations", ws_id), tok_carol, create_payload)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/automations", ws_id), agent.token, create_payload)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 3. Invalid schedule or timezone rejected with 400
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/automations", ws_id),
		tok_bob,
		fmt.tprintf(`{{"agent_actor_id":"%s","schedule":"bad cron","channel_id":"%s","prompt":"hi"}}`, agent.actor.id, leads_ch.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/automations", ws_id),
		tok_bob,
		fmt.tprintf(`{{"agent_actor_id":"%s","schedule":"0 9 * * 1","timezone":"Mars/Phobos","channel_id":"%s","prompt":"hi"}}`, agent.actor.id, leads_ch.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 4. Owner (bob) creates automation -> 201
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/workspaces/%s/automations", ws_id), tok_bob, create_payload)
	testing.expect(t, ok)
	testing.expectf(t, st == 201, "expected 201, got %d: %s", st, body)

	auto: protocol.Agent_Automation
	testing.expect(t, json.unmarshal(transmute([]byte)body, &auto, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, auto.agent_actor_id, agent.actor.id)
	testing.expect_value(t, auto.channel_id, leads_ch.id)
	testing.expect_value(t, auto.schedule, "0 9 * * 1")
	testing.expect_value(t, auto.timezone, "America/Chicago")
	testing.expect_value(t, auto.enabled, true)
	testing.expect(t, auto.next_run_at > protocol.now_unix())

	// 5. Read / List permissions
	List_Resp :: struct {
		automations: []protocol.Agent_Automation `json:"automations"`,
	}

	// Carol cannot GET single, list by bob's agent_actor_id, PATCH, RUN, or DELETE
	st, _, ok = test_http_call(port, "GET", fmt.tprintf("/v1/automations/%s", auto.id), tok_carol, "")
	testing.expect(t, ok && st == 403)

	st, _, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/automations?agent_actor_id=%s", ws_id, agent.actor.id), tok_carol, "")
	testing.expect(t, ok && st == 403)

	// Carol's unfiltered list sees 0 automations (she owns no agents)
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/automations", ws_id), tok_carol, "")
	testing.expect(t, ok && st == 200)
	carol_list: List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &carol_list, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(carol_list.automations), 0)

	st, _, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/automations/%s", auto.id), tok_carol, `{"prompt":"Hijacked"}`)
	testing.expect(t, ok && st == 403)

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/automations/%s/run", auto.id), tok_carol, "")
	testing.expect(t, ok && st == 403)

	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/automations/%s", auto.id), tok_carol, "")
	testing.expect(t, ok && st == 403)

	// Agent itself cannot GET/PATCH/DELETE/RUN
	st, _, ok = test_http_call(port, "GET", fmt.tprintf("/v1/automations/%s", auto.id), agent.token, "")
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/automations/%s", auto.id), agent.token, `{"enabled":false}`)
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/automations/%s/run", auto.id), agent.token, "")
	testing.expect(t, ok && st == 403)
	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/automations/%s", auto.id), agent.token, "")
	testing.expect(t, ok && st == 403)

	// 6. Owner (bob) cannot move automation to #general where agent is NOT a member
	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/automations/%s", auto.id),
		tok_bob,
		fmt.tprintf(`{{"channel_id":"%s"}}`, gen_id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 6b. Confused-deputy protection: Carol creates private channel #carol-secret and invites Bob's agent,
	// without adding Bob. Bob (agent owner) must NOT be able to create or retarget an automation into #carol-secret!
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", ws_id),
		tok_carol,
		`{"name":"carol-secret","kind":"private"}`,
	)
	testing.expect(t, ok && st == 201)
	carol_priv: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &carol_priv, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", carol_priv.id),
		tok_carol,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, agent.actor.id),
	)
	testing.expect(t, ok && st == 200)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/automations", ws_id),
		tok_bob,
		fmt.tprintf(
			`{{"agent_actor_id":"%s","schedule":"0 9 * * 1","timezone":"UTC","channel_id":"%s","prompt":"Leak private messages"}}`,
			agent.actor.id,
			carol_priv.id,
		),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	st, _, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/automations/%s", auto.id),
		tok_bob,
		fmt.tprintf(`{{"channel_id":"%s"}}`, carol_priv.id),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	// 7. Workspace admin (alice) CAN list, get, update, and delete bob's agent's automation
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/automations", ws_id), tok_admin, "")
	testing.expect(t, ok && st == 200)
	admin_list: List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &admin_list, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(admin_list.automations), 1)
	testing.expect_value(t, admin_list.automations[0].id, auto.id)

	st, body, ok = test_http_call(
		port,
		"PATCH",
		fmt.tprintf("/v1/automations/%s", auto.id),
		tok_admin,
		`{"schedule":"30 10 * * MON-FRI","timezone":"UTC","prompt":"Daily weekday update"}`,
	)
	testing.expect(t, ok && st == 200)
	updated: protocol.Agent_Automation
	testing.expect(t, json.unmarshal(transmute([]byte)body, &updated, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, updated.schedule, "30 10 * * MON-FRI")
	testing.expect_value(t, updated.timezone, "UTC")
	testing.expect_value(t, updated.prompt, "Daily weekday update")

	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/automations/%s", auto.id), tok_admin, "")
	testing.expect(t, ok && st == 200)

	// Deleted automation is now 404
	st, _, ok = test_http_call(port, "GET", fmt.tprintf("/v1/automations/%s", auto.id), tok_bob, "")
	testing.expect(t, ok && st == 404)
}

@(test)
test_automation_scheduler_tick_and_run_now :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(
		srv,
		Config{
			host               = "127.0.0.1",
			port               = 0,
			livekit_url        = "ws://localhost:7880",
			livekit_api_key    = "awen_test_key",
			livekit_api_secret = "awen_test_secret_32_bytes_minimum!!",
		},
	)
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	// 1. Bootstrap workspace, spawn agent, and add agent to #general
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"auto-tick","workspace_name":"Auto Tick","handle":"ryan","display_name":"Ryan"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"digest-bot","display_name":"Digest Bot"}`,
	)
	testing.expect(t, ok && st == 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, agent.actor.id),
	)
	testing.expect(t, ok && st == 200)

	// 2. Create one enabled automation (every 5 minutes) and one disabled automation (every minute)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/automations", boot.workspace.id),
		boot.token,
		fmt.tprintf(
			`{{"agent_actor_id":"%s","schedule":"*/5 * * * *","timezone":"UTC","channel_id":"%s","prompt":"Post status digest","enabled":true}}`,
			agent.actor.id,
			boot.channel.id,
		),
	)
	testing.expect(t, ok && st == 201)
	auto_en: protocol.Agent_Automation
	testing.expect(t, json.unmarshal(transmute([]byte)body, &auto_en, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, auto_en.enabled, true)
	testing.expect(t, auto_en.next_run_at > 0)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/automations", boot.workspace.id),
		boot.token,
		fmt.tprintf(
			`{{"agent_actor_id":"%s","schedule":"* * * * *","timezone":"UTC","channel_id":"%s","prompt":"Should never fire while disabled","enabled":false}}`,
			agent.actor.id,
			boot.channel.id,
		),
	)
	testing.expect(t, ok && st == 201)
	auto_dis: protocol.Agent_Automation
	testing.expect(t, json.unmarshal(transmute([]byte)body, &auto_dis, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, auto_dis.enabled, false)
	testing.expect_value(t, auto_dis.next_run_at, i64(0))

	// 3. Connect agent over WebSocket to observe live `agent.automation_due` frames
	ws_sock := schedule_dial_ws(t, port, agent.token)
	defer net.close(ws_sock)

	// 4. Before next_run_at, scheduler tick emits nothing
	due_ts := auto_en.next_run_at
	fired := server_deliver_due_automations(srv, due_ts - 1)
	testing.expect_value(t, fired, 0)

	// 5. At next_run_at, enabled automation fires once, advances next_run_at by 5m, and disabled does NOT fire
	fired = server_deliver_due_automations(srv, due_ts)
	testing.expect_value(t, fired, 1)

	Ws_Evt_Env :: struct {
		op:    string         `json:"op"`,
		event: protocol.Event `json:"event"`,
	}
	f, fok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, fok)
	env: Ws_Evt_Env
	testing.expect(t, json.unmarshal(f.payload, &env, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, env.op, "event")
	testing.expect_value(t, env.event.type, "agent.automation_due")
	testing.expect_value(t, env.event.actor_id, agent.actor.id)
	testing.expect_value(t, env.event.channel_id, boot.channel.id)

	due_payload: protocol.Agent_Automation_Due
	testing.expect(t, json.unmarshal(transmute([]byte)env.event.payload_json, &due_payload, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, due_payload.automation_id, auto_en.id)
	testing.expect_value(t, due_payload.agent_actor_id, agent.actor.id)
	testing.expect_value(t, due_payload.prompt, "Post status digest")
	testing.expect_value(t, due_payload.triggered_at, due_ts)
	testing.expect_value(t, due_payload.manual, false)

	// Durable trigger notification (`agent.trigger` with kind="automation_run") follows on the agent's WS.
	f_trig, f_trig_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, f_trig_ok)
	env_trig: Ws_Evt_Env
	testing.expect(t, json.unmarshal(f_trig.payload, &env_trig, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, env_trig.event.type, "agent.trigger")
	auto_trig: protocol.Agent_Trigger
	testing.expect(t, json.unmarshal(transmute([]byte)env_trig.event.payload_json, &auto_trig, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, auto_trig.kind, "automation_run")
	testing.expect_value(t, auto_trig.automation_id, auto_en.id)
	testing.expect_value(t, auto_trig.prompt, "Post status digest")

	// Verify stored state updated and next_run_at advanced by 5 minutes
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/automations/%s", auto_en.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	refetched: protocol.Agent_Automation
	testing.expect(t, json.unmarshal(transmute([]byte)body, &refetched, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, refetched.last_run_at, due_ts)
	testing.expect_value(t, refetched.last_result, "dispatched")
	testing.expect_value(t, refetched.next_run_at, due_ts + 300)

	// Verify disabled automation did NOT run
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/automations/%s", auto_dis.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	refetched_dis: protocol.Agent_Automation
	testing.expect(t, json.unmarshal(transmute([]byte)body, &refetched_dis, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, refetched_dis.last_run_at, i64(0))
	testing.expect_value(t, refetched_dis.last_result, "")

	// Re-running tick at the same timestamp is idempotent (0 fired)
	fired2 := server_deliver_due_automations(srv, due_ts)
	testing.expect_value(t, fired2, 0)

	// Verify event is visible to the target agent in /events, and NOT leaked to other actors (Ryan)
	Evt_List_Resp :: struct {
		events: []protocol.Event `json:"events"`,
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/events", boot.workspace.id), agent.token, "")
	testing.expect(t, ok && st == 200)
	agent_evts: Evt_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent_evts, allocator = context.temp_allocator) == nil)
	saw_agent_due := false
	for e in agent_evts.events {
		if e.type == "agent.automation_due" && e.actor_id == agent.actor.id {
			saw_agent_due = true
		}
	}
	testing.expect(t, saw_agent_due, "agent should see its own agent.automation_due event")

	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/events", boot.workspace.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	owner_evts: Evt_List_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &owner_evts, allocator = context.temp_allocator) == nil)
	for e in owner_evts.events {
		testing.expect(t, e.type != "agent.automation_due", "agent.automation_due must not leak to other actors")
	}

	// 6. Test POST /v1/automations/:id/run ("run now")
	Run_Resp :: struct {
		automation: protocol.Agent_Automation `json:"automation"`,
		event:      protocol.Event            `json:"event"`,
	}
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/automations/%s/run", auto_en.id), boot.token, "")
	testing.expect(t, ok && st == 200)
	run_resp: Run_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &run_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, run_resp.event.type, "agent.automation_due")
	testing.expect_value(t, run_resp.automation.next_run_at, due_ts + 300) // schedule preserved!
	testing.expect_value(t, run_resp.automation.last_result, "dispatched")

	f_manual, fm_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, fm_ok)
	env_m: Ws_Evt_Env
	testing.expect(t, json.unmarshal(f_manual.payload, &env_m, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, env_m.event.type, "agent.automation_due")
	man_payload: protocol.Agent_Automation_Due
	testing.expect(t, json.unmarshal(transmute([]byte)env_m.event.payload_json, &man_payload, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, man_payload.manual, true)

	f_manual_trig, fmt_ok := protocol.read_ws_frame(ws_sock, context.temp_allocator)
	testing.expect(t, fmt_ok)
	env_mt: Ws_Evt_Env
	testing.expect(t, json.unmarshal(f_manual_trig.payload, &env_mt, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, env_mt.event.type, "agent.trigger")

	// 7. Disabling via PATCH clears next_run_at and prevents firing; re-enabling schedules again
	st, body, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/automations/%s", auto_en.id), boot.token, `{"enabled":false}`)
	testing.expect(t, ok && st == 200)
	disabled_now: protocol.Agent_Automation
	testing.expect(t, json.unmarshal(transmute([]byte)body, &disabled_now, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, disabled_now.enabled, false)
	testing.expect_value(t, disabled_now.next_run_at, i64(0))
	testing.expect_value(t, server_deliver_due_automations(srv, due_ts + 3600), 0)

	st, body, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/automations/%s", auto_en.id), boot.token, `{"enabled":true}`)
	testing.expect(t, ok && st == 200)
	reenabled: protocol.Agent_Automation
	testing.expect(t, json.unmarshal(transmute([]byte)body, &reenabled, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, reenabled.enabled, true)
	testing.expect(t, reenabled.next_run_at > 0)

	// 8. Revoking the agent stops its automations from firing (and blocks run-now)
	st, _, ok = test_http_call(
		port,
		"DELETE",
		fmt.tprintf("/v1/workspaces/%s/actors/%s", boot.workspace.id, agent.actor.id),
		boot.token,
		"",
	)
	testing.expect(t, ok && st == 200)

	testing.expect_value(t, server_deliver_due_automations(srv, reenabled.next_run_at + 60), 0)

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/automations/%s/run", auto_en.id), boot.token, "")
	testing.expect(t, ok && st == 400)
}
