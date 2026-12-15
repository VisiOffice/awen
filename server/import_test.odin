#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

import "awen:protocol"

@(test)
test_slack_workspace_import_idempotent_threads_and_search :: proc(t: ^testing.T) {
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
	st: int
	body: string
	ok: bool

	// 1. Bootstrap workspace with human owner "alice".
	st, body, ok = test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"slack-mig","workspace_name":"Slack Mig Co","handle":"alice","display_name":"Alice Owner"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	// Spawn an agent actor and verify agents cannot call Slack import (must be human workspace member/owner).
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"importbot","display_name":"Import Bot"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	import_path := fmt.tprintf("/v1/workspaces/%s/import/slack", boot.workspace.id)

	st, _, ok = test_http_call(port, "POST", import_path, agent.token, `{"users":[],"channels":[],"messages":{}}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 403)

	// 2. Build a realistic Slack export payload:
	//    - 2 users: U_ALICE (maps to existing alice) & U_BOB (creates new imported human actor bob)
	//    - 2 channels: engineering (public, purpose fallback) & ops-secret (private, topic)
	//    - Messages (intentionally out-of-order timestamps to verify chronological sorting) + thread reply + reactions
	msgs_map := make(map[string][]protocol.Slack_Import_Message, 4, context.temp_allocator)
	msgs_map["engineering"] = []protocol.Slack_Import_Message{
		// Deliberately placed after the reply/later message in array to verify chronological sorting:
		{
			ts   = "1700000100.000500",
			user = "U_BOB",
			text = "Follow-up top-level message about kubernetes deployment",
		},
		{
			ts        = "1700000050.000200",
			thread_ts = "1700000010.000100",
			user      = "U_BOB",
			text      = "Threaded reply: @alice migration pipeline is green!",
			reactions = []protocol.Slack_Import_Reaction{
				{name = "tada", users = []string{"U_ALICE"}},
			},
		},
		{
			ts   = "1700000010.000100",
			user = "U_ALICE",
			text = "Welcome to #engineering — check [Awen Docs](https://awenchat.app/docs)",
			reactions = []protocol.Slack_Import_Reaction{
				{name = "rocket", users = []string{"U_ALICE", "U_BOB"}},
			},
		},
	}
	msgs_map["ops-secret"] = []protocol.Slack_Import_Message{
		{
			ts   = "1700000200.000001",
			user = "U_BOB",
			text = "Private incident runbook: rotate_secret_key_xyz",
			reactions = []protocol.Slack_Import_Reaction{
				{name = "eyes", users = []string{"U_ALICE"}},
			},
		},
	}

	req_payload := protocol.Slack_Import_Request{
		users = []protocol.Slack_Import_User{
			{
				id           = "U_ALICE",
				handle       = "alice",
				display_name = "Alice",
				email        = "alice@example.com",
			},
			{
				id           = "U_BOB",
				name         = "bob.builder",
				display_name = "Bob Builder",
				email        = "bob@example.com",
				avatar_url   = "https://example.com/bob.png",
			},
		},
		channels = []protocol.Slack_Import_Channel{
			{
				id         = "C_ENG",
				name       = "Engineering",
				purpose    = "Core engineering updates",
				is_private = false,
				members    = []string{"U_ALICE", "U_BOB"},
			},
			{
				id         = "C_OPS",
				name       = "ops-secret",
				topic      = "Incident war room",
				is_private = true,
				members    = []string{"U_ALICE", "U_BOB"},
			},
		},
		messages = msgs_map,
	}

	payload_bytes, merr := json.marshal(req_payload, allocator = context.temp_allocator)
	testing.expect(t, merr == nil)

	// 3. First import run.
	st, body, ok = test_http_call(port, "POST", import_path, boot.token, string(payload_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	res1: protocol.Slack_Import_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &res1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, res1.channels_created, 2)
	testing.expect_value(t, res1.actors_created, 1) // alice mapped, bob created
	testing.expect_value(t, res1.messages_imported, 3) // 2 roots in engineering + 1 root in ops-secret
	testing.expect_value(t, res1.replies_imported, 1) // 1 threaded reply in engineering
	testing.expect_value(t, res1.reactions_imported, 4) // 2 on eng root + 1 on reply + 1 on ops root
	testing.expect_value(t, res1.skipped, 0)

	// Verify imported actor Bob exists as human and was NOT granted any login tokens.
	Actors_Resp :: struct {
		actors: []protocol.Actor `json:"actors"`,
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/actors", boot.workspace.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	ar: Actors_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ar, allocator = context.temp_allocator) == nil)
	bob_id := ""
	for a in ar.actors {
		if a.handle == "bob-builder" {
			bob_id = a.id
			testing.expect_value(t, a.kind, "human")
			testing.expect_value(t, a.display_name, "Bob Builder")
			testing.expect_value(t, a.avatar_url, "https://example.com/bob.png")
		}
	}
	testing.expect(t, bob_id != "", "imported actor bob-builder should exist")

	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		for _, tok in srv.store.tokens_by_hash {
			testing.expect(t, tok.actor_id != bob_id, "imported Slack actor must not be granted login tokens")
		}
	}

	// 4. Re-import the exact same payload -> completely idempotent (skipped > 0, no duplicates).
	st, body, ok = test_http_call(port, "POST", import_path, boot.token, string(payload_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	res2: protocol.Slack_Import_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &res2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, res2.channels_created, 0)
	testing.expect_value(t, res2.actors_created, 0)
	testing.expect_value(t, res2.messages_imported, 0)
	testing.expect_value(t, res2.replies_imported, 0)
	testing.expect_value(t, res2.reactions_imported, 0)
	testing.expect_value(t, res2.skipped, 4) // all 4 messages skipped

	// 5. List channels and find engineering + ops-secret.
	Channels_Resp :: struct {
		channels: []protocol.Channel `json:"channels"`,
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	cr: Channels_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &cr, allocator = context.temp_allocator) == nil)

	eng_ch: protocol.Channel
	ops_ch: protocol.Channel
	for ch in cr.channels {
		if ch.name == "engineering" {
			eng_ch = ch
		} else if ch.name == "ops-secret" {
			ops_ch = ch
		}
	}
	testing.expect(t, eng_ch.id != "", "engineering channel should exist")
	testing.expect_value(t, eng_ch.kind, "public")
	testing.expect_value(t, eng_ch.topic, "Core engineering updates")
	testing.expect(t, ops_ch.id != "", "ops-secret private channel should exist")
	testing.expect_value(t, ops_ch.kind, "private")
	testing.expect_value(t, ops_ch.topic, "Incident war room")

	// 6. Verify GET /v1/channels/:id/messages returns top-level messages chronologically, with reactions & thread metadata.
	Msgs_Resp :: struct {
		messages: []protocol.Message `json:"messages"`,
		has_more: bool               `json:"has_more"`,
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/messages", eng_ch.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	mr: Msgs_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &mr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(mr.messages), 2)

	// Chronological order: 1700000010 comes before 1700000100.
	root_msg := mr.messages[0]
	second_msg := mr.messages[1]
	testing.expect_value(t, root_msg.author_id, boot.actor.id)
	testing.expect_value(t, root_msg.created_at, i64(1700000010))
	testing.expect_value(t, root_msg.reply_count, i32(1))
	testing.expect_value(t, root_msg.last_reply_at, i64(1700000050))
	testing.expect_value(t, len(root_msg.reactions), 2)
	testing.expect_value(t, second_msg.author_id, bob_id)
	testing.expect_value(t, second_msg.created_at, i64(1700000100))

	// Fetch threaded replies via ?thread_root_id=<root_id>
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/channels/%s/messages?thread_root_id=%s", eng_ch.id, root_msg.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	tr: Msgs_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &tr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(tr.messages), 1)
	testing.expect_value(t, tr.messages[0].thread_root_id, root_msg.id)
	testing.expect_value(t, tr.messages[0].author_id, bob_id)
	testing.expect(t, strings.contains(tr.messages[0].body, "migration pipeline is green!"))
	testing.expect_value(t, len(tr.messages[0].reactions), 1)
	testing.expect_value(t, tr.messages[0].reactions[0].emoji, "tada")

	// Verify private channel messages are accessible to the importing owner.
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/messages", ops_ch.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	pmr: Msgs_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &pmr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(pmr.messages), 1)
	testing.expect(t, strings.contains(pmr.messages[0].body, "rotate_secret_key_xyz"))
	testing.expect_value(t, len(pmr.messages[0].reactions), 1)
	testing.expect_value(t, pmr.messages[0].reactions[0].emoji, "eyes")

	// 7. Verify GET /v1/workspaces/:id/search finds imported messages in both public and private channels, including thread replies!
	Search_Resp :: struct {
		hits: []protocol.Search_Hit `json:"hits"`,
	}

	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/search?q=kubernetes", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	sr1: Search_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sr1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(sr1.hits), 1)
	testing.expect_value(t, sr1.hits[0].channel_id, eng_ch.id)

	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/search?q=migration+pipeline", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	sr2: Search_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sr2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(sr2.hits), 1)
	testing.expect_value(t, sr2.hits[0].id, tr.messages[0].id)

	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/search?q=rotate_secret_key_xyz", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	sr3: Search_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &sr3, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(sr3.hits), 1)
	testing.expect_value(t, sr3.hits[0].channel_id, ops_ch.id)
}

@(test)
test_slack_import_email_match_and_cross_batch_threads :: proc(t: ^testing.T) {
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

	// Bootstrap workspace + link an email-bearing user to alice so Slack email matching can be verified.
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"slack-batch","workspace_name":"Batch Co","handle":"alice_owner","display_name":"Alice"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	usr, uerr := store_upsert_user(&srv.store, "https://idp.example.com", "sub-alice", "alice@batch.co", "Alice", "{}")
	testing.expect_value(t, uerr, "")
	{
		sync.mutex_lock(&srv.store.mu)
		a := srv.store.actors[boot.actor.id]
		a.user_id = strings.clone(usr.id)
		srv.store.actors[boot.actor.id] = a
		sync.mutex_unlock(&srv.store.mu)
	}

	import_path := fmt.tprintf("/v1/workspaces/%s/import/slack", boot.workspace.id)

	// Batch 1: Slack user has different handle ("asmith") but matches alice_owner by email ("alice@batch.co"),
	// and imports the thread root into existing #general channel.
	b1_msgs := make(map[string][]protocol.Slack_Import_Message, 2, context.temp_allocator)
	b1_msgs["general"] = []protocol.Slack_Import_Message{
		{ts = "1700001000.000100", user = "U_EMAIL_MATCH", text = "Batch 1 thread root"},
	}
	b1 := protocol.Slack_Import_Request{
		users = []protocol.Slack_Import_User{
			{id = "U_EMAIL_MATCH", name = "asmith", email = "ALICE@batch.co", display_name = "Alice Smith"},
		},
		channels = []protocol.Slack_Import_Channel{
			{name = "general", topic = "Ignored for existing"},
		},
		messages = b1_msgs,
	}
	b1_bytes, _ := json.marshal(b1, allocator = context.temp_allocator)
	st, body, ok = test_http_call(port, "POST", import_path, boot.token, string(b1_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	r1: protocol.Slack_Import_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &r1, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, r1.channels_created, 0) // mapped to existing #general
	testing.expect_value(t, r1.actors_created, 0) // mapped to alice_owner by email!
	testing.expect_value(t, r1.messages_imported, 1)

	// Batch 2: Imports a reply referencing Batch 1's thread_ts across separate HTTP requests!
	b2_msgs := make(map[string][]protocol.Slack_Import_Message, 2, context.temp_allocator)
	b2_msgs["general"] = []protocol.Slack_Import_Message{
		{ts = "1700001050.000200", thread_ts = "1700001000.000100", user = "U_EMAIL_MATCH", text = "Batch 2 cross-batch reply"},
	}
	b2 := protocol.Slack_Import_Request{
		users    = b1.users,
		messages = b2_msgs,
	}
	b2_bytes, _ := json.marshal(b2, allocator = context.temp_allocator)
	st, body, ok = test_http_call(port, "POST", import_path, boot.token, string(b2_bytes))
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	r2: protocol.Slack_Import_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &r2, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, r2.replies_imported, 1)
	testing.expect_value(t, r2.messages_imported, 0)

	// Verify root in #general has author == boot.actor.id (email-matched) and reply_count == 1.
	Msgs_Resp :: struct {
		messages: []protocol.Message `json:"messages"`,
		has_more: bool               `json:"has_more"`,
	}
	st, body, ok = test_http_call(port, "GET", fmt.tprintf("/v1/channels/%s/messages", boot.channel.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	mr: Msgs_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &mr, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(mr.messages), 1)
	testing.expect_value(t, mr.messages[0].author_id, boot.actor.id)
	testing.expect_value(t, mr.messages[0].reply_count, i32(1))
	testing.expect_value(t, mr.messages[0].last_reply_at, i64(1700001050))
}
