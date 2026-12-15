#+test
package server

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:testing"

import "awen:protocol"

@(private)
prefs_http_call :: proc(
	port: int,
	method: string,
	path: string,
	token: string,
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

	auth_hdr := fmt.tprintf("Authorization: Bearer %s\r\n", token) if token != "" else ""
	req := fmt.tprintf(
		"%s %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n%sContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		method,
		path,
		port,
		auth_hdr,
		len(body),
		body,
	)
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

@(private)
prefs_dial_ws :: proc(t: ^testing.T, port: int, token: string) -> net.TCP_Socket {
	sock, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	testing.expect(t, err == nil, "ws tcp dial should succeed")

	ws_req := fmt.tprintf(
		"GET /v1/ws?token=%s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
		token,
		port,
	)
	testing.expect(t, protocol.send_all(sock, transmute([]byte)ws_req))

	hs_buf := make([dynamic]byte, 0, 256, context.temp_allocator)
	one: [1]byte
	for len(hs_buf) < 1024 {
		n, rerr := net.recv_tcp(sock, one[:])
		testing.expect(t, rerr == nil && n == 1)
		append(&hs_buf, one[0])
		if strings.has_suffix(string(hs_buf[:]), "\r\n\r\n") {
			break
		}
	}
	testing.expect(t, strings.contains(string(hs_buf[:]), "101 Switching Protocols"))

	hello, hok := protocol.read_ws_frame(sock, context.temp_allocator)
	testing.expect(t, hok, "should read hello frame")
	testing.expect(t, strings.contains(string(hello.payload), `"op":"hello"`))
	return sock
}

@(test)
test_notification_prefs_dnd_and_push_targeting :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	srv := new(Server)
	defer free(srv)

	err := server_init(srv, Config{host = "127.0.0.1", port = 0})
	testing.expect_value(t, err, "")
	server_start_async(srv)
	defer server_stop(srv)

	port := srv.bound_port

	// 1. Bootstrap workspace + human actor (alice) + agent actor (sender)
	st, body, ok := prefs_http_call(
		port,
		"POST",
		"/v1/auth/bootstrap",
		"",
		`{"slug":"prefs-co","workspace_name":"Prefs Co","handle":"alice","display_name":"Alice"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	boot: Bootstrap_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &boot, allocator = context.temp_allocator) == nil)

	st, body, ok = prefs_http_call(
		port,
		"POST",
		fmt.tprintf("/v1/workspaces/%s/agents", boot.workspace.id),
		boot.token,
		`{"handle":"helper","display_name":"Helper Bot"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 201)
	agent: Agent_Result
	testing.expect(t, json.unmarshal(transmute([]byte)body, &agent, allocator = context.temp_allocator) == nil)

	// Connect Alice WS to verify actor.dnd_updated broadcasts
	alice_ws := prefs_dial_ws(t, port, boot.token)
	defer net.close(alice_ws)

	Notif_Prefs_Resp :: struct {
		dnd_until: i64                           `json:"dnd_until"`,
		channels:  []protocol.Channel_Notif_Pref `json:"channels"`,
	}

	// 2. Initial GET /v1/me/notifications returns dnd_until=0 and empty channels array []
	st, body, ok = prefs_http_call(port, "GET", "/v1/me/notifications", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	testing.expect_value(t, body, `{"dnd_until":0,"channels":[]}`)

	// 3. PUT /v1/channels/:id/notifications validates level and persists all / mentions / muted
	ch_id := boot.channel.id
	st, _, ok = prefs_http_call(
		port,
		"PUT",
		fmt.tprintf("/v1/channels/%s/notifications", ch_id),
		boot.token,
		`{"level":"bogus"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 400)

	Level_Req :: struct {
		level: string `json:"level"`,
	}
	for lvl in ([?]string{"mentions", "muted", "all"}) {
		req_bytes, _ := json.marshal(Level_Req{level = lvl}, allocator = context.temp_allocator)
		st, body, ok = prefs_http_call(
			port,
			"PUT",
			fmt.tprintf("/v1/channels/%s/notifications", ch_id),
			boot.token,
			string(req_bytes),
		)
		testing.expect(t, ok)
		testing.expect_value(t, st, 200)
		pref: protocol.Channel_Notif_Pref
		testing.expect(t, json.unmarshal(transmute([]byte)body, &pref, allocator = context.temp_allocator) == nil)
		testing.expect_value(t, pref.channel_id, ch_id)
		testing.expect_value(t, pref.level, lvl)
		testing.expect(t, pref.updated_at > 0)
	}

	// Set to mentions and verify GET /v1/me/notifications reflects it
	st, body, ok = prefs_http_call(
		port,
		"PUT",
		fmt.tprintf("/v1/channels/%s/notifications", ch_id),
		boot.token,
		`{"level":"mentions"}`,
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)

	st, body, ok = prefs_http_call(port, "GET", "/v1/me/notifications", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	prefs_resp: Notif_Prefs_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &prefs_resp, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, prefs_resp.dnd_until, i64(0))
	testing.expect_value(t, len(prefs_resp.channels), 1)
	testing.expect_value(t, prefs_resp.channels[0].channel_id, ch_id)
	testing.expect_value(t, prefs_resp.channels[0].level, "mentions")

	// 4. PATCH /v1/me/dnd via minutes sets future dnd_until & broadcasts actor.dnd_updated
	before := protocol.now_unix()
	st, body, ok = prefs_http_call(port, "PATCH", "/v1/me/dnd", boot.token, `{"minutes":30}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	dnd_actor: protocol.Actor
	testing.expect(t, json.unmarshal(transmute([]byte)body, &dnd_actor, allocator = context.temp_allocator) == nil)
	testing.expect(t, dnd_actor.dnd_until >= before + 1795 && dnd_actor.dnd_until <= before + 1810)

	dnd_evt, deok := protocol.read_ws_frame(alice_ws, context.temp_allocator)
	testing.expect(t, deok, "WS should receive actor.dnd_updated event")
	testing.expect(t, strings.contains(string(dnd_evt.payload), `"type":"actor.dnd_updated"`))
	testing.expect(t, strings.contains(string(dnd_evt.payload), boot.actor.id))

	// GET /v1/me/notifications reflects dnd_until
	st, body, ok = prefs_http_call(port, "GET", "/v1/me/notifications", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	prefs_dnd: Notif_Prefs_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &prefs_dnd, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, prefs_dnd.dnd_until, dnd_actor.dnd_until)

	// PATCH /v1/me/dnd with exact dnd_until and then 0 to clear
	Dnd_Until_Req :: struct {
		dnd_until: i64 `json:"dnd_until"`,
	}
	exact_until := protocol.now_unix() + 7200
	exact_bytes, _ := json.marshal(Dnd_Until_Req{dnd_until = exact_until}, allocator = context.temp_allocator)
	st, body, ok = prefs_http_call(
		port,
		"PATCH",
		"/v1/me/dnd",
		boot.token,
		string(exact_bytes),
	)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	if st == 200 {
		_, _ = protocol.read_ws_frame(alice_ws, context.temp_allocator)
	}

	st, body, ok = prefs_http_call(port, "PATCH", "/v1/me/dnd", boot.token, `{"dnd_until":0}`)
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	if st == 200 {
		cleared_evt, ceok := protocol.read_ws_frame(alice_ws, context.temp_allocator)
		testing.expect(t, ceok)
		testing.expect(t, strings.contains(string(cleared_evt.payload), `"type":"actor.dnd_updated"`))
		testing.expect(t, strings.contains(string(cleared_evt.payload), `"dnd_until\":0`) || strings.contains(string(cleared_evt.payload), `"dnd_until":0`))
	}

	st, body, ok = prefs_http_call(port, "GET", "/v1/me/notifications", boot.token, "")
	testing.expect(t, ok)
	testing.expect_value(t, st, 200)
	prefs_cleared: Notif_Prefs_Resp
	testing.expect(t, json.unmarshal(transmute([]byte)body, &prefs_cleared, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, prefs_cleared.dnd_until, i64(0))

	// 5. Verify store_collect_push_targets honors DND, muted, mentions-only, @mentions, and 1:1 DMs
	_, pd_err := store_register_push_device(&srv.store, boot.actor, "apns", "alice_device_tok_1")
	testing.expect_value(t, pd_err, "")

	// Also create a 1:1 DM between Alice and Helper Bot
	dm_ch, _, _, dm_err := store_create_or_get_dm(&srv.store, boot.actor, boot.workspace.id, {agent.actor.id})
	testing.expect_value(t, dm_err, "")

	// 5a. Channel level = "all" -> plain message wakes Alice
	_, pref_err := store_set_channel_notification_pref(&srv.store, boot.actor, ch_id, "all")
	testing.expect_value(t, pref_err, "")
	targets := store_collect_push_targets(&srv.store, boot.workspace.id, ch_id, agent.actor.id, "plain update")
	testing.expect_value(t, len(targets), 1)

	// 5b. Channel level = "mentions":
	//     - plain message is suppressed
	//     - @alice wakes Alice
	//     - @here wakes Alice
	//     - @channel wakes Alice
	_, pref_err = store_set_channel_notification_pref(&srv.store, boot.actor, ch_id, "mentions")
	testing.expect_value(t, pref_err, "")

	targets = store_collect_push_targets(&srv.store, boot.workspace.id, ch_id, agent.actor.id, "just chatting here")
	testing.expect_value(t, len(targets), 0)

	targets = store_collect_push_targets(&srv.store, boot.workspace.id, ch_id, agent.actor.id, "hey @Alice please review")
	testing.expect_value(t, len(targets), 1)

	targets = store_collect_push_targets(&srv.store, boot.workspace.id, ch_id, agent.actor.id, "ping @here standup time")
	testing.expect_value(t, len(targets), 1)

	targets = store_collect_push_targets(&srv.store, boot.workspace.id, ch_id, agent.actor.id, "announcement for @channel")
	testing.expect_value(t, len(targets), 1)

	// 1:1 DM with level="mentions" still wakes Alice even without an @mention
	_, pref_err = store_set_channel_notification_pref(&srv.store, boot.actor, dm_ch.id, "mentions")
	testing.expect_value(t, pref_err, "")
	targets = store_collect_push_targets(&srv.store, boot.workspace.id, dm_ch.id, agent.actor.id, "direct ping no at-sign")
	testing.expect_value(t, len(targets), 1)

	// 5c. Channel level = "muted" suppresses both plain messages and @mentions
	_, pref_err = store_set_channel_notification_pref(&srv.store, boot.actor, ch_id, "muted")
	testing.expect_value(t, pref_err, "")
	targets = store_collect_push_targets(&srv.store, boot.workspace.id, ch_id, agent.actor.id, "urgent @alice @channel")
	testing.expect_value(t, len(targets), 0)

	// 5d. Active DND suppresses pushes even on level="all" channels, @mentions, and 1:1 DMs
	_, pref_err = store_set_channel_notification_pref(&srv.store, boot.actor, ch_id, "all")
	testing.expect_value(t, pref_err, "")
	_, _, dnd_err := store_set_actor_dnd(&srv.store, boot.actor, protocol.now_unix() + 1800)
	testing.expect_value(t, dnd_err, "")

	targets = store_collect_push_targets(&srv.store, boot.workspace.id, ch_id, agent.actor.id, "wake up @alice")
	testing.expect_value(t, len(targets), 0)
	targets = store_collect_push_targets(&srv.store, boot.workspace.id, dm_ch.id, agent.actor.id, "dm during dnd")
	testing.expect_value(t, len(targets), 0)

	// 5e. Expired DND resumes push delivery
	_, _, dnd_err = store_set_actor_dnd(&srv.store, boot.actor, protocol.now_unix() - 60)
	testing.expect_value(t, dnd_err, "")
	targets = store_collect_push_targets(&srv.store, boot.workspace.id, ch_id, agent.actor.id, "back online")
	testing.expect_value(t, len(targets), 1)
}
