#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

import "awen:protocol"

@(test)
test_admin_moderation_unarchive_rename_agent_revoke_and_audit_logs :: proc(t: ^testing.T) {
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
	testing.expect(t, port > 0)

	// 1. Bootstrap standalone workspace + owner
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"gov-acme","workspace_name":"Gov Acme","handle":"owner","display_name":"Owner"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)
	ws_id := boot.workspace.id

	// 2. Spawn AI agent -> records agent.created audit log
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", ws_id),
		boot.token,
		`{"handle":"helperbot","display_name":"Helper Bot"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, agent.actor.kind, "agent")

	// Agent cannot access admin endpoints (audit-logs or workspace rename)
	st, _, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/audit-logs", ws_id), agent.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	st, _, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/workspaces/%s", ws_id), agent.token, `{"name":"Hijacked"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 3. Owner posts a message; agent cannot delete owner's message (403)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"Pinned policy announcement"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	owner_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &owner_msg, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/messages/%s", owner_msg.id), agent.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 4. Agent posts a message; owner moderates & deletes it -> records message.moderated_delete
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		agent.token,
		`{"body":"Accidental noisy spam message"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agent_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent_msg, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/messages/%s", agent_msg.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Verify agent message is gone from channel listing
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, !strings.contains(body, "Accidental noisy spam message"))
	testing.expect(t, strings.contains(body, "Pinned policy announcement"))

	// 5. Create channel -> archive -> list with/without include_archived -> unarchive
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", ws_id),
		boot.token,
		`{"name":"incidents","kind":"public","topic":"Ops incidents"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	ops_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ops_ch, allocator = context.temp_allocator) == nil)

	// Archive channel
	st, body, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/channels/%s", ops_ch.id), boot.token, `{"archived":true}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	archived_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &archived_ch, allocator = context.temp_allocator) == nil)
	testing.expect(t, archived_ch.archived_at > 0, "archived_at should be set")

	// Default list omits archived channel
	Channels_Resp :: struct {
		channels: []protocol.Channel `json:"channels"`,
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/channels", ws_id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	ch_resp: Channels_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ch_resp, allocator = context.temp_allocator) == nil)
	found_in_default := false
	for c in ch_resp.channels {
		if c.id == ops_ch.id {
			found_in_default = true
		}
	}
	testing.expect(t, !found_in_default, "default channel list should exclude archived channels")

	// include_archived=true returns archived channel
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/channels?include_archived=true", ws_id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	ch_all_resp: Channels_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ch_all_resp, allocator = context.temp_allocator) == nil)
	found_in_all := false
	for c in ch_all_resp.channels {
		if c.id == ops_ch.id && c.archived_at > 0 {
			found_in_all = true
		}
	}
	testing.expect(t, found_in_all, "include_archived=true must include archived channels")

	// Unarchive channel
	st, body, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/channels/%s", ops_ch.id), boot.token, `{"archived":false}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	unarchived_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &unarchived_ch, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, unarchived_ch.archived_at, i64(0))

	// Channel appears in default list again
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/channels", ws_id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	ch_after_resp: Channels_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ch_after_resp, allocator = context.temp_allocator) == nil)
	found_after := false
	for c in ch_after_resp.channels {
		if c.id == ops_ch.id && c.archived_at == 0 {
			found_after = true
		}
	}
	testing.expect(t, found_after, "unarchived channel should return to default channel list")

	// 6. Rename workspace
	st, body, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/workspaces/%s", ws_id), boot.token, `{"name":"Gov Acme Studio"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	renamed_ws: protocol.Workspace
	testing.expect(t, json.unmarshal(transmute([]byte)body, &renamed_ws, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, renamed_ws.name, "Gov Acme Studio")

	// Empty name rejected
	st, _, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/workspaces/%s", ws_id), boot.token, `{"name":"   "}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	// 7. Revoke AI agent -> records actor.revoked and invalidates token
	st, body, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/workspaces/%s/actors/%s", ws_id, agent.actor.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, agent.actor.id))

	st, _, ok = test_http_call(port, "GET", "/v1/me", agent.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 401)

	// 8. Fetch workspace audit logs -> verify all 6 actions recorded in reverse chronological order
	Audit_Resp :: struct {
		audit_logs: []protocol.Audit_Log_Entry `json:"audit_logs"`,
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/audit-logs?limit=100", ws_id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	audit_resp: Audit_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &audit_resp, allocator = context.temp_allocator) == nil)
	testing.expect(t, len(audit_resp.audit_logs) >= 6, "expected at least 6 audit log entries")

	// Reverse chronological order: most recent is actor.revoked, oldest is agent.created
	testing.expect_value(t, audit_resp.audit_logs[0].action, "actor.revoked")
	testing.expect_value(t, audit_resp.audit_logs[0].target_id, agent.actor.id)

	seen_actions := make(map[string]bool, 8, context.temp_allocator)
	for entry in audit_resp.audit_logs {
		seen_actions[entry.action] = true
		testing.expect_value(t, entry.workspace_id, ws_id)
		testing.expect_value(t, entry.actor_id, boot.actor.id)
		testing.expect(t, entry.created_at > 0)
	}
	testing.expect(t, seen_actions["agent.created"], "missing agent.created audit log")
	testing.expect(t, seen_actions["message.moderated_delete"], "missing message.moderated_delete audit log")
	testing.expect(t, seen_actions["channel.archived"], "missing channel.archived audit log")
	testing.expect(t, seen_actions["channel.unarchived"], "missing channel.unarchived audit log")
	testing.expect(t, seen_actions["workspace.updated"], "missing workspace.updated audit log")
	testing.expect(t, seen_actions["actor.revoked"], "missing actor.revoked audit log")
}

@(test)
test_admin_role_rbac_in_managed_org_workspace :: proc(t: ^testing.T) {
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

	// Provision owner, admin, and plain member in a managed org workspace (workspace_members populated).
	u_owner, uerr1 := store_upsert_user(&srv.store, "https://accounts.example.test", "sub-owner", "owner@example.test", "Alice Owner", "{}")
	testing.expect_value(t, uerr1, "")
	u_admin, uerr2 := store_upsert_user(&srv.store, "https://accounts.example.test", "sub-admin", "admin@example.test", "Bob Admin", "{}")
	testing.expect_value(t, uerr2, "")
	u_member, uerr3 := store_upsert_user(&srv.store, "https://accounts.example.test", "sub-member", "member@example.test", "Charlie Member", "{}")
	testing.expect_value(t, uerr3, "")

	_ = store_sync_external_orgs(&srv.store, u_owner, {{organisation_id = "org-rbac-1", name = "RBAC Org", role = "owner"}})
	_ = store_sync_external_orgs(&srv.store, u_admin, {{organisation_id = "org-rbac-1", name = "RBAC Org", role = "admin"}})
	_ = store_sync_external_orgs(&srv.store, u_member, {{organisation_id = "org-rbac-1", name = "RBAC Org", role = "member"}})

	ws_list := store_list_user_workspaces(&srv.store, u_owner.id)
	testing.expect_value(t, len(ws_list), 1)
	ws_id := ws_list[0].id

	// Mint device tokens for all three users so HTTP calls authenticate cleanly via Bearer.
	code_o, _ := store_create_native_code(&srv.store, u_owner.id, "sid-o", "awen://cb")
	tok_owner, _, _, _ := store_exchange_native_code(&srv.store, code_o, "desktop", "owner")

	code_a, _ := store_create_native_code(&srv.store, u_admin.id, "sid-a", "awen://cb")
	tok_admin, _, _, _ := store_exchange_native_code(&srv.store, code_a, "desktop", "admin")

	code_m, _ := store_create_native_code(&srv.store, u_member.id, "sid-m", "awen://cb")
	tok_member, _, _, _ := store_exchange_native_code(&srv.store, code_m, "desktop", "member")

	// Find #general
	Channels_Resp :: struct {
		channels: []protocol.Channel `json:"channels"`,
	}
	st, body, ok := test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/channels", ws_id), tok_owner, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	ch_resp: Channels_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ch_resp, allocator = context.temp_allocator) == nil)
	testing.expect(t, len(ch_resp.channels) >= 1)
	gen_id := ch_resp.channels[0].id

	// Plain member is forbidden from reading audit logs or renaming workspace
	st, _, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/audit-logs", ws_id), tok_member, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	st, _, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/workspaces/%s", ws_id), tok_member, `{"name":"Member Rename"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Owner posts a message -> plain member cannot delete it (403)
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", gen_id), tok_owner, `{"body":"Owner msg"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	owner_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &owner_msg, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/messages/%s", owner_msg.id), tok_member, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// Plain member posts a message -> Admin CAN delete it (200)
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/channels/%s/messages", gen_id), tok_member, `{"body":"Member msg to moderate"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	mem_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &mem_msg, allocator = context.temp_allocator) == nil)

	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/messages/%s", mem_msg.id), tok_admin, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Admin can read audit logs and sees message.moderated_delete
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/audit-logs", ws_id), tok_admin, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"action":"message.moderated_delete"`))

	// Admin can rename workspace
	st, body, ok = test_http_call(port, "PATCH", fmt.tprintf("/v1/workspaces/%s", ws_id), tok_admin, `{"name":"RBAC Org Renamed"}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, strings.contains(body, `"name":"RBAC Org Renamed"`))
}
