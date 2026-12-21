package client

import c "core:c/libc"
import "core:crypto"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "vendor:curl"

import "awen:protocol"

WS_Status :: enum {
	Disconnected,
	Connecting,
	Connected,
}

WS_Frame_Callback :: #type proc(user_data: rawptr, text: string)
WS_Status_Callback :: #type proc(user_data: rawptr, status: WS_Status)

// Pure-Odin RFC 6455 WebSocket client transported over libcurl CURLOPT_CONNECT_ONLY.
// Works seamlessly over both ws:// (HTTP) and wss:// (TLS 1.3) on Linux, macOS, and Windows.
WS_Client :: struct {
	mu:              sync.Mutex,
	alloc:           mem.Allocator,
	base_url:        string,
	token:           string,
	workspace_id:    string,
	subscribed:      [dynamic]string,
	outgoing_queue:  [dynamic]string,
	running:         bool,
	status:          WS_Status,
	thr:             ^thread.Thread,
	user_data:       rawptr,
	on_frame:        WS_Frame_Callback,
	on_status:       WS_Status_Callback,
	// The person's last reported presence; sent again on every reconnect, since the
	// server treats a new connection as active.
	away:            bool,
}

ws_client_init :: proc(
	ws: ^WS_Client,
	base_url, token, workspace_id: string,
	user_data: rawptr = nil,
	on_status: WS_Status_Callback = nil,
	on_frame: WS_Frame_Callback = nil,
) {
	ws^ = {}
	ws.alloc = context.allocator
	ws.base_url = strings.clone(strings.trim_right(base_url, "/"), ws.alloc)
	ws.token = strings.clone(token, ws.alloc)
	ws.workspace_id = strings.clone(workspace_id, ws.alloc)
	ws.subscribed = make([dynamic]string, ws.alloc)
	ws.outgoing_queue = make([dynamic]string, ws.alloc)
	ws.user_data = user_data
	ws.on_status = on_status
	ws.on_frame = on_frame
}

ws_client_start :: proc(ws: ^WS_Client) {
	sync.atomic_store(&ws.running, true)
	ws.thr = thread.create_and_start_with_poly_data(ws, ws_client_loop)
}

ws_client_stop :: proc(ws: ^WS_Client) {
	sync.atomic_store(&ws.running, false)
	if ws.thr != nil {
		thread.join(ws.thr)
		thread.destroy(ws.thr)
		ws.thr = nil
	}
	sync.mutex_lock(&ws.mu)
	for s in ws.subscribed {
		delete(s, ws.alloc)
	}
	delete(ws.subscribed)
	for q in ws.outgoing_queue {
		delete(q, ws.alloc)
	}
	delete(ws.outgoing_queue)
	delete(ws.base_url, ws.alloc)
	delete(ws.token, ws.alloc)
	delete(ws.workspace_id, ws.alloc)
	sync.mutex_unlock(&ws.mu)
}

ws_client_subscribe :: proc(ws: ^WS_Client, channel_ids: []string) {
	sync.mutex_lock(&ws.mu)
	defer sync.mutex_unlock(&ws.mu)

	for cid in channel_ids {
		if cid == "" {
			continue
		}
		found := false
		for existing in ws.subscribed {
			if existing == cid {
				found = true
				break
			}
		}
		if !found {
			append(&ws.subscribed, strings.clone(cid, ws.alloc))
		}
	}
	if ws.status == .Connected {
		Sub_Msg :: struct {
			op:          string   `json:"op"`,
			channel_ids: []string `json:"channel_ids"`,
		}
		if b, err := json.marshal(Sub_Msg{op = "subscribe", channel_ids = ws.subscribed[:]}, allocator = context.temp_allocator); err == nil {
			append(&ws.outgoing_queue, strings.clone(string(b), ws.alloc))
		}
	}
}

ws_client_send_typing :: proc(ws: ^WS_Client, channel_id: string, thread_root_id := "", label := "") {
	if channel_id == "" {
		return
	}
	Typing_Msg :: struct {
		op:             string `json:"op"`,
		channel_id:     string `json:"channel_id"`,
		thread_root_id: string `json:"thread_root_id,omitempty"`,
		label:          string `json:"label,omitempty"`,
	}
	if b, err := json.marshal(
		Typing_Msg{
			op             = "typing",
			channel_id     = channel_id,
			thread_root_id = thread_root_id,
			label          = label,
		},
		allocator = context.temp_allocator,
	); err == nil {
		sync.mutex_lock(&ws.mu)
		if ws.status == .Connected {
			append(&ws.outgoing_queue, strings.clone(string(b), ws.alloc))
		}
		sync.mutex_unlock(&ws.mu)
	}
}

// Reports whether the person is using the app: away after a stretch without input,
// active again on the next input. Sends only on a change.
ws_client_set_away :: proc(ws: ^WS_Client, away: bool) {
	sync.mutex_lock(&ws.mu)
	defer sync.mutex_unlock(&ws.mu)
	if ws.away == away {
		return
	}
	ws.away = away
	if ws.status == .Connected {
		msg := `{"op":"presence","state":"away"}` if away else `{"op":"presence","state":"active"}`
		append(&ws.outgoing_queue, strings.clone(msg, ws.alloc))
	}
}

@(private)
ws_set_status :: proc(ws: ^WS_Client, st: WS_Status) {
	sync.mutex_lock(&ws.mu)
	ws.status = st
	cb := ws.on_status
	ud := ws.user_data
	sync.mutex_unlock(&ws.mu)
	if cb != nil {
		cb(ud, st)
	}
}

@(private)
curl_send_all :: proc(handle: ^curl.CURL, data: []byte, running: ^bool) -> bool {
	sent := 0
	for sent < len(data) && sync.atomic_load(running) {
		n: c.size_t = 0
		remaining := len(data) - sent
		res := curl.easy_send(handle, raw_data(data[sent:]), c.size_t(remaining), &n)
		if res == .E_OK {
			if n == 0 {
				return false
			}
			sent += int(n)
		} else if res == .E_AGAIN {
			time.sleep(5 * time.Millisecond)
		} else {
			return false
		}
	}
	return sent == len(data)
}

@(private)
ws_send_masked :: proc(handle: ^curl.CURL, opcode: protocol.Ws_Opcode, payload: []byte, running: ^bool) -> bool {
	mask: [4]byte
	crypto.rand_bytes(mask[:])
	frame := protocol.encode_ws_frame(opcode, payload, mask, context.temp_allocator)
	return curl_send_all(handle, frame, running)
}

@(private)
parse_host_and_connect_url :: proc(base_url: string) -> (connect_url: string, host_hdr: string) {
	u := strings.trim_right(base_url, "/")
	if strings.has_prefix(u, "wss://") {
		u = strings.concatenate({"https://", u[6:]}, context.temp_allocator)
	} else if strings.has_prefix(u, "ws://") {
		u = strings.concatenate({"http://", u[5:]}, context.temp_allocator)
	}
	rest := u
	if strings.has_prefix(rest, "https://") {
		rest = rest[8:]
	} else if strings.has_prefix(rest, "http://") {
		rest = rest[7:]
	}
	if slash := strings.index_byte(rest, '/'); slash >= 0 {
		rest = rest[:slash]
	}
	return u, rest
}

@(private)
ws_client_loop :: proc(ws: ^WS_Client) {
	backoff_ms := 1000
	for sync.atomic_load(&ws.running) {
		connected_once := ws_run_single_session(ws)
		ws_set_status(ws, .Disconnected)
		if !sync.atomic_load(&ws.running) {
			break
		}
		if connected_once {
			backoff_ms = 1000
		}
		// Interruptible backoff sleep (100ms ticks)
		ticks := backoff_ms / 100
		for _ in 0 ..< ticks {
			if !sync.atomic_load(&ws.running) {
				break
			}
			time.sleep(100 * time.Millisecond)
		}
		if backoff_ms < 15000 {
			backoff_ms *= 2
		}
	}
}

@(private)
ws_run_single_session :: proc(ws: ^WS_Client) -> bool {
	defer free_all(context.temp_allocator)
	ws_set_status(ws, .Connecting)

	handle := curl.easy_init()
	if handle == nil {
		return false
	}
	defer curl.easy_cleanup(handle)

	connect_url, host_hdr := parse_host_and_connect_url(ws.base_url)
	curl_url := strings.clone_to_cstring(connect_url, context.temp_allocator)
	curl.easy_setopt(handle, .URL, curl_url)
	// RFC 6455 WebSocket Upgrade requires an HTTP/1.1 TLS ALPN connection; letting libcurl
	// negotiate HTTP/2 (h2) with CONNECT_ONLY attaches nghttp2 and crashes inside curl_easy_recv.
	curl.easy_setopt(handle, .HTTP_VERSION, c.long(curl.HTTP_VERSION_1_1))
	curl.easy_setopt(handle, .CONNECT_ONLY, c.long(1))
	curl.easy_setopt(handle, .CONNECTTIMEOUT, c.long(10))
	curl.easy_setopt(handle, .NOSIGNAL, c.long(1))

	if cres := curl.easy_perform(handle); cres != .E_OK {
		return false
	}

	// Build RFC 6455 HTTP/1.1 Upgrade handshake.
	key_bytes: [16]byte
	crypto.rand_bytes(key_bytes[:])
	ws_key := base64.encode(key_bytes[:], base64.ENC_TABLE, context.temp_allocator)
	expected_accept := protocol.compute_ws_accept(ws_key, context.temp_allocator)

	path := "/v1/ws"
	if ws.workspace_id != "" {
		path = fmt.tprintf("/v1/ws?workspace_id=%s", protocol.form_url_encode(ws.workspace_id, context.temp_allocator))
	}

	req_b := strings.builder_make(0, 512, context.temp_allocator)
	fmt.sbprintf(&req_b, "GET %s HTTP/1.1\r\n", path)
	fmt.sbprintf(&req_b, "Host: %s\r\n", host_hdr)
	if ws.token != "" {
		fmt.sbprintf(&req_b, "Authorization: Bearer %s\r\n", ws.token)
	}
	strings.write_string(&req_b, "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n")
	fmt.sbprintf(&req_b, "Sec-WebSocket-Key: %s\r\n\r\n", ws_key)

	if !curl_send_all(handle, transmute([]byte)strings.to_string(req_b), &ws.running) {
		return false
	}

	// Read HTTP 101 response headers + any trailing bytes belonging to the first WS frame.
	rx_buf := make([dynamic]byte, 0, 4096)
	defer delete(rx_buf)
	tmp: [4096]byte

	hs_end := -1
	deadline := time.now()
	for sync.atomic_load(&ws.running) {
		n: c.size_t = 0
		res := curl.easy_recv(handle, &tmp[0], c.size_t(len(tmp)), &n)
		if res == .E_OK {
			if n == 0 {
				return false
			}
			append(&rx_buf, ..tmp[:int(n)])
			if idx := strings.index(string(rx_buf[:]), "\r\n\r\n"); idx >= 0 {
				hs_end = idx + 4
				break
			}
			if len(rx_buf) > 16384 {
				return false
			}
		} else if res == .E_AGAIN {
			if time.since(deadline) > 10 * time.Second {
				return false
			}
			time.sleep(10 * time.Millisecond)
		} else {
			return false
		}
	}
	if hs_end < 0 {
		return false
	}
	hs_text := string(rx_buf[:hs_end])
	if status_line, _, _ := strings.partition(hs_text, "\r\n"); strings.contains(status_line, " 401") {
		mark_unauthorized()
		return false
	}
	if !strings.contains(hs_text, "101") || !strings.contains(hs_text, expected_accept) {
		return false
	}

	// Shift any bytes after handshake headers to front of rx_buf.
	rem := len(rx_buf) - hs_end
	if rem > 0 {
		copy(rx_buf[:rem], rx_buf[hs_end:])
	}
	resize(&rx_buf, rem)

	ws_set_status(ws, .Connected)

	// Re-subscribe to all tracked channels upon connect.
	sync.mutex_lock(&ws.mu)
	if ws.away {
		append(&ws.outgoing_queue, strings.clone(`{"op":"presence","state":"away"}`, ws.alloc))
	}
	if len(ws.subscribed) > 0 {
		Sub_Msg :: struct {
			op:          string   `json:"op"`,
			channel_ids: []string `json:"channel_ids"`,
		}
		if b, err := json.marshal(Sub_Msg{op = "subscribe", channel_ids = ws.subscribed[:]}, allocator = context.temp_allocator); err == nil {
			append(&ws.outgoing_queue, strings.clone(string(b), ws.alloc))
		}
	}
	sync.mutex_unlock(&ws.mu)

	last_ping := time.now()

	for sync.atomic_load(&ws.running) {
		// 1. Drain outgoing frames queued by UI/caller.
		for {
			msg := ""
			sync.mutex_lock(&ws.mu)
			if len(ws.outgoing_queue) > 0 {
				msg = ws.outgoing_queue[0]
				ordered_remove(&ws.outgoing_queue, 0)
			}
			sync.mutex_unlock(&ws.mu)
			if msg == "" {
				break
			}
			ok := ws_send_masked(handle, .Text, transmute([]byte)msg, &ws.running)
			delete(msg, ws.alloc)
			if !ok {
				return true
			}
		}

		// 2. Periodic keepalive ping every 25s.
		if time.since(last_ping) >= 25 * time.Second {
			last_ping = time.now()
			if !ws_send_masked(handle, .Text, transmute([]byte)string(`{"op":"ping"}`), &ws.running) {
				return true
			}
		}

		// 3. Non-blocking read of incoming WebSocket bytes.
		n: c.size_t = 0
		res := curl.easy_recv(handle, &tmp[0], c.size_t(len(tmp)), &n)
		if res == .E_OK {
			if n == 0 {
				return true
			}
			append(&rx_buf, ..tmp[:int(n)])
		} else if res == .E_AGAIN {
			time.sleep(15 * time.Millisecond)
		} else {
			return true
		}

		// 4. Decode all complete RFC 6455 frames currently buffered.
		for len(rx_buf) >= 2 {
			frame, consumed, ok := protocol.decode_ws_frame(rx_buf[:], context.temp_allocator)
			if !ok {
				break
			}
			left := len(rx_buf) - consumed
			if left > 0 {
				copy(rx_buf[:left], rx_buf[consumed:])
			}
			resize(&rx_buf, left)

			#partial switch frame.opcode {
			case .Text:
				if ws.on_frame != nil {
					ws.on_frame(ws.user_data, string(frame.payload))
				}
			case .Ping:
				_ = ws_send_masked(handle, .Pong, frame.payload, &ws.running)
			case .Close:
				return true
			}
		}

		free_all(context.temp_allocator)
	}

	_ = ws_send_masked(handle, .Close, nil, &ws.running)
	return true
}
