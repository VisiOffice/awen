package cli

import "core:bufio"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// Built-in MCP (Model Context Protocol) JSON-RPC 2.0 server over stdio.
// Lets Claude Code, Codex, Goose, and other MCP hosts natively read/write Awen channels and Sync transcripts.

run_mcp_server :: proc(client: Client) {
	srv: Mcp_Server
	mcp_server_init(&srv, client)
	defer mcp_server_destroy(&srv)

	reader: bufio.Reader
	bufio.reader_init(&reader, os.to_stream(os.stdin))
	defer bufio.reader_destroy(&reader)

	for {
		free_all(context.temp_allocator)
		line, err := bufio.reader_read_string(&reader, '\n', context.temp_allocator)
		if err != nil && len(line) == 0 {
			break
		}
		trimmed := strings.trim_space(line)
		if trimmed != "" {
			mcp_handle_line_async(&srv, trimmed)
		}
		if err != nil {
			break
		}
	}

	mcp_shutdown_and_drain(&srv)
}

@(private)
format_json_id :: proc(v: json.Value) -> string {
	switch x in v {
	case json.Integer:
		return fmt.tprintf("%d", x)
	case json.Float:
		as_int := i64(x)
		if f64(as_int) == x {
			return fmt.tprintf("%d", as_int)
		}
		return fmt.tprintf("%v", x)
	case json.String:
		b, _ := json.marshal(x, allocator = context.temp_allocator)
		return string(b)
	case json.Null, json.Boolean, json.Array, json.Object:
		return "null"
	}
	return "null"
}

@(private)
mcp_error :: proc(id_json: string, code: string, msg: string) -> string {
	return strings.concatenate(
		{`{"jsonrpc":"2.0","id":`, id_json, `,"error":{"code":`, code, `,"message":"`, msg, `"}}`},
		context.temp_allocator,
	)
}

@(private)
mcp_tools_list_response :: proc(id_json: string) -> string {
	return strings.concatenate(
		{
			`{"jsonrpc":"2.0","id":`,
			id_json,
			`,"result":{"tools":[`,
			`{"name":"awen_wait_for_trigger","description":"Long-poll this agent's durable trigger inbox for the next @mention, DM, thread reply, scheduled automation, suggestion_accepted, channel_activity, live Sync spoken mention (sync_mention), or Sync ended summary (sync_ended) (wait_seconds default 30, max 60). Returns {trigger, context} or a no_trigger result when the wait window expires. On mention and thread_reply triggers, context already includes context.thread_messages (oldest first, including the thread root, for in-thread triggers) or context.recent_messages (oldest first, for top-level channel mentions) plus context.authors (actor_id -> Actor map), so an extra awen_read_messages call is only needed for older history or other channels. Sync triggers include trigger.jam_id, trigger.transcript_id, context.jam, context.transcript_segment, and context.recent_transcripts. Event loop: wait -> awen_set_status (thinking/searching/working) -> inspect context.thread_messages/context.recent_messages/context.authors (call awen_read_messages/awen_get_jam_transcripts/awen_search only if more history is needed) -> awen_reply (or awen_send_message when thread_root_id is empty, or awen_create_draft in draft mode) -> awen_set_status (idle) -> awen_ack_trigger (done|failed) -> call awen_wait_for_trigger again.","inputSchema":{"type":"object","properties":{"wait_seconds":{"type":"integer","description":"Seconds to long-poll for the next trigger (0-60, default 30)","minimum":0,"maximum":60,"default":30}}}},`,
			`{"name":"awen_ack_trigger","description":"Acknowledge a claimed trigger as 'done' or 'failed' after handling it. Always call this at the end of a trigger turn (after clearing status to idle) before looping back to awen_wait_for_trigger; unacked triggers redeliver after the claim timeout.","inputSchema":{"type":"object","properties":{"id":{"type":"string","description":"Trigger ID from awen_wait_for_trigger (trigger.id)"},"result":{"type":"string","enum":["done","failed"],"description":"Outcome of handling the trigger"}},"required":["id","result"]}},`,
			`{"name":"awen_reply","description":"Reply in a trigger's thread in one call using channel_id and thread_root_id from awen_wait_for_trigger. Use this when sending directly (or use awen_create_draft if operating in draft approval mode), then clear status with awen_set_status state='idle' and call awen_ack_trigger.","inputSchema":{"type":"object","properties":{"channel_id":{"type":"string","description":"Channel ID from trigger.channel_id"},"thread_root_id":{"type":"string","description":"Thread root message ID from trigger.thread_root_id"},"body":{"type":"string","description":"Reply message body"}},"required":["channel_id","thread_root_id","body"]}},`,
			`{"name":"awen_list_channels","description":"List accessible channels in an Awen workspace","inputSchema":{"type":"object","properties":{"workspace_id":{"type":"string"}},"required":["workspace_id"]}},`,
			`{"name":"awen_read_messages","description":"Read recent messages or thread replies in a channel (useful after awen_wait_for_trigger to inspect surrounding thread context)","inputSchema":{"type":"object","properties":{"channel_id":{"type":"string"},"thread_root_id":{"type":"string"},"limit":{"type":"integer"}},"required":["channel_id"]}},`,
			`{"name":"awen_send_message","description":"Post a message or thread reply to an Awen channel","inputSchema":{"type":"object","properties":{"channel_id":{"type":"string"},"body":{"type":"string"},"thread_root_id":{"type":"string"}},"required":["channel_id","body"]}},`,
			`{"name":"awen_search","description":"Search messages and live Sync call transcripts in a workspace (useful during a trigger turn to gather relevant context)","inputSchema":{"type":"object","properties":{"workspace_id":{"type":"string"},"query":{"type":"string"},"channel_id":{"type":"string"}},"required":["workspace_id","query"]}},`,
			`{"name":"awen_start_jam","description":"Start or join an active LiveKit Sync call in a channel","inputSchema":{"type":"object","properties":{"channel_id":{"type":"string"},"title":{"type":"string"}},"required":["channel_id"]}},`,
			`{"name":"awen_get_jam_transcripts","description":"Read live spoken transcript segments from an Awen Sync","inputSchema":{"type":"object","properties":{"jam_id":{"type":"string"}},"required":["jam_id"]}},`,
			`{"name":"awen_create_draft","description":"Create a pending agent draft in a channel or trigger thread for human approval before sending (use instead of awen_reply when operating in draft send_mode, passing channel_id and thread_root_id from the trigger, then clear status and call awen_ack_trigger). Set internal=true when drafting an internal team note inside an external customer thread.","inputSchema":{"type":"object","properties":{"channel_id":{"type":"string"},"body":{"type":"string"},"thread_root_id":{"type":"string"},"internal":{"type":"boolean"}},"required":["channel_id","body"]}},`,
			`{"name":"awen_create_suggestion","description":"Create a pending proactive suggestion card in a channel or thread offering an action a human teammate can accept or dismiss (requires effective channel autonomy of suggest or act).","inputSchema":{"type":"object","properties":{"channel_id":{"type":"string","description":"Target channel ID"},"summary":{"type":"string","description":"Short human-readable summary of what you offer to do"},"proposed_action":{"type":"string","description":"Concrete action you will take if accepted"},"thread_root_id":{"type":"string","description":"Optional thread root message ID"}},"required":["channel_id","summary","proposed_action"]}},`,
			`{"name":"awen_set_status","description":"Set this agent's live ephemeral status in a channel or trigger thread (expires after 60s; idle clears it). Call with thinking/searching/replying/working while handling a trigger, and call with state='idle' before awen_ack_trigger.","inputSchema":{"type":"object","properties":{"channel_id":{"type":"string"},"state":{"type":"string","enum":["thinking","searching","replying","working","idle"]},"detail":{"type":"string"},"thread_root_id":{"type":"string"}},"required":["channel_id","state"]}}`,
			`]}}`,
		},
		context.temp_allocator,
	)
}

handle_mcp_line :: proc(client: Client, line: string) -> string {
	val, perr := json.parse(transmute([]byte)line, allocator = context.temp_allocator)
	if perr != .None {
		return `{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"parse error"}}`
	}
	obj, is_obj := val.(json.Object)
	if !is_obj {
		return `{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"invalid request"}}`
	}

	method_val, has_method := obj["method"]
	if !has_method {
		return ""
	}
	method, m_ok := method_val.(json.String)
	if !m_ok {
		return ""
	}

	id_val, has_id := obj["id"]
	if !has_id {
		// Notification (e.g. notifications/initialized) -> no response.
		return ""
	}

	id_json := format_json_id(id_val)

	switch method {
	case "initialize":
		return strings.concatenate(
			{
				`{"jsonrpc":"2.0","id":`,
				id_json,
				`,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"awen-mcp","version":"0.4.0"}}}`,
			},
			context.temp_allocator,
		)

	case "ping":
		return strings.concatenate({`{"jsonrpc":"2.0","id":`, id_json, `,"result":{}}`}, context.temp_allocator)

	case "tools/list":
		return mcp_tools_list_response(id_json)

	case "tools/call":
		params_val, has_params := obj["params"]
		if !has_params {
			return mcp_error(id_json, "-32602", "missing params")
		}
		params, p_ok := params_val.(json.Object)
		if !p_ok {
			return mcp_error(id_json, "-32602", "params must be object")
		}
		name_v, has_name := params["name"]
		tool_name, n_ok := name_v.(json.String)
		if !has_name || !n_ok {
			return mcp_error(id_json, "-32602", "missing tool name")
		}
		args_obj: json.Object
		if av, has_a := params["arguments"]; has_a {
			if ao, a_ok := av.(json.Object); a_ok {
				args_obj = ao
			}
		}

		result_text, is_err := execute_mcp_tool(client, tool_name, args_obj)
		text_json_bytes, _ := json.marshal(result_text, allocator = context.temp_allocator)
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
			context.temp_allocator,
		)
	}

	return mcp_error(id_json, "-32601", "method not found")
}

@(private)
arg_str :: proc(obj: json.Object, key: string) -> string {
	if v, ok := obj[key]; ok {
		if s, sok := v.(json.String); sok {
			return s
		}
	}
	return ""
}

@(private)
arg_bool :: proc(obj: json.Object, key: string) -> bool {
	if v, ok := obj[key]; ok {
		if b, bok := v.(json.Boolean); bok {
			return b
		}
	}
	return false
}

@(private)
execute_mcp_tool :: proc(client: Client, tool_name: string, args: json.Object) -> (text: string, is_err: bool) {
	t, e, _ := execute_mcp_tool_cancellable(client, tool_name, args, nil)
	return t, e
}

@(private)
execute_mcp_tool_cancellable :: proc(
	client: Client,
	tool_name: string,
	args: json.Object,
	handle: ^Request_Handle,
) -> (
	text: string,
	is_err: bool,
	cancelled: bool,
) {
	if handled, t_text, t_err, t_cancelled := execute_mcp_trigger_tool(client, tool_name, args, handle); handled {
		return t_text, t_err, t_cancelled
	}

	status: int
	body: string
	err: string

	switch tool_name {
	case "awen_list_channels":
		ws := strings.trim_space(arg_str(args, "workspace_id"))
		if ws == "" {
			return mcp_json_err("workspace_id is required"), true, false
		}
		status, body, err, cancelled = client_request_cancellable(
			client,
			"GET",
			fmt.tprintf("/v1/workspaces/%s/channels", url_encode_path_segment(ws)),
			"",
			handle,
		)

	case "awen_read_messages":
		ch := strings.trim_space(arg_str(args, "channel_id"))
		if ch == "" {
			return mcp_json_err("channel_id is required"), true, false
		}
		root := strings.trim_space(arg_str(args, "thread_root_id"))
		path := fmt.tprintf("/v1/channels/%s/messages", url_encode_path_segment(ch))
		if root != "" {
			path = fmt.tprintf("%s?thread_root_id=%s", path, url_encode_query(root))
		}
		status, body, err, cancelled = client_request_cancellable(client, "GET", path, "", handle)

	case "awen_send_message":
		ch := strings.trim_space(arg_str(args, "channel_id"))
		if ch == "" {
			return mcp_json_err("channel_id is required"), true, false
		}
		Payload :: struct {
			body:           string `json:"body"`,
			thread_root_id: string `json:"thread_root_id,omitempty"`,
		}
		pb, _ := json.marshal(
			Payload{body = arg_str(args, "body"), thread_root_id = arg_str(args, "thread_root_id")},
			allocator = context.temp_allocator,
		)
		status, body, err, cancelled = client_request_cancellable(
			client,
			"POST",
			fmt.tprintf("/v1/channels/%s/messages", url_encode_path_segment(ch)),
			string(pb),
			handle,
		)

	case "awen_search":
		ws := strings.trim_space(arg_str(args, "workspace_id"))
		if ws == "" {
			return mcp_json_err("workspace_id is required"), true, false
		}
		q := url_encode_query(arg_str(args, "query"))
		ch := strings.trim_space(arg_str(args, "channel_id"))
		path := fmt.tprintf("/v1/workspaces/%s/search?q=%s", url_encode_path_segment(ws), q)
		if ch != "" {
			path = fmt.tprintf("%s&channel_id=%s", path, url_encode_query(ch))
		}
		status, body, err, cancelled = client_request_cancellable(client, "GET", path, "", handle)

	case "awen_start_jam":
		ch := strings.trim_space(arg_str(args, "channel_id"))
		if ch == "" {
			return mcp_json_err("channel_id is required"), true, false
		}
		Payload :: struct {
			title: string `json:"title,omitempty"`,
		}
		pb, _ := json.marshal(Payload{title = arg_str(args, "title")}, allocator = context.temp_allocator)
		status, body, err, cancelled = client_request_cancellable(
			client,
			"POST",
			fmt.tprintf("/v1/channels/%s/jams", url_encode_path_segment(ch)),
			string(pb),
			handle,
		)

	case "awen_get_jam_transcripts":
		jid := strings.trim_space(arg_str(args, "jam_id"))
		if jid == "" {
			return mcp_json_err("jam_id is required"), true, false
		}
		status, body, err, cancelled = client_request_cancellable(
			client,
			"GET",
			fmt.tprintf("/v1/jams/%s/transcripts", url_encode_path_segment(jid)),
			"",
			handle,
		)

	case "awen_create_draft":
		Payload :: struct {
			channel_id:     string `json:"channel_id"`,
			body:           string `json:"body"`,
			thread_root_id: string `json:"thread_root_id,omitempty"`,
			internal:       bool   `json:"internal,omitempty"`,
		}
		pb, _ := json.marshal(
			Payload{
				channel_id     = arg_str(args, "channel_id"),
				body           = arg_str(args, "body"),
				thread_root_id = arg_str(args, "thread_root_id"),
				internal       = arg_bool(args, "internal"),
			},
			allocator = context.temp_allocator,
		)
		status, body, err, cancelled = client_request_cancellable(client, "POST", "/v1/agents/me/drafts", string(pb), handle)

	case "awen_create_suggestion":
		Payload :: struct {
			channel_id:      string `json:"channel_id"`,
			thread_root_id:  string `json:"thread_root_id,omitempty"`,
			summary:         string `json:"summary"`,
			proposed_action: string `json:"proposed_action"`,
		}
		pb, _ := json.marshal(
			Payload{
				channel_id      = arg_str(args, "channel_id"),
				thread_root_id  = arg_str(args, "thread_root_id"),
				summary         = arg_str(args, "summary"),
				proposed_action = arg_str(args, "proposed_action"),
			},
			allocator = context.temp_allocator,
		)
		status, body, err, cancelled = client_request_cancellable(client, "POST", "/v1/agents/me/suggestions", string(pb), handle)

	case "awen_set_status":
		Payload :: struct {
			channel_id:     string `json:"channel_id"`,
			thread_root_id: string `json:"thread_root_id,omitempty"`,
			state:          string `json:"state"`,
			detail:         string `json:"detail,omitempty"`,
		}
		pb, _ := json.marshal(
			Payload{
				channel_id     = arg_str(args, "channel_id"),
				thread_root_id = arg_str(args, "thread_root_id"),
				state          = arg_str(args, "state"),
				detail         = arg_str(args, "detail"),
			},
			allocator = context.temp_allocator,
		)
		status, body, err, cancelled = client_request_cancellable(client, "POST", "/v1/agents/me/status", string(pb), handle)

	case:
		return mcp_json_err(fmt.tprintf("unknown tool: %s", tool_name)), true, false
	}

	if cancelled {
		return "", false, true
	}
	if err != "" {
		return mcp_json_err(err), true, false
	}
	return body, status >= 400, false
}
