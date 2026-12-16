package cli

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "awen:protocol"

DEFAULT_MCP_TRIGGER_WAIT_SECS :: i64(30)
MAX_MCP_TRIGGER_WAIT_SECS     :: i64(60)
MAX_CLIENT_HEADER_CHARS       :: 64
DEFAULT_MCP_RPC_TIMEOUT       :: 30 * time.Second
MCP_LONG_POLL_TIMEOUT_BUFFER  :: 15 * time.Second
MCP_CLIENT_REPORT_TIMEOUT     :: 2 * time.Second
MCP_SHUTDOWN_DRAIN_GRACE      :: 1000 * time.Millisecond

// Sanitizes a client identifier for safe inclusion in the `X-Awen-Client` HTTP header.
sanitize_client_header :: proc(raw: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(raw)
	if trimmed == "" {
		return ""
	}
	b := strings.builder_make(0, min(len(trimmed), MAX_CLIENT_HEADER_CHARS * 4), allocator)
	count := 0
	for r in trimmed {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {
			continue
		}
		if count >= MAX_CLIENT_HEADER_CHARS {
			break
		}
		strings.write_rune(&b, r)
		count += 1
	}
	return strings.trim_space(strings.to_string(b))
}

// Race-free cancellation handle for in-flight HTTP calls (e.g. long-polling `awen_wait_for_trigger`).
Request_Handle :: struct {
	mu:        sync.Mutex,
	sock:      net.TCP_Socket,
	has_sock:  bool,
	cancelled: bool,
}

cancel_request_handle :: proc(h: ^Request_Handle) {
	if h == nil {
		return
	}
	sync.mutex_lock(&h.mu)
	h.cancelled = true
	if h.has_sock {
		_ = net.shutdown(h.sock, .Both)
	}
	sync.mutex_unlock(&h.mu)
}

@(private)
request_handle_is_cancelled :: proc(h: ^Request_Handle) -> bool {
	if h == nil {
		return false
	}
	sync.mutex_lock(&h.mu)
	c := h.cancelled
	sync.mutex_unlock(&h.mu)
	return c
}

// Performs an HTTP/1.1 request that can be unblocked immediately via `cancel_request_handle`.
client_request_cancellable :: proc(
	c: Client,
	method: string,
	path: string,
	body: string = "",
	handle: ^Request_Handle = nil,
	recv_timeout: time.Duration = 0,
	allocator := context.temp_allocator,
) -> (
	status: int,
	resp_body: string,
	err_msg: string,
	cancelled: bool,
) {
	if request_handle_is_cancelled(handle) {
		return 0, "", "request cancelled", true
	}
	if !is_safe_http_path(path) {
		return 0, "", "invalid characters in request path", false
	}

	sock, derr := net.dial_tcp(c.host, c.port)
	if derr != nil {
		if request_handle_is_cancelled(handle) {
			return 0, "", "request cancelled", true
		}
		return 0, "", fmt.aprintf("connect to %s:%d failed: %v", c.host, c.port, derr, allocator = allocator), false
	}

	if handle != nil {
		sync.mutex_lock(&handle.mu)
		if handle.cancelled {
			sync.mutex_unlock(&handle.mu)
			net.close(sock)
			return 0, "", "request cancelled", true
		}
		handle.sock = sock
		handle.has_sock = true
		sync.mutex_unlock(&handle.mu)
	}
	defer {
		if handle != nil {
			sync.mutex_lock(&handle.mu)
			handle.has_sock = false
			sync.mutex_unlock(&handle.mu)
		}
		net.close(sock)
	}

	effective_timeout := recv_timeout if recv_timeout > 0 else DEFAULT_MCP_RPC_TIMEOUT
	_ = net.set_option(sock, .Receive_Timeout, effective_timeout)

	auth_hdr := fmt.tprintf("Authorization: Bearer %s\r\n", c.token) if c.token != "" else ""
	clean_client := sanitize_client_header(c.client_name, context.temp_allocator)
	client_hdr := fmt.tprintf("X-Awen-Client: %s\r\n", clean_client) if clean_client != "" else ""
	req := fmt.tprintf(
		"%s %s HTTP/1.1\r\nHost: %s:%d\r\n%s%sContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		method,
		path,
		c.host,
		c.port,
		auth_hdr,
		client_hdr,
		len(body),
		body,
	)
	if !protocol.send_all(sock, transmute([]byte)req) {
		if request_handle_is_cancelled(handle) {
			return 0, "", "request cancelled", true
		}
		return 0, "", "failed to send request", false
	}

	raw := make([dynamic]byte, 0, 4096, allocator)
	tmp: [4096]byte
	timed_out := false
	for {
		n, rerr := net.recv_tcp(sock, tmp[:])
		if rerr != nil {
			if rerr == .Timeout || rerr == .Would_Block {
				timed_out = true
			}
			break
		}
		if n <= 0 {
			break
		}
		append(&raw, ..tmp[:n])
	}

	if request_handle_is_cancelled(handle) {
		return 0, "", "request cancelled", true
	}
	if timed_out && len(raw) == 0 {
		return 0, "", "request timed out", false
	}

	text := string(raw[:])
	sep := strings.index(text, "\r\n\r\n")
	if sep < 0 {
		return 0, "", "malformed HTTP response", false
	}
	line_end := strings.index(text, "\r\n")
	parts := strings.split(text[:line_end], " ", context.temp_allocator)
	if len(parts) < 2 {
		return 0, "", "malformed HTTP status line", false
	}
	code, cok := strconv.parse_int(parts[1])
	if !cok {
		return 0, "", "invalid HTTP status code", false
	}
	return code, text[sep + 4:], "", false
}

@(private)
mcp_json_err :: proc(msg: string, allocator := context.temp_allocator) -> string {
	Err :: struct {
		error: string `json:"error"`,
	}
	b, _ := json.marshal(Err{error = msg}, allocator = allocator)
	return string(b)
}

@(private)
parse_wait_seconds_arg :: proc(args: json.Object) -> (wait_secs: i64, err_msg: string) {
	v, ok := args["wait_seconds"]
	if !ok {
		return DEFAULT_MCP_TRIGGER_WAIT_SECS, ""
	}
	switch x in v {
	case json.Null:
		return DEFAULT_MCP_TRIGGER_WAIT_SECS, ""
	case json.Integer:
		if x < 0 {
			return 0, "wait_seconds must be a non-negative integer"
		}
		return min(i64(x), MAX_MCP_TRIGGER_WAIT_SECS), ""
	case json.Float:
		if math.trunc(x) != x || x < 0 {
			return 0, "wait_seconds must be a non-negative integer"
		}
		return min(i64(x), MAX_MCP_TRIGGER_WAIT_SECS), ""
	case json.String, json.Boolean, json.Array, json.Object:
		return 0, "wait_seconds must be an integer between 0 and 60"
	}
	return DEFAULT_MCP_TRIGGER_WAIT_SECS, ""
}

// Handles trigger-loop MCP tools:
//   - awen_wait_for_trigger
//   - awen_ack_trigger
//   - awen_reply
execute_mcp_trigger_tool :: proc(
	client: Client,
	tool_name: string,
	args: json.Object,
	handle: ^Request_Handle = nil,
) -> (
	handled: bool,
	text: string,
	is_err: bool,
	cancelled: bool,
) {
	switch tool_name {
	case "awen_wait_for_trigger":
		wait_secs, werr := parse_wait_seconds_arg(args)
		if werr != "" {
			return true, mcp_json_err(werr), true, false
		}
		path := fmt.tprintf("/v1/agents/me/triggers?wait=%d", wait_secs)
		poll_timeout := time.Duration(wait_secs) * time.Second + MCP_LONG_POLL_TIMEOUT_BUFFER
		status, body, err, was_cancelled := client_request_cancellable(client, "GET", path, "", handle, poll_timeout)
		if was_cancelled {
			return true, "", false, true
		}
		if err != "" {
			return true, mcp_json_err(err), true, false
		}
		if status >= 400 {
			return true, body, true, false
		}

		delivery: protocol.Agent_Trigger_Delivery
		if uerr := json.unmarshal(transmute([]byte)body, &delivery, allocator = context.temp_allocator); uerr != nil {
			return true, body, false, false
		}
		if _, has_tr := delivery.trigger.?; has_tr {
			return true, strings.trim_space(body), false, false
		}
		return true, `{"status":"no_trigger","trigger":null,"message":"No trigger arrived within the wait window. Call awen_wait_for_trigger again to keep listening."}`, false, false

	case "awen_ack_trigger":
		id := strings.trim_space(arg_str(args, "id"))
		if id == "" {
			id = strings.trim_space(arg_str(args, "trigger_id"))
		}
		if id == "" {
			return true, mcp_json_err("id is required"), true, false
		}
		result := strings.trim_space(arg_str(args, "result"))
		if result != "done" && result != "failed" {
			return true, mcp_json_err("result must be 'done' or 'failed'"), true, false
		}
		Payload :: struct {
			result: string `json:"result"`,
		}
		pb, _ := json.marshal(Payload{result = result}, allocator = context.temp_allocator)
		status, body, err, was_cancelled := client_request_cancellable(
			client,
			"POST",
			fmt.tprintf("/v1/agents/me/triggers/%s/ack", url_encode_path_segment(id)),
			string(pb),
			handle,
		)
		if was_cancelled {
			return true, "", false, true
		}
		if err != "" {
			return true, mcp_json_err(err), true, false
		}
		return true, body, status >= 400, false

	case "awen_reply":
		ch := strings.trim_space(arg_str(args, "channel_id"))
		root := strings.trim_space(arg_str(args, "thread_root_id"))
		msg_body := arg_str(args, "body")
		if ch == "" {
			return true, mcp_json_err("channel_id is required"), true, false
		}
		if root == "" {
			return true, mcp_json_err("thread_root_id is required"), true, false
		}
		if strings.trim_space(msg_body) == "" {
			return true, mcp_json_err("body is required"), true, false
		}
		Payload :: struct {
			body:           string `json:"body"`,
			thread_root_id: string `json:"thread_root_id"`,
		}
		pb, _ := json.marshal(Payload{body = msg_body, thread_root_id = root}, allocator = context.temp_allocator)
		status, body, err, was_cancelled := client_request_cancellable(
			client,
			"POST",
			fmt.tprintf("/v1/channels/%s/messages", url_encode_path_segment(ch)),
			string(pb),
			handle,
		)
		if was_cancelled {
			return true, "", false, true
		}
		if err != "" {
			return true, mcp_json_err(err), true, false
		}
		return true, body, status >= 400, false
	}

	return false, "", false, false
}

// --- Concurrent MCP stdio runtime (non-blocking long-poll + clean shutdown + cancellation) ---

Mcp_Inflight :: struct {
	id_json:      string,
	is_long_poll: bool,
	handle:       Request_Handle,
}

Mcp_Server :: struct {
	client:                   Client,
	stdout_mu:                sync.Mutex,
	state_mu:                 sync.Mutex,
	done_cond:                sync.Cond,
	client_name:              string,
	client_name_from_env:     bool,
	client_identity_reported: bool,
	out_file:                 ^os.File, // defaults to os.stdout when nil
	in_flight:                map[string]^Mcp_Inflight, // key: id_json
	active_calls:             int,
	shutting_down:            bool,
}

@(private)
Mcp_Call_Job :: struct {
	srv:       ^Mcp_Server,
	allocator: runtime.Allocator,
	client:    Client,
	id_json:   string,
	tool_name: string,
	args_json: string,
	inflight:  ^Mcp_Inflight,
}

mcp_server_init :: proc(srv: ^Mcp_Server, client: Client) {
	srv.client = client
	srv.client_name = sanitize_client_header(client.client_name, context.allocator)
	srv.client_name_from_env = srv.client_name != ""
	srv.client_identity_reported = false
	srv.in_flight = make(map[string]^Mcp_Inflight)
}

mcp_server_destroy :: proc(srv: ^Mcp_Server) {
	delete(srv.client_name)
	delete(srv.in_flight)
}

mcp_write_line :: proc(srv: ^Mcp_Server, line: string) {
	if line == "" {
		return
	}
	sync.mutex_lock(&srv.stdout_mu)
	defer sync.mutex_unlock(&srv.stdout_mu)
	target := srv.out_file if srv.out_file != nil else os.stdout
	if target == nil {
		return
	}
	out := strings.concatenate({line, "\n"}, context.temp_allocator)
	data := transmute([]byte)out
	written := 0
	for written < len(data) {
		n, err := os.write(target, data[written:])
		if n > 0 {
			written += n
		}
		if err != nil {
			if err == .Short_Write && n > 0 {
				continue
			}
			break
		}
		if n <= 0 {
			break
		}
	}
}

@(private)
mcp_format_tool_result :: proc(id_json: string, result_text: string, is_err: bool, allocator := context.temp_allocator) -> string {
	text_json_bytes, _ := json.marshal(result_text, allocator = allocator)
	err_flag := "true" if is_err else "false"
	return strings.concatenate(
		{
			`{"jsonrpc":"2.0","id":`,
			id_json,
			`,"result":{"isError":`,
			err_flag,
			`,"content":[{"type":"text","text":`,
			string(text_json_bytes),
			`}]}}`,
		},
		allocator,
	)
}

@(private)
mcp_extract_initialize_client_name :: proc(obj: json.Object) -> string {
	params_val, has_params := obj["params"]
	if !has_params {
		return ""
	}
	params, p_ok := params_val.(json.Object)
	if !p_ok {
		return ""
	}
	ci_val, has_ci := params["clientInfo"]
	if !has_ci {
		return ""
	}
	ci, ci_ok := ci_val.(json.Object)
	if !ci_ok {
		return ""
	}
	name_val, has_name := ci["name"]
	if !has_name {
		return ""
	}
	name, n_ok := name_val.(json.String)
	if !n_ok {
		return ""
	}
	return sanitize_client_header(name, context.temp_allocator)
}

@(private)
mcp_report_client_identity :: proc(srv: ^Mcp_Server, client_name: string) {
	if client_name == "" || srv.client.token == "" {
		return
	}
	c := srv.client
	c.client_name = client_name
	Payload :: struct {
		client_name: string `json:"client_name"`,
	}
	pb, err := json.marshal(Payload{client_name = client_name}, allocator = context.temp_allocator)
	if err != nil {
		return
	}
	// Best-effort quick report so server records client identity immediately on MCP initialize.
	// Errors are intentionally ignored so `initialize` never fails if the server is temporarily unreachable.
	_, _, _, _ = client_request_cancellable(c, "POST", "/v1/agents/me/client", string(pb), nil, MCP_CLIENT_REPORT_TIMEOUT)
}

@(private)
mcp_clear_client_identity :: proc(srv: ^Mcp_Server) {
	if srv.client.token == "" {
		return
	}
	c := srv.client
	c.client_name = "" // Omit X-Awen-Client so we never re-record right before clearing.
	// Best-effort quick clear on clean shutdown (stdin EOF).
	_, _, _, _ = client_request_cancellable(c, "DELETE", "/v1/agents/me/client", "", nil, MCP_CLIENT_REPORT_TIMEOUT)
}

@(private)
mcp_handle_cancelled_notification :: proc(srv: ^Mcp_Server, obj: json.Object) {
	params_val, has_params := obj["params"]
	if !has_params {
		return
	}
	params, p_ok := params_val.(json.Object)
	if !p_ok {
		return
	}
	req_id_val, has_id := params["requestId"]
	if !has_id {
		return
	}
	id_json := format_json_id(req_id_val)
	sync.mutex_lock(&srv.state_mu)
	entry, found := srv.in_flight[id_json]
	if found && entry != nil {
		cancel_request_handle(&entry.handle)
	}
	sync.mutex_unlock(&srv.state_mu)
}

@(private)
mcp_tool_call_worker :: proc(job: ^Mcp_Call_Job) {
	defer free_all(context.temp_allocator)
	srv := job.srv

	args_obj: json.Object
	if job.args_json != "" {
		if parsed, perr := json.parse(transmute([]byte)job.args_json, allocator = context.temp_allocator); perr == .None {
			if ao, aok := parsed.(json.Object); aok {
				args_obj = ao
			}
		}
	}

	result_text, is_err, was_cancelled := execute_mcp_tool_cancellable(job.client, job.tool_name, args_obj, &job.inflight.handle)

	if !was_cancelled {
		reply := mcp_format_tool_result(job.id_json, result_text, is_err, context.temp_allocator)
		mcp_write_line(srv, reply)
	}

	sync.mutex_lock(&srv.state_mu)
	if cur, exists := srv.in_flight[job.id_json]; exists && cur == job.inflight {
		delete_key(&srv.in_flight, job.id_json)
	}
	sync.mutex_unlock(&srv.state_mu)

	alloc := job.allocator
	delete(job.client.client_name, alloc)
	delete(job.id_json, alloc)
	delete(job.tool_name, alloc)
	delete(job.args_json, alloc)
	free(job.inflight, alloc)
	free(job, alloc)

	sync.mutex_lock(&srv.state_mu)
	srv.active_calls -= 1
	if srv.active_calls <= 0 {
		sync.cond_broadcast(&srv.done_cond)
	}
	sync.mutex_unlock(&srv.state_mu)
}

@(private)
mcp_dispatch_tool_call :: proc(srv: ^Mcp_Server, id_json: string, tool_name: string, args_obj: json.Object) {
	is_long_poll := false
	if tool_name == "awen_wait_for_trigger" {
		ws, werr := parse_wait_seconds_arg(args_obj)
		if werr == "" && ws > 0 {
			is_long_poll = true
		}
	}

	args_bytes, _ := json.marshal(args_obj, allocator = context.temp_allocator)

	sync.mutex_lock(&srv.state_mu)
	current_client_name := strings.clone(srv.client_name, context.allocator)
	if current_client_name != "" && srv.client.token != "" {
		srv.client_identity_reported = true
	}
	owned_id := strings.clone(id_json, context.allocator)
	inflight := new(Mcp_Inflight)
	inflight.id_json = owned_id
	inflight.is_long_poll = is_long_poll

	// If client reused an id that is still active, cancel the old one and replace the key cleanly.
	if prev, exists := srv.in_flight[owned_id]; exists && prev != nil {
		cancel_request_handle(&prev.handle)
		delete_key(&srv.in_flight, owned_id)
	}
	srv.in_flight[owned_id] = inflight
	srv.active_calls += 1
	sync.mutex_unlock(&srv.state_mu)

	job := new(Mcp_Call_Job)
	job.srv = srv
	job.allocator = context.allocator
	job.client = srv.client
	job.client.client_name = current_client_name
	job.id_json = owned_id
	job.tool_name = strings.clone(tool_name, context.allocator)
	job.args_json = strings.clone(string(args_bytes), context.allocator)
	job.inflight = inflight

	if thr := thread.create_and_start_with_poly_data(job, mcp_tool_call_worker, self_cleanup = true); thr == nil {
		// Fallback to synchronous execution if thread creation fails.
		mcp_tool_call_worker(job)
	}
}

// Processes a single JSON-RPC 2.0 line on the stdio loop.
// Fast protocol methods (`initialize`, `ping`, `tools/list`, errors) reply immediately;
// `tools/call` runs asynchronously on a worker thread so long-polls never block `ping`,
// `notifications/cancelled`, concurrent tool calls, or clean shutdown on stdin EOF.
mcp_handle_line_async :: proc(srv: ^Mcp_Server, line: string) {
	val, perr := json.parse(transmute([]byte)line, allocator = context.temp_allocator)
	if perr != .None {
		mcp_write_line(srv, `{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"parse error"}}`)
		return
	}
	obj, is_obj := val.(json.Object)
	if !is_obj {
		mcp_write_line(srv, `{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"invalid request"}}`)
		return
	}

	method_val, has_method := obj["method"]
	if !has_method {
		return
	}
	method, m_ok := method_val.(json.String)
	if !m_ok {
		return
	}

	id_val, has_id := obj["id"]
	if !has_id {
		if method == "notifications/cancelled" {
			mcp_handle_cancelled_notification(srv, obj)
		}
		return
	}

	id_json := format_json_id(id_val)

	switch method {
	case "initialize":
		init_name := mcp_extract_initialize_client_name(obj)
		reported := ""
		sync.mutex_lock(&srv.state_mu)
		if srv.client_name_from_env {
			// Explicit AWEN_CLIENT_NAME overrides MCP clientInfo.name.
			reported = strings.clone(srv.client_name, context.temp_allocator)
		} else if init_name != "" {
			delete(srv.client_name)
			srv.client_name = strings.clone(init_name, context.allocator)
			reported = init_name
		} else if srv.client_name != "" {
			reported = strings.clone(srv.client_name, context.temp_allocator)
		}
		sync.mutex_unlock(&srv.state_mu)
		if reported != "" && srv.client.token != "" {
			mcp_report_client_identity(srv, reported)
			sync.mutex_lock(&srv.state_mu)
			srv.client_identity_reported = true
			sync.mutex_unlock(&srv.state_mu)
		}
		mcp_write_line(
			srv,
			strings.concatenate(
				{
					`{"jsonrpc":"2.0","id":`,
					id_json,
					`,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"awen-mcp","version":"0.4.0"}}}`,
				},
				context.temp_allocator,
			),
		)

	case "ping":
		mcp_write_line(
			srv,
			strings.concatenate({`{"jsonrpc":"2.0","id":`, id_json, `,"result":{}}`}, context.temp_allocator),
		)

	case "tools/list":
		mcp_write_line(srv, mcp_tools_list_response(id_json))

	case "tools/call":
		params_val, has_params := obj["params"]
		if !has_params {
			mcp_write_line(srv, mcp_error(id_json, "-32602", "missing params"))
			return
		}
		params, p_ok := params_val.(json.Object)
		if !p_ok {
			mcp_write_line(srv, mcp_error(id_json, "-32602", "params must be object"))
			return
		}
		name_v, has_name := params["name"]
		tool_name, n_ok := name_v.(json.String)
		if !has_name || !n_ok {
			mcp_write_line(srv, mcp_error(id_json, "-32602", "missing tool name"))
			return
		}
		args_obj: json.Object
		if av, has_a := params["arguments"]; has_a {
			if ao, a_ok := av.(json.Object); a_ok {
				args_obj = ao
			}
		}
		mcp_dispatch_tool_call(srv, id_json, tool_name, args_obj)

	case:
		mcp_write_line(srv, mcp_error(id_json, "-32601", "method not found"))
	}
}

// On stdin EOF, cancels in-flight long-polls (awen_wait_for_trigger) immediately so shutdown
// is prompt, gives remaining non-long-poll calls a bounded grace period to finish and flush
// their replies to stdout (for piped CLI invocations), cancels any still-stalled RPCs once
// the grace deadline expires, drains all workers, and best-effort clears client identity.
mcp_shutdown_and_drain :: proc(srv: ^Mcp_Server) {
	sync.mutex_lock(&srv.state_mu)
	srv.shutting_down = true
	for _, entry in srv.in_flight {
		if entry != nil && entry.is_long_poll {
			cancel_request_handle(&entry.handle)
		}
	}
	if srv.active_calls > 0 {
		start := time.tick_now()
		for srv.active_calls > 0 {
			elapsed := time.tick_since(start)
			if elapsed >= MCP_SHUTDOWN_DRAIN_GRACE {
				break
			}
			remaining := MCP_SHUTDOWN_DRAIN_GRACE - elapsed
			_ = sync.cond_wait_with_timeout(&srv.done_cond, &srv.state_mu, remaining)
		}
	}
	if srv.active_calls > 0 {
		for _, entry in srv.in_flight {
			if entry != nil {
				cancel_request_handle(&entry.handle)
			}
		}
		for srv.active_calls > 0 {
			sync.cond_wait(&srv.done_cond, &srv.state_mu)
		}
	}
	should_clear := srv.client_identity_reported
	sync.mutex_unlock(&srv.state_mu)

	if should_clear {
		mcp_clear_client_identity(srv)
	}
}
