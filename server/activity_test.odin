#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

import "awen:protocol"

@(test)
test_activity_inbox_and_bookmarks :: proc(t: ^testing.T) {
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

	// 1. Bootstrap workspace with human "ryan" and spawn AI agent "triage"
	st, body, ok := test_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"activity-ws","workspace_name":"Activity Studio","handle":"ryan","display_name":"Ryan"}`,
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
		`{"handle":"triage","display_name":"Triage Agent"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	// Create a private channel only Ryan belongs to (for access isolation checks)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/channels", boot.workspace.id),
		boot.token,
		`{"kind":"private","name":"secret","topic":"Private room"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	secret_ch: protocol.Channel
	testing.expect(t, json.unmarshal(transmute([]byte)body, &secret_ch, allocator = context.temp_allocator) == nil)

	// 2. Ryan posts a message mentioning himself (must NOT appear in Ryan's activity)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		boot.token,
		`{"body":"Note to @ryan: shipping release 1.0 today"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	ryan_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &ryan_msg, allocator = context.temp_allocator) == nil)

	// Ryan posts a message in private #secret mentioning @triage (must NOT appear in triage's activity)
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", secret_ch.id),
		boot.token,
		`{"body":"Hey @triage secret mention"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	secret_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &secret_msg, allocator = context.temp_allocator) == nil)

	// 3. Agent mentions @RYAN (case-insensitive) and @here in #general
	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		agent.token,
		`{"body":"Hey @RYAN, the staging build is green!"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	mention_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &mention_msg, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		agent.token,
		`{"body":"Heads up @here, deploying in 5m"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	here_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &here_msg, allocator = context.temp_allocator) == nil)

	st, body, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		agent.token,
		`{"body":"Attention @channel: release notes are live"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	chan_msg: protocol.Message
	testing.expect(t, json.unmarshal(transmute([]byte)body, &chan_msg, allocator = context.temp_allocator) == nil)

	// Email containing @ryan should NOT match as a mention
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/channels/%s/messages", boot.channel.id),
		agent.token,
		`{"body":"Send logs to ops@ryan.example.com please"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	// 4. Reactions: Ryan reacts to his own message (must NOT appear), Agent reacts 🚀 to Ryan's message (MUST appear)
	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/messages/%s/reactions", ryan_msg.id),
		boot.token,
		`{"emoji":"👍"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	st, _, ok = test_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/messages/%s/reactions", ryan_msg.id),
		agent.token,
		`{"emoji":"🚀"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	// 5. Fetch Ryan's activity feed -> expect 3 mentions + 1 reaction = 4 items
	Activity_Resp :: struct {
		items: []protocol.Activity_Item `json:"items"`,
	}
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/activity?limit=50", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	act_resp: Activity_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &act_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(act_resp.items), 4)

	saw_ryan_mention := false
	saw_here_mention := false
	saw_channel_mention := false
	saw_rocket_reaction := false
	for item in act_resp.items {
		testing.expect_value(t, item.channel_id, boot.channel.id)
		testing.expect_value(t, item.channel_name, "general")
		testing.expect_value(t, item.channel_kind, "public")
		if item.kind == "mention" && item.message.id == mention_msg.id {
			saw_ryan_mention = true
			testing.expect_value(t, item.actor_id, agent.actor.id)
		}
		if item.kind == "mention" && item.message.id == here_msg.id {
			saw_here_mention = true
			testing.expect_value(t, item.actor_id, agent.actor.id)
		}
		if item.kind == "mention" && item.message.id == chan_msg.id {
			saw_channel_mention = true
			testing.expect_value(t, item.actor_id, agent.actor.id)
		}
		if item.kind == "reaction" && item.message.id == ryan_msg.id && item.emoji == "🚀" {
			saw_rocket_reaction = true
			testing.expect_value(t, item.actor_id, agent.actor.id)
		}
	}
	testing.expect(t, saw_ryan_mention, "activity should include case-insensitive @RYAN mention")
	testing.expect(t, saw_here_mention, "activity should include @here mention")
	testing.expect(t, saw_channel_mention, "activity should include @channel mention")
	testing.expect(t, saw_rocket_reaction, "activity should include rocket reaction from agent")

	// Verify agent cannot see private #secret mention in its own activity feed
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/activity?limit=50", boot.workspace.id),
		agent.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect(t, !strings.contains(body, "secret mention"), "private channel mention must not leak into activity")

	// Verify limit param truncates activity items
	st, body, ok = test_http_call(
		port,
		"GET",
		fmt.tprintf("/v1/workspaces/%s/activity?limit=2", boot.workspace.id),
		boot.token,
		"",
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	limited_resp: Activity_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &limited_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(limited_resp.items), 2)

	// 6. Bookmarks ("Later") add / list / access-check / remove
	Bookmarks_Resp :: struct {
		bookmarks: []protocol.Bookmark_Item `json:"bookmarks"`,
	}

	// Initially empty
	st, body, ok = test_http_call(port, "GET", "/v1/me/bookmarks", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	bm_resp: Bookmarks_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &bm_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(bm_resp.bookmarks), 0)

	// Add two bookmarks
	st, body, ok = test_http_call(port, "POST", fmt.tprintf("/v1/me/bookmarks/%s", mention_msg.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	bm_item: protocol.Bookmark_Item
	testing.expect(t, json.unmarshal(transmute([]byte)body, &bm_item, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, bm_item.message_id, mention_msg.id)
	testing.expect_value(t, bm_item.channel_name, "general")
	testing.expect_value(t, bm_item.message.body, "Hey @RYAN, the staging build is green!")

	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/me/bookmarks/%s", here_msg.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)

	// Agent cannot bookmark a message in private #secret
	st, _, ok = test_http_call(port, "POST", fmt.tprintf("/v1/me/bookmarks/%s", secret_msg.id), agent.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	// List bookmarks -> 2 items, newest saved first (here_msg has higher seq)
	st, body, ok = test_http_call(port, "GET", "/v1/me/bookmarks", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	bm_resp = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &bm_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(bm_resp.bookmarks), 2)
	testing.expect_value(t, bm_resp.bookmarks[0].message_id, here_msg.id)
	testing.expect_value(t, bm_resp.bookmarks[1].message_id, mention_msg.id)

	// Remove first bookmark
	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/me/bookmarks/%s", here_msg.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	// Removing again returns 404
	st, _, ok = test_http_call(port, "DELETE", fmt.tprintf("/v1/me/bookmarks/%s", here_msg.id), boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 404)

	// List bookmarks -> 1 remaining
	st, body, ok = test_http_call(port, "GET", "/v1/me/bookmarks", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	bm_resp = {}
	testing.expect(t, json.unmarshal(transmute([]byte)body, &bm_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, len(bm_resp.bookmarks), 1)
	testing.expect_value(t, bm_resp.bookmarks[0].message_id, mention_msg.id)
}
