#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

import "awen:protocol"

// A paused agent (profile.enabled == false) can't report a working status, can't have
// its automations run, and is listed as paused in workspace presence. Resuming restores it.
@(test)
test_paused_agent_is_blocked_across_features :: proc(t: ^testing.T) {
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
		`{"slug":"paused-co","workspace_name":"Paused Co","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok && st == 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"scout","display_name":"Scout"}`,
	)
	testing.expect(t, ok && st == 201)
	scout: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &scout, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/members", boot.channel.id),
		boot.token,
		fmt.tprintf(`{{"actor_id":"%s","role":"member"}}`, scout.actor.id),
	)
	testing.expect(t, ok && st == 200)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/automations", boot.workspace.id),
		boot.token,
		fmt.tprintf(
			`{{"agent_actor_id":"%s","schedule":"0 9 * * 1","channel_id":"%s","prompt":"Weekly summary"}}`,
			scout.actor.id,
			boot.channel.id,
		),
	)
	testing.expectf(t, ok && st == 201, "create automation: %d %s", st, body)
	auto: protocol.Agent_Automation
	testing.expect(t, json.unmarshal(transmute([]byte)body, &auto, allocator = context.temp_allocator) == nil)

	status_body := fmt.tprintf(`{{"channel_id":"%s","state":"thinking"}}`, boot.channel.id)
	idle_body := fmt.tprintf(`{{"channel_id":"%s","state":"idle"}}`, boot.channel.id)
	profile_path := fmt.tprintf("/v1/agents/%s/profile", scout.actor.id)
	presence_path := fmt.tprintf("/v1/workspaces/%s/presence", boot.workspace.id)
	run_path := fmt.tprintf("/v1/automations/%s/run", auto.id)

	// Active: everything works and Scout isn't listed as paused.
	st, _, ok = test_http_call(port, "POST", "/v1/agents/me/status", scout.token, status_body)
	testing.expect_value(t, st, 200)
	st, body, ok = test_http_call(port, "GET", presence_path, boot.token, "")
	testing.expect(t, ok && st == 200)
	testing.expect(t, !strings.contains(body, scout.actor.id), "active agent must not be listed as paused")

	// Pause Scout.
	st, body, ok = test_http_call(port, "PATCH", profile_path, boot.token, `{"enabled":false}`)
	testing.expectf(t, ok && st == 200, "pause: %d %s", st, body)

	st, body, ok = test_http_call(port, "POST", "/v1/agents/me/status", scout.token, status_body)
	testing.expectf(t, st == 409, "paused agent status should be 409, got %d %s", st, body)
	testing.expect(t, strings.contains(body, "paused"))

	st, _, ok = test_http_call(port, "POST", "/v1/agents/me/status", scout.token, idle_body)
	testing.expect_value(t, st, 200)

	st, body, ok = test_http_call(port, "GET", presence_path, boot.token, "")
	testing.expect(t, ok && st == 200)
	testing.expect(t, strings.contains(body, `"paused_agent_ids":["`), "presence should list paused agents")
	testing.expect(t, strings.contains(body, scout.actor.id), "paused agent should be listed")

	st, body, ok = test_http_call(port, "POST", run_path, boot.token, "")
	testing.expectf(t, st == 400 && strings.contains(body, "paused"), "run while paused: %d %s", st, body)

	// Resume Scout.
	st, _, ok = test_http_call(port, "PATCH", profile_path, boot.token, `{"enabled":true}`)
	testing.expect_value(t, st, 200)

	st, _, ok = test_http_call(port, "POST", "/v1/agents/me/status", scout.token, status_body)
	testing.expect_value(t, st, 200)
	st, body, ok = test_http_call(port, "POST", run_path, boot.token, "")
	testing.expectf(t, st == 200, "run after resume: %d %s", st, body)
}
