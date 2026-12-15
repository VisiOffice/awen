#+test
package client

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "awen:protocol"

@(test)
test_native_auth_urls_and_slash_commands :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	login_url := native_login_url("https://chat.visioffice.app/")
	testing.expect(t, strings.has_prefix(login_url, "https://chat.visioffice.app/auth/login?client=native&redirect_uri="))

	code, ok := parse_auth_callback_code("awen://auth/callback?code=otc_secret_123&extra=1")
	testing.expect(t, ok)
	testing.expect_value(t, code, "otc_secret_123")

	_, bad := parse_auth_callback_code("https://evil.example/?code=nope")
	testing.expect(t, !bad)

	parsed, pok := parse_slash_command("  /Topic  Release prep for v0.18  ")
	testing.expect(t, pok)
	testing.expect_value(t, parsed.command, "topic")
	testing.expect_value(t, parsed.args, "Release prep for v0.18")

	matches := match_slash_autocomplete("/ja")
	testing.expect_value(t, len(matches), 1)
	testing.expect_value(t, matches[0].name, "jam")

	all_matches := match_slash_autocomplete("/")
	testing.expect_value(t, len(all_matches), len(SLASH_COMMANDS))

	d1, ok1 := parse_duration_secs("15m")
	testing.expect(t, ok1)
	testing.expect_value(t, d1, i64(900))
	d2, ok2 := parse_duration_secs("2h")
	testing.expect(t, ok2)
	testing.expect_value(t, d2, i64(7200))
	d3, ok3 := parse_duration_secs("1d")
	testing.expect(t, ok3)
	testing.expect_value(t, d3, i64(86400))
	_, ok_bad := parse_duration_secs("abc")
	testing.expect(t, !ok_bad)
}

@(test)
test_state_apply_ws_events :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	st: Client_State
	state_init(&st)
	defer state_destroy(&st)
	st.active_channel_id = "ch_1"

	// 1. channel.created
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":1,"id":"ev1","workspace_id":"ws1","channel_id":"ch_2","actor_id":"a1","type":"channel.created","payload_json":"{\"id\":\"ch_2\",\"workspace_id\":\"ws1\",\"kind\":\"public\",\"name\":\"ops\",\"topic\":\"\"}","created_at":1}}`)
	testing.expect_value(t, len(st.channels), 1)
	testing.expect_value(t, st.channels[0].name, "ops")

	// 2. channel.updated (rename + topic)
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":2,"id":"ev2","workspace_id":"ws1","channel_id":"ch_2","actor_id":"a1","type":"channel.updated","payload_json":"{\"id\":\"ch_2\",\"workspace_id\":\"ws1\",\"kind\":\"public\",\"name\":\"release\",\"topic\":\"Ship it\"}","created_at":2}}`)
	testing.expect_value(t, st.channels[0].name, "release")
	testing.expect_value(t, st.channels[0].topic, "Ship it")

	// 3. message.created in non-active channel increments unread_count
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":3,"id":"ev3","workspace_id":"ws1","channel_id":"ch_2","actor_id":"a2","type":"message.created","payload_json":"{\"id\":\"m1\",\"seq\":3,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_2\",\"author_id\":\"a2\",\"body\":\"Hello Dagda\"}","created_at":3}}`)
	testing.expect_value(t, len(st.messages_by_channel["ch_2"]), 1)
	testing.expect_value(t, st.unread_by_channel["ch_2"], 1)

	// 4. reaction.added + reaction.removed
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":4,"id":"ev4","workspace_id":"ws1","channel_id":"ch_2","actor_id":"a1","type":"reaction.added","payload_json":"{\"message_id\":\"m1\",\"actor_id\":\"a1\",\"emoji\":\"🚀\",\"created_at\":4}","created_at":4}}`)
	testing.expect_value(t, len(st.reactions_by_msg["m1"]), 1)
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":5,"id":"ev5","workspace_id":"ws1","channel_id":"ch_2","actor_id":"a1","type":"reaction.removed","payload_json":"{\"message_id\":\"m1\",\"actor_id\":\"a1\",\"emoji\":\"🚀\",\"created_at\":5}","created_at":5}}`)
	testing.expect_value(t, len(st.reactions_by_msg["m1"]), 0)

	// 5. presence.updated ephemeral + actor.status_updated + muted unread filtering
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"presence.updated","actor_id":"a2","online":true,"payload":{"actor_id":"a2","online":true},"ts":6}`)
	testing.expect(t, st.online_actor_ids["a2"])
	testing.expect_value(t, state_total_unread(&st), 1)
	st.notif_level_by_channel["ch_2"] = "muted"
	testing.expect_value(t, state_total_unread(&st), 0)
	state_apply_ws_frame(&st, `{"op":"ephemeral","type":"presence.updated","actor_id":"a2","online":false,"payload":{"actor_id":"a2","online":false},"ts":7}`)
	testing.expect(t, !st.online_actor_ids["a2"])

	// 6. channel.updated with archived_at removes channel
	state_apply_ws_frame(&st, `{"op":"event","event":{"seq":6,"id":"ev6","workspace_id":"ws1","channel_id":"ch_2","actor_id":"a1","type":"channel.updated","payload_json":"{\"id\":\"ch_2\",\"workspace_id\":\"ws1\",\"kind\":\"public\",\"name\":\"release\",\"topic\":\"Ship it\",\"archived_at\":999}","created_at":6}}`)
	testing.expect_value(t, len(st.channels), 0)
	testing.expect(t, state_version(&st) >= 6)
}

@(private)
Mock_WS_Server :: struct {
	listen_sock: net.TCP_Socket,
	bound_port:  int,
	running:     bool,
	got_sub:     bool,
	thr:         ^thread.Thread,
}

@(private)
mock_ws_server_loop :: proc(ms: ^Mock_WS_Server) {
	defer free_all(context.temp_allocator)
	sock, _, err := net.accept_tcp(ms.listen_sock)
	if err != nil {
		return
	}
	defer net.close(sock)

	// Read HTTP upgrade request
	buf: [2048]byte
	n, rerr := net.recv_tcp(sock, buf[:])
	if rerr != nil || n <= 0 {
		return
	}
	req_text := string(buf[:n])
	ws_key := ""
	for line in strings.split(req_text, "\r\n", context.temp_allocator) {
		if strings.has_prefix(strings.to_lower(line, context.temp_allocator), "sec-websocket-key:") {
			ws_key = strings.trim_space(line[len("sec-websocket-key:"):])
		}
	}
	accept := protocol.compute_ws_accept(ws_key, context.temp_allocator)
	resp := fmt.tprintf(
		"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n",
		accept,
	)
	_ = protocol.send_all(sock, transmute([]byte)resp)

	// Read client's subscribe frame
	if f, ok := protocol.read_ws_frame(sock, context.temp_allocator); ok {
		if strings.contains(string(f.payload), `"op":"subscribe"`) {
			sync.atomic_store(&ms.got_sub, true)
		}
	}

	// Push a live message.created event down to WS_Client
	evt_json := `{"op":"event","event":{"seq":9,"id":"ev9","workspace_id":"ws1","channel_id":"ch_live","actor_id":"a9","type":"message.created","payload_json":"{\"id\":\"m_live\",\"seq\":9,\"workspace_id\":\"ws1\",\"channel_id\":\"ch_live\",\"author_id\":\"a9\",\"body\":\"Live over libcurl WS\"}","created_at":9}}`
	out_frame := protocol.encode_ws_frame(.Text, transmute([]byte)evt_json, nil, context.temp_allocator)
	_ = protocol.send_all(sock, out_frame)

	for sync.atomic_load(&ms.running) {
		time.sleep(20 * time.Millisecond)
	}
}

@(test)
test_ws_client_live_handshake_subscribe_and_event_delivery :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	ms := new(Mock_WS_Server)
	defer free(ms)
	lsock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ms.listen_sock = lsock
	bep, _ := net.bound_endpoint(lsock)
	ms.bound_port = bep.port
	ms.running = true
	ms.thr = thread.create_and_start_with_poly_data(ms, mock_ws_server_loop)
	defer {
		sync.atomic_store(&ms.running, false)
		_ = net.shutdown(ms.listen_sock, .Both)
		net.close(ms.listen_sock)
		thread.join(ms.thr)
		thread.destroy(ms.thr)
	}

	st := new(Client_State)
	state_init(st)
	defer {
		state_destroy(st)
		free(st)
	}

	on_status :: proc(ud: rawptr, status: WS_Status) {
		state_set_ws_status(cast(^Client_State)ud, status)
	}
	on_frame :: proc(ud: rawptr, text: string) {
		state_apply_ws_frame(cast(^Client_State)ud, text)
	}

	ws := new(WS_Client)
	defer free(ws)
	ws_client_init(
		ws,
		fmt.tprintf("http://127.0.0.1:%d", ms.bound_port),
		"awen_dev_test",
		"ws1",
		st,
		on_status,
		on_frame,
	)
	ws_client_subscribe(ws, {"ch_live"})
	ws_client_start(ws)
	defer ws_client_stop(ws)

	got_msg := false
	for _ in 0 ..< 100 {
		sync.mutex_lock(&st.mu)
		if list, has := st.messages_by_channel["ch_live"]; has && len(list) == 1 && list[0].body == "Live over libcurl WS" {
			got_msg = true
		}
		sync.mutex_unlock(&st.mu)
		if got_msg {
			break
		}
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, sync.atomic_load(&ms.got_sub), "server should receive client subscribe frame")
	testing.expect(t, got_msg, "Client_State must receive live WS message.created event")
}
