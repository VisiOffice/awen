package client

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:httpclient"
import "awen:protocol"

AGENT_STATUS_DEFAULT_TTL_SECONDS :: i64(60)

Agent_Tool_Option :: struct {
	id:           string,
	label:        string,
	description:  string,
	default_safe: bool,
}

// Mirrors server DEFAULT_AGENT_ALLOWED_TOOLS (`server/store_agent_profiles.odin`).
DEFAULT_AGENT_ALLOWED_TOOLS :: [11]string{
	"read_messages",
	"search",
	"reply_in_thread",
	"react",
	"set_status",
	"create_draft",
	"create_suggestion",
	"search_pages",
	"read_page",
	"read_sync_transcript",
	"search_glossary",
}

// Full catalog of agent tools (safe defaults + opt-in tools), matching apps/web/src/lib/agents.ts.
AGENT_TOOL_OPTIONS :: [20]Agent_Tool_Option{
	{id = "read_messages", label = "Read messages", description = "Read channel history and threads", default_safe = true},
	{id = "search", label = "Search", description = "Search messages and Sync transcripts", default_safe = true},
	{id = "reply_in_thread", label = "Reply in thread", description = "Post replies inside an existing thread", default_safe = true},
	{id = "react", label = "React", description = "Add and remove emoji reactions", default_safe = true},
	{id = "set_status", label = "Set live status", description = "Broadcast ephemeral live status", default_safe = true},
	{id = "create_draft", label = "Create drafts", description = "Propose draft messages for approval", default_safe = true},
	{id = "create_suggestion", label = "Suggest actions", description = "Offer suggestion cards to accept or dismiss", default_safe = true},
	{id = "search_pages", label = "Search pages", description = "Search readable VisiWrite pages", default_safe = true},
	{id = "read_page", label = "Read pages", description = "Read readable VisiWrite pages", default_safe = true},
	{id = "read_sync_transcript", label = "Read Sync transcripts", description = "Read Sync meeting transcripts", default_safe = true},
	{id = "search_glossary", label = "Search glossary", description = "Look up team glossary terms in VisiWrite", default_safe = true},
	{id = "post_message", label = "Post messages", description = "Post top-level messages directly", default_safe = false},
	{id = "start_jam", label = "Start Syncs", description = "Start or join live Syncs in channels", default_safe = false},
	{id = "create_automation", label = "Create automations", description = "Create or modify recurring automations", default_safe = false},
	{id = "edit_page", label = "Edit pages", description = "Make sourced edits to VisiWrite pages", default_safe = false},
	{id = "create_page", label = "Create pages", description = "Create new VisiWrite pages", default_safe = false},
	{id = "page_history", label = "Page history", description = "Read a VisiWrite page's history", default_safe = false},
	{id = "undo_page_change", label = "Undo own edits", description = "Undo the agent's own VisiWrite edits", default_safe = false},
	{id = "save_glossary_term", label = "Save glossary terms", description = "Add or update sourced glossary terms in VisiWrite", default_safe = false},
	{id = "delete_glossary_term", label = "Delete glossary terms", description = "Remove incorrect glossary terms when requested", default_safe = false},
}

Presence_Full_Response :: struct {
	online_actor_ids: []string          `json:"online_actor_ids"`,
	away_actor_ids:   []string          `json:"away_actor_ids,omitempty"`,
	paused_agent_ids: []string          `json:"paused_agent_ids,omitempty"`,
	agent_clients:    map[string]string `json:"agent_clients,omitempty"`,
}

Agent_Create_Options :: struct {
	handle:       string,
	display_name: string,
	instructions: string,
	autonomy:     string, // "on_request" | "suggest" | "act"
	send_mode:    string, // "draft" | "direct"
	runtime:      string, // "hosted" | "external"
	model:        string,
}

Agent_Create_Full_Response :: struct {
	actor:   protocol.Actor         `json:"actor"`,
	token:   string                 `json:"token"`,
	profile: protocol.Agent_Profile `json:"profile"`,
}

Agent_Profile_Patch :: struct {
	has_instructions:       bool,
	instructions:           string,
	has_model:              bool,
	model:                  string, // empty string sends null (workspace default)
	has_autonomy:           bool,
	autonomy:               string,
	has_send_mode:          bool,
	send_mode:              string,
	has_runtime:            bool,
	runtime:                string,
	has_enabled:            bool,
	enabled:                bool,
	has_daily_turn_budget:  bool,
	daily_turn_budget_null: bool,
	daily_turn_budget:      i32,
	has_allowed_tools:      bool,
	allowed_tools_null:     bool, // true -> reset to safe default set (null)
	allowed_tools:          []string,
}

Draft_Send_Response :: struct {
	draft:   protocol.Agent_Draft `json:"draft"`,
	message: protocol.Message     `json:"message"`,
}

Suggestion_Accept_Response :: struct {
	suggestion: protocol.Agent_Suggestion     `json:"suggestion"`,
	trigger:    Maybe(protocol.Agent_Trigger) `json:"trigger,omitempty"`,
}

Automation_Create_Input :: struct {
	agent_actor_id: string,
	schedule:       string,
	timezone:       string,
	channel_id:     string,
	prompt:         string,
	enabled:        bool,
}

Automation_Patch_Input :: struct {
	has_schedule:   bool,
	schedule:       string,
	has_timezone:   bool,
	timezone:       string,
	has_channel_id: bool,
	channel_id:     string,
	has_prompt:     bool,
	prompt:         string,
	has_enabled:    bool,
	enabled:        bool,
}

Automation_Run_Response :: struct {
	automation: protocol.Agent_Automation `json:"automation"`,
	event:      protocol.Event            `json:"event"`,
}

format_agent_autonomy :: proc(autonomy: string) -> string {
	switch autonomy {
	case "on_request":
		return "Only when asked"
	case "suggest":
		return "Suggest"
	case "act":
		return "Act"
	}
	return autonomy if autonomy != "" else "Only when asked"
}

format_agent_send_mode :: proc(send_mode: string) -> string {
	switch send_mode {
	case "draft":
		return "Draft for approval"
	case "direct":
		return "Post directly"
	}
	return send_mode if send_mode != "" else "Draft for approval"
}

format_agent_runtime :: proc(runtime: string, client_name := "", allocator := context.temp_allocator) -> string {
	cn := strings.trim_space(client_name)
	if cn != "" {
		return fmt.aprintf("Runs on %s", cn, allocator = allocator)
	}
	switch runtime {
	case "hosted":
		return "Hosted runtime"
	case "external":
		return "External (MCP / CLI)"
	}
	return runtime if runtime != "" else "Hosted runtime"
}

format_agent_status_verb :: proc(state: string) -> string {
	switch state {
	case "thinking":
		return "thinking"
	case "searching":
		return "searching"
	case "replying":
		return "replying"
	case "working":
		return "working"
	}
	return state if state != "" else "working"
}

// Returns the first non-empty line of an agent's instructions, truncated to max_bytes.
get_agent_role_summary :: proc(instructions: string, max_bytes := 64, allocator := context.temp_allocator) -> string {
	if len(instructions) == 0 {
		return ""
	}
	rest := instructions
	for len(rest) > 0 {
		line := rest
		if nl := strings.index_byte(rest, '\n'); nl >= 0 {
			line = rest[:nl]
			rest = rest[nl + 1:]
		} else {
			rest = ""
		}
		trimmed := strings.trim_space(line)
		if len(trimmed) == 0 {
			continue
		}
		if len(trimmed) <= max_bytes {
			return strings.clone(trimmed, allocator)
		}
		cut := max_bytes
		for cut > 0 && (trimmed[cut] & 0xC0) == 0x80 {
			cut -= 1
		}
		return strings.concatenate({strings.trim_right_space(trimmed[:cut]), "…"}, allocator)
	}
	return ""
}

is_default_allowed_tool :: proc(tool_id: string) -> bool {
	for t in DEFAULT_AGENT_ALLOWED_TOOLS {
		if t == tool_id {
			return true
		}
	}
	return false
}

effective_agent_allowed_tools :: proc(prof: protocol.Agent_Profile, allocator := context.temp_allocator) -> []string {
	if custom, has_custom := prof.allowed_tools.?; has_custom {
		out := make([]string, len(custom), allocator)
		for t, i in custom {
			out[i] = strings.clone(t, allocator)
		}
		return out
	}
	out := make([]string, len(DEFAULT_AGENT_ALLOWED_TOOLS), allocator)
	for t, i in DEFAULT_AGENT_ALLOWED_TOOLS {
		out[i] = strings.clone(t, allocator)
	}
	return out
}

api_get_presence_full :: proc(
	c: ^API_Client,
	workspace_id: string,
	allocator := context.allocator,
) -> (
	res: Presence_Full_Response,
	err: string,
) {
	url := fmt.tprintf("%s/v1/workspaces/%s/presence", c.base_url, workspace_id)
	resp := httpclient.get(url, api_headers(c, workspace_override = workspace_id), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode presence"
	}
	return res, ""
}

api_create_agent_full :: proc(
	c: ^API_Client,
	workspace_id: string,
	opts: Agent_Create_Options,
	allocator := context.allocator,
) -> (
	res: Agent_Create_Full_Response,
	err: string,
) {
	Body :: struct {
		handle:       string `json:"handle"`,
		display_name: string `json:"display_name"`,
		instructions: string `json:"instructions,omitempty"`,
		autonomy:     string `json:"autonomy,omitempty"`,
		send_mode:    string `json:"send_mode,omitempty"`,
		runtime:      string `json:"runtime,omitempty"`,
		model:        string `json:"model,omitempty"`,
	}
	body := Body{
		handle       = opts.handle,
		display_name = opts.display_name,
		instructions = opts.instructions,
		autonomy     = opts.autonomy,
		send_mode    = opts.send_mode,
		runtime      = opts.runtime,
		model        = opts.model,
	}
	payload, _ := json.marshal(body, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/workspaces/%s/agents", c.base_url, workspace_id)
	resp := httpclient.post(url, string(payload), api_headers(c, workspace_override = workspace_id, has_body = true), 15, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode agent response"
	}
	return res, ""
}

api_get_agent_profile :: proc(
	c: ^API_Client,
	actor_id: string,
	allocator := context.allocator,
) -> (
	prof: protocol.Agent_Profile,
	err: string,
) {
	url := fmt.tprintf("%s/v1/agents/%s/profile", c.base_url, actor_id)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &prof, allocator = allocator); uerr != nil {
		return {}, "failed to decode agent profile"
	}
	return prof, ""
}

@(private = "file")
marshal_agent_profile_patch :: proc(patch: Agent_Profile_Patch, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, 256, allocator)
	strings.write_byte(&b, '{')
	first := true
	write_key := proc(b: ^strings.Builder, first: ^bool, key: string) {
		if !first^ {
			strings.write_byte(b, ',')
		}
		first^ = false
		fmt.sbprintf(b, `"%s":`, key)
	}
	if patch.has_instructions {
		write_key(&b, &first, "instructions")
		raw, _ := json.marshal(patch.instructions, allocator = context.temp_allocator)
		strings.write_string(&b, string(raw))
	}
	if patch.has_model {
		write_key(&b, &first, "model")
		trimmed := strings.trim_space(patch.model)
		if trimmed == "" {
			strings.write_string(&b, "null")
		} else {
			raw, _ := json.marshal(trimmed, allocator = context.temp_allocator)
			strings.write_string(&b, string(raw))
		}
	}
	if patch.has_autonomy {
		write_key(&b, &first, "autonomy")
		raw, _ := json.marshal(patch.autonomy, allocator = context.temp_allocator)
		strings.write_string(&b, string(raw))
	}
	if patch.has_send_mode {
		write_key(&b, &first, "send_mode")
		raw, _ := json.marshal(patch.send_mode, allocator = context.temp_allocator)
		strings.write_string(&b, string(raw))
	}
	if patch.has_runtime {
		write_key(&b, &first, "runtime")
		raw, _ := json.marshal(patch.runtime, allocator = context.temp_allocator)
		strings.write_string(&b, string(raw))
	}
	if patch.has_enabled {
		write_key(&b, &first, "enabled")
		strings.write_string(&b, patch.enabled ? "true" : "false")
	}
	if patch.has_daily_turn_budget {
		write_key(&b, &first, "daily_turn_budget")
		if patch.daily_turn_budget_null {
			strings.write_string(&b, "null")
		} else {
			fmt.sbprintf(&b, "%d", patch.daily_turn_budget)
		}
	}
	if patch.has_allowed_tools {
		write_key(&b, &first, "allowed_tools")
		if patch.allowed_tools_null {
			strings.write_string(&b, "null")
		} else {
			strings.write_byte(&b, '[')
			for tool, i in patch.allowed_tools {
				if i > 0 {
					strings.write_byte(&b, ',')
				}
				raw, _ := json.marshal(tool, allocator = context.temp_allocator)
				strings.write_string(&b, string(raw))
			}
			strings.write_byte(&b, ']')
		}
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

api_update_agent_profile :: proc(
	c: ^API_Client,
	actor_id: string,
	patch: Agent_Profile_Patch,
	allocator := context.allocator,
) -> (
	prof: protocol.Agent_Profile,
	err: string,
) {
	payload := marshal_agent_profile_patch(patch, context.temp_allocator)
	url := fmt.tprintf("%s/v1/agents/%s/profile", c.base_url, actor_id)
	resp := httpclient.patch(url, payload, api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &prof, allocator = allocator); uerr != nil {
		return {}, "failed to decode updated agent profile"
	}
	return prof, ""
}

api_list_channel_drafts :: proc(
	c: ^API_Client,
	channel_id: string,
	allocator := context.allocator,
) -> (
	drafts: []protocol.Agent_Draft,
	err: string,
) {
	url := fmt.tprintf("%s/v1/channels/%s/drafts", c.base_url, channel_id)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		drafts: []protocol.Agent_Draft `json:"drafts"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode channel drafts"
	}
	return w.drafts, ""
}

api_send_draft :: proc(
	c: ^API_Client,
	draft_id: string,
	body_override := "",
	has_body_override := false,
	allocator := context.allocator,
) -> (
	res: Draft_Send_Response,
	err: string,
) {
	payload := "{}"
	if has_body_override {
		Body :: struct {
			body: string `json:"body"`,
		}
		raw, _ := json.marshal(Body{body = body_override}, allocator = context.temp_allocator)
		payload = string(raw)
	}
	url := fmt.tprintf("%s/v1/drafts/%s/send", c.base_url, draft_id)
	resp := httpclient.post(url, payload, api_headers(c, has_body = true), 15, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode send draft response"
	}
	return res, ""
}

api_discard_draft :: proc(
	c: ^API_Client,
	draft_id: string,
	allocator := context.allocator,
) -> (
	draft: protocol.Agent_Draft,
	err: string,
) {
	url := fmt.tprintf("%s/v1/drafts/%s/discard", c.base_url, draft_id)
	resp := httpclient.post(url, "{}", api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &draft, allocator = allocator); uerr != nil {
		return {}, "failed to decode discard draft response"
	}
	return draft, ""
}

api_list_channel_suggestions :: proc(
	c: ^API_Client,
	channel_id: string,
	allocator := context.allocator,
) -> (
	items: []protocol.Agent_Suggestion,
	err: string,
) {
	url := fmt.tprintf("%s/v1/channels/%s/suggestions", c.base_url, channel_id)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		suggestions: []protocol.Agent_Suggestion `json:"suggestions"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode channel suggestions"
	}
	return w.suggestions, ""
}

api_accept_suggestion :: proc(
	c: ^API_Client,
	suggestion_id: string,
	allocator := context.allocator,
) -> (
	res: Suggestion_Accept_Response,
	err: string,
) {
	url := fmt.tprintf("%s/v1/suggestions/%s/accept", c.base_url, suggestion_id)
	resp := httpclient.post(url, "{}", api_headers(c, has_body = true), 15, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode accept suggestion response"
	}
	return res, ""
}

api_dismiss_suggestion :: proc(
	c: ^API_Client,
	suggestion_id: string,
	allocator := context.allocator,
) -> (
	sug: protocol.Agent_Suggestion,
	err: string,
) {
	url := fmt.tprintf("%s/v1/suggestions/%s/dismiss", c.base_url, suggestion_id)
	resp := httpclient.post(url, "{}", api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &sug, allocator = allocator); uerr != nil {
		return {}, "failed to decode dismiss suggestion response"
	}
	return sug, ""
}

api_list_channel_agent_statuses :: proc(
	c: ^API_Client,
	channel_id: string,
	allocator := context.allocator,
) -> (
	statuses: []protocol.Agent_Status,
	err: string,
) {
	url := fmt.tprintf("%s/v1/channels/%s/agent-statuses", c.base_url, channel_id)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		statuses: []protocol.Agent_Status `json:"statuses"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode agent statuses"
	}
	return w.statuses, ""
}

api_list_automations :: proc(
	c: ^API_Client,
	workspace_id: string,
	agent_actor_id := "",
	allocator := context.allocator,
) -> (
	items: []protocol.Agent_Automation,
	err: string,
) {
	url := fmt.tprintf("%s/v1/workspaces/%s/automations", c.base_url, workspace_id)
	if agent_actor_id != "" {
		url = fmt.tprintf("%s?agent_actor_id=%s", url, protocol.form_url_encode(agent_actor_id, context.temp_allocator))
	}
	resp := httpclient.get(url, api_headers(c, workspace_override = workspace_id), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		automations: []protocol.Agent_Automation `json:"automations"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode automations"
	}
	return w.automations, ""
}

api_create_automation :: proc(
	c: ^API_Client,
	workspace_id: string,
	input: Automation_Create_Input,
	allocator := context.allocator,
) -> (
	auto: protocol.Agent_Automation,
	err: string,
) {
	Body :: struct {
		agent_actor_id: string `json:"agent_actor_id"`,
		schedule:       string `json:"schedule"`,
		timezone:       string `json:"timezone"`,
		channel_id:     string `json:"channel_id"`,
		prompt:         string `json:"prompt"`,
		enabled:        bool   `json:"enabled"`,
	}
	payload, _ := json.marshal(
		Body{
			agent_actor_id = input.agent_actor_id,
			schedule       = input.schedule,
			timezone       = input.timezone != "" ? input.timezone : "UTC",
			channel_id     = input.channel_id,
			prompt         = input.prompt,
			enabled        = input.enabled,
		},
		allocator = context.temp_allocator,
	)
	url := fmt.tprintf("%s/v1/workspaces/%s/automations", c.base_url, workspace_id)
	resp := httpclient.post(url, string(payload), api_headers(c, workspace_override = workspace_id, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &auto, allocator = allocator); uerr != nil {
		return {}, "failed to decode automation"
	}
	return auto, ""
}

api_update_automation :: proc(
	c: ^API_Client,
	automation_id: string,
	patch: Automation_Patch_Input,
	allocator := context.allocator,
) -> (
	auto: protocol.Agent_Automation,
	err: string,
) {
	b := strings.builder_make(0, 192, context.temp_allocator)
	strings.write_byte(&b, '{')
	first := true
	write_key := proc(b: ^strings.Builder, first: ^bool, key: string) {
		if !first^ {
			strings.write_byte(b, ',')
		}
		first^ = false
		fmt.sbprintf(b, `"%s":`, key)
	}
	if patch.has_schedule {
		write_key(&b, &first, "schedule")
		raw, _ := json.marshal(patch.schedule, allocator = context.temp_allocator)
		strings.write_string(&b, string(raw))
	}
	if patch.has_timezone {
		write_key(&b, &first, "timezone")
		raw, _ := json.marshal(patch.timezone, allocator = context.temp_allocator)
		strings.write_string(&b, string(raw))
	}
	if patch.has_channel_id {
		write_key(&b, &first, "channel_id")
		raw, _ := json.marshal(patch.channel_id, allocator = context.temp_allocator)
		strings.write_string(&b, string(raw))
	}
	if patch.has_prompt {
		write_key(&b, &first, "prompt")
		raw, _ := json.marshal(patch.prompt, allocator = context.temp_allocator)
		strings.write_string(&b, string(raw))
	}
	if patch.has_enabled {
		write_key(&b, &first, "enabled")
		strings.write_string(&b, patch.enabled ? "true" : "false")
	}
	strings.write_byte(&b, '}')
	url := fmt.tprintf("%s/v1/automations/%s", c.base_url, automation_id)
	resp := httpclient.patch(url, strings.to_string(b), api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &auto, allocator = allocator); uerr != nil {
		return {}, "failed to decode updated automation"
	}
	return auto, ""
}

api_delete_automation :: proc(c: ^API_Client, automation_id: string) -> string {
	url := fmt.tprintf("%s/v1/automations/%s", c.base_url, automation_id)
	resp := httpclient.del(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_run_automation_now :: proc(
	c: ^API_Client,
	automation_id: string,
	allocator := context.allocator,
) -> (
	res: Automation_Run_Response,
	err: string,
) {
	url := fmt.tprintf("%s/v1/automations/%s/run", c.base_url, automation_id)
	resp := httpclient.post(url, "{}", api_headers(c, has_body = true), 15, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode run automation response"
	}
	return res, ""
}

// --- Memory management helpers for agent models ---

@(private = "file")
clone_non_empty :: proc(s: string, allocator := context.allocator) -> string {
	return strings.clone(s, allocator) if len(s) > 0 else ""
}

@(private = "file")
free_non_empty :: proc(s: string, allocator := context.allocator) {
	if len(s) > 0 {
		delete(s, allocator)
	}
}

clone_agent_status :: proc(s: protocol.Agent_Status, allocator := context.allocator) -> protocol.Agent_Status {
	return protocol.Agent_Status{
		actor_id       = clone_non_empty(s.actor_id, allocator),
		channel_id     = clone_non_empty(s.channel_id, allocator),
		thread_root_id = clone_non_empty(s.thread_root_id, allocator),
		state          = clone_non_empty(s.state, allocator),
		detail         = clone_non_empty(s.detail, allocator),
		updated_at     = s.updated_at,
		expires_at     = s.expires_at,
	}
}

free_agent_status :: proc(s: protocol.Agent_Status, allocator := context.allocator) {
	free_non_empty(s.actor_id, allocator)
	free_non_empty(s.channel_id, allocator)
	free_non_empty(s.thread_root_id, allocator)
	free_non_empty(s.state, allocator)
	free_non_empty(s.detail, allocator)
}

clone_agent_profile :: proc(p: protocol.Agent_Profile, allocator := context.allocator) -> protocol.Agent_Profile {
	out := protocol.Agent_Profile{
		actor_id          = clone_non_empty(p.actor_id, allocator),
		workspace_id      = clone_non_empty(p.workspace_id, allocator),
		instructions      = clone_non_empty(p.instructions, allocator),
		model             = clone_non_empty(p.model, allocator),
		autonomy          = clone_non_empty(p.autonomy, allocator),
		send_mode         = clone_non_empty(p.send_mode, allocator),
		runtime           = clone_non_empty(p.runtime, allocator),
		enabled           = p.enabled,
		daily_turn_budget = p.daily_turn_budget,
		created_at        = p.created_at,
		updated_at        = p.updated_at,
		client_name       = clone_non_empty(p.client_name, allocator),
	}
	if custom, ok := p.allowed_tools.?; ok {
		tools := make([]string, len(custom), allocator)
		for t, i in custom {
			tools[i] = clone_non_empty(t, allocator)
		}
		out.allowed_tools = tools
	}
	if acc_id, ok := p.accounts_agent_id.?; ok {
		out.accounts_agent_id = clone_non_empty(acc_id, allocator)
	}
	return out
}

free_agent_profile :: proc(p: protocol.Agent_Profile, allocator := context.allocator) {
	free_non_empty(p.actor_id, allocator)
	free_non_empty(p.workspace_id, allocator)
	free_non_empty(p.instructions, allocator)
	free_non_empty(p.model, allocator)
	free_non_empty(p.autonomy, allocator)
	free_non_empty(p.send_mode, allocator)
	free_non_empty(p.runtime, allocator)
	free_non_empty(p.client_name, allocator)
	if custom, ok := p.allowed_tools.?; ok {
		for t in custom {
			free_non_empty(t, allocator)
		}
		delete(custom, allocator)
	}
	if acc_id, ok := p.accounts_agent_id.?; ok {
		free_non_empty(acc_id, allocator)
	}
}

clone_agent_automation :: proc(a: protocol.Agent_Automation, allocator := context.allocator) -> protocol.Agent_Automation {
	return protocol.Agent_Automation{
		id             = clone_non_empty(a.id, allocator),
		workspace_id   = clone_non_empty(a.workspace_id, allocator),
		agent_actor_id = clone_non_empty(a.agent_actor_id, allocator),
		schedule       = clone_non_empty(a.schedule, allocator),
		timezone       = clone_non_empty(a.timezone, allocator),
		channel_id     = clone_non_empty(a.channel_id, allocator),
		prompt         = clone_non_empty(a.prompt, allocator),
		enabled        = a.enabled,
		next_run_at    = a.next_run_at,
		last_run_at    = a.last_run_at,
		last_result    = clone_non_empty(a.last_result, allocator),
		created_by     = clone_non_empty(a.created_by, allocator),
		created_at     = a.created_at,
		updated_at     = a.updated_at,
	}
}

free_agent_automation :: proc(a: protocol.Agent_Automation, allocator := context.allocator) {
	free_non_empty(a.id, allocator)
	free_non_empty(a.workspace_id, allocator)
	free_non_empty(a.agent_actor_id, allocator)
	free_non_empty(a.schedule, allocator)
	free_non_empty(a.timezone, allocator)
	free_non_empty(a.channel_id, allocator)
	free_non_empty(a.prompt, allocator)
	free_non_empty(a.last_result, allocator)
	free_non_empty(a.created_by, allocator)
}

clone_agent_draft :: proc(d: protocol.Agent_Draft, allocator := context.allocator) -> protocol.Agent_Draft {
	return protocol.Agent_Draft{
		id                = clone_non_empty(d.id, allocator),
		workspace_id      = clone_non_empty(d.workspace_id, allocator),
		channel_id        = clone_non_empty(d.channel_id, allocator),
		thread_root_id    = clone_non_empty(d.thread_root_id, allocator),
		agent_actor_id    = clone_non_empty(d.agent_actor_id, allocator),
		body              = clone_non_empty(d.body, allocator),
		state             = clone_non_empty(d.state, allocator),
		delivery_mode     = clone_non_empty(d.delivery_mode, allocator),
		external_ref      = clone_non_empty(d.external_ref, allocator),
		internal          = d.internal,
		edited            = d.edited,
		delivery_error    = clone_non_empty(d.delivery_error, allocator),
		void_reason       = clone_non_empty(d.void_reason, allocator),
		sending_timed_out = d.sending_timed_out,
		resolved_by       = clone_non_empty(d.resolved_by, allocator),
		resolved_at       = d.resolved_at,
		message_id        = clone_non_empty(d.message_id, allocator),
		created_at        = d.created_at,
	}
}

free_agent_draft :: proc(d: protocol.Agent_Draft, allocator := context.allocator) {
	free_non_empty(d.id, allocator)
	free_non_empty(d.workspace_id, allocator)
	free_non_empty(d.channel_id, allocator)
	free_non_empty(d.thread_root_id, allocator)
	free_non_empty(d.agent_actor_id, allocator)
	free_non_empty(d.body, allocator)
	free_non_empty(d.state, allocator)
	free_non_empty(d.delivery_mode, allocator)
	free_non_empty(d.external_ref, allocator)
	free_non_empty(d.delivery_error, allocator)
	free_non_empty(d.void_reason, allocator)
	free_non_empty(d.resolved_by, allocator)
	free_non_empty(d.message_id, allocator)
}

is_draft_visible :: proc(state: string) -> bool {
	return state == "pending" || state == "sending" || state == "failed"
}

clone_agent_suggestion :: proc(s: protocol.Agent_Suggestion, allocator := context.allocator) -> protocol.Agent_Suggestion {
	return protocol.Agent_Suggestion{
		id              = clone_non_empty(s.id, allocator),
		workspace_id    = clone_non_empty(s.workspace_id, allocator),
		channel_id      = clone_non_empty(s.channel_id, allocator),
		thread_root_id  = clone_non_empty(s.thread_root_id, allocator),
		agent_actor_id  = clone_non_empty(s.agent_actor_id, allocator),
		summary         = clone_non_empty(s.summary, allocator),
		proposed_action = clone_non_empty(s.proposed_action, allocator),
		state           = clone_non_empty(s.state, allocator),
		resolved_by     = clone_non_empty(s.resolved_by, allocator),
		resolved_at     = s.resolved_at,
		created_at      = s.created_at,
		expires_at      = s.expires_at,
	}
}

free_agent_suggestion :: proc(s: protocol.Agent_Suggestion, allocator := context.allocator) {
	free_non_empty(s.id, allocator)
	free_non_empty(s.workspace_id, allocator)
	free_non_empty(s.channel_id, allocator)
	free_non_empty(s.thread_root_id, allocator)
	free_non_empty(s.agent_actor_id, allocator)
	free_non_empty(s.summary, allocator)
	free_non_empty(s.proposed_action, allocator)
	free_non_empty(s.state, allocator)
	free_non_empty(s.resolved_by, allocator)
}

free_presence_full_response :: proc(res: ^Presence_Full_Response, allocator := context.allocator) {
	for id in res.online_actor_ids {
		free_non_empty(id, allocator)
	}
	delete(res.online_actor_ids, allocator)
	res.online_actor_ids = nil

	for id in res.away_actor_ids {
		free_non_empty(id, allocator)
	}
	delete(res.away_actor_ids, allocator)
	res.away_actor_ids = nil

	for id in res.paused_agent_ids {
		free_non_empty(id, allocator)
	}
	delete(res.paused_agent_ids, allocator)
	res.paused_agent_ids = nil

	for k, v in res.agent_clients {
		free_non_empty(k, allocator)
		free_non_empty(v, allocator)
	}
	delete(res.agent_clients)
	res.agent_clients = nil
}

@(private)
delete_owned_str_key_bool :: proc(m: ^map[string]bool, target: string) {
	for k in m {
		if k == target {
			old_k := k
			delete_key(m, target)
			free_non_empty(old_k)
			return
		}
	}
}

@(private)
delete_owned_str_key_str :: proc(m: ^map[string]string, target: string) {
	for k, v in m {
		if k == target {
			old_k := k
			old_v := v
			delete_key(m, target)
			free_non_empty(old_k)
			free_non_empty(old_v)
			return
		}
	}
}

@(private)
clear_agent_state_locked :: proc(st: ^Client_State) {
	for k, p in st.agent_profiles_by_id {
		free_agent_profile(p)
		free_non_empty(k)
	}
	clear(&st.agent_profiles_by_id)

	for k in st.paused_agent_ids {
		free_non_empty(k)
	}
	clear(&st.paused_agent_ids)

	for k, v in st.agent_clients_by_id {
		free_non_empty(k)
		free_non_empty(v)
	}
	clear(&st.agent_clients_by_id)

	for k, list in st.agent_statuses_by_channel {
		for s in list {
			free_agent_status(s)
		}
		delete(list)
		free_non_empty(k)
	}
	clear(&st.agent_statuses_by_channel)

	for k, list in st.drafts_by_channel {
		for d in list {
			free_agent_draft(d)
		}
		delete(list)
		free_non_empty(k)
	}
	clear(&st.drafts_by_channel)

	for k, list in st.suggestions_by_channel {
		for s in list {
			free_agent_suggestion(s)
		}
		delete(list)
		free_non_empty(k)
	}
	clear(&st.suggestions_by_channel)
}

// Clears live status, external client name, and paused flag for a revoked actor (caller holds st.mu).
state_clear_revoked_agent_locked :: proc(st: ^Client_State, actor_id: string) {
	if actor_id == "" {
		return
	}
	_ = purge_agent_statuses_for_actor_locked(st, actor_id)
	delete_owned_str_key_str(&st.agent_clients_by_id, actor_id)
	delete_owned_str_key_bool(&st.paused_agent_ids, actor_id)
	if prof, has := st.agent_profiles_by_id[actor_id]; has {
		if prof.client_name != "" {
			free_non_empty(prof.client_name)
			prof.client_name = ""
			st.agent_profiles_by_id[actor_id] = prof
		}
	}
}

// --- Client_State helpers for agent statuses, drafts, suggestions, profiles ---

// Returns active (non-expired, non-idle) agent statuses for `channel_id` (optionally filtered by `thread_root_id`;
// pass `filter_thread = true` to match exact `thread_root_id`, or `false` to return all statuses in the channel).
state_active_agent_statuses :: proc(
	st: ^Client_State,
	channel_id: string,
	thread_root_id := "",
	filter_thread := true,
	now_unix: i64 = 0,
	allocator := context.temp_allocator,
) -> []protocol.Agent_Status {
	now := now_unix if now_unix > 0 else protocol.now_unix()
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)

	list, ok := st.agent_statuses_by_channel[channel_id]
	if !ok || len(list) == 0 {
		return nil
	}

	pruned := false
	for i := len(list) - 1; i >= 0; i -= 1 {
		s := list[i]
		if s.state == "" || s.state == "idle" || (s.expires_at > 0 && s.expires_at <= now) || st.paused_agent_ids[s.actor_id] {
			free_agent_status(s)
			ordered_remove(&list, i)
			pruned = true
		}
	}
	if pruned {
		st.agent_statuses_by_channel[channel_id] = list
		bump_version_locked(st)
	}

	out := make([dynamic]protocol.Agent_Status, 0, len(list), allocator)
	for s in list {
		if filter_thread && s.thread_root_id != thread_root_id {
			continue
		}
		append(&out, clone_agent_status(s, allocator))
	}
	return out[:]
}

// Prunes expired or paused agent statuses across all channels. Returns true if any entry changed.
state_prune_expired_agent_statuses :: proc(st: ^Client_State, now_unix: i64 = 0) -> bool {
	now := now_unix if now_unix > 0 else protocol.now_unix()
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)

	pruned := false
	for _, &list in st.agent_statuses_by_channel {
		for i := len(list) - 1; i >= 0; i -= 1 {
			s := list[i]
			if s.state == "" || s.state == "idle" || (s.expires_at > 0 && s.expires_at <= now) || st.paused_agent_ids[s.actor_id] {
				free_agent_status(s)
				ordered_remove(&list, i)
				pruned = true
			}
		}
	}
	if pruned {
		bump_version_locked(st)
	}
	return pruned
}

// Returns whether an agent currently has any non-expired, non-idle live status in `channel_id`
// (or across all channels if `channel_id == ""`). Returned strings are cloned into `allocator`.
state_agent_live_status :: proc(
	st: ^Client_State,
	actor_id: string,
	channel_id := "",
	now_unix: i64 = 0,
	allocator := context.temp_allocator,
) -> (
	status: protocol.Agent_Status,
	ok: bool,
) {
	now := now_unix if now_unix > 0 else protocol.now_unix()
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	s, found := agent_live_status_locked(st, actor_id, channel_id, now)
	if !found {
		return {}, false
	}
	return clone_agent_status(s, allocator), true
}

agent_live_status_locked :: proc(
	st: ^Client_State,
	actor_id: string,
	channel_id := "",
	now_unix: i64 = 0,
) -> (
	status: protocol.Agent_Status,
	ok: bool,
) {
	if actor_id == "" || st.paused_agent_ids[actor_id] {
		return {}, false
	}
	now := now_unix if now_unix > 0 else protocol.now_unix()
	if channel_id != "" {
		if list, has := st.agent_statuses_by_channel[channel_id]; has {
			for s in list {
				if s.actor_id == actor_id && s.state != "" && s.state != "idle" && (s.expires_at == 0 || s.expires_at > now) {
					return s, true
				}
			}
		}
		return {}, false
	}
	for _, list in st.agent_statuses_by_channel {
		for s in list {
			if s.actor_id == actor_id && s.state != "" && s.state != "idle" && (s.expires_at == 0 || s.expires_at > now) {
				return s, true
			}
		}
	}
	return {}, false
}

@(private)
upsert_agent_status_locked :: proc(st: ^Client_State, status: protocol.Agent_Status) -> bool {
	if status.channel_id == "" || status.actor_id == "" || status.state == "" {
		return false
	}
	list, has := st.agent_statuses_by_channel[status.channel_id]
	if status.state == "idle" {
		if !has {
			return false
		}
		removed := false
		for i := len(list) - 1; i >= 0; i -= 1 {
			if list[i].actor_id == status.actor_id && list[i].thread_root_id == status.thread_root_id {
				free_agent_status(list[i])
				ordered_remove(&list, i)
				removed = true
			}
		}
		if removed {
			st.agent_statuses_by_channel[status.channel_id] = list
		}
		return removed
	}

	if !has {
		list = make([dynamic]protocol.Agent_Status)
	}
	cloned := clone_agent_status(status)
	if cloned.expires_at <= 0 {
		base := cloned.updated_at if cloned.updated_at > 0 else protocol.now_unix()
		cloned.expires_at = base + AGENT_STATUS_DEFAULT_TTL_SECONDS
	}
	replaced := false
	for &existing in list {
		if existing.actor_id == cloned.actor_id && existing.thread_root_id == cloned.thread_root_id {
			free_agent_status(existing)
			existing = cloned
			replaced = true
			break
		}
	}
	if !replaced {
		append(&list, cloned)
	}
	if !has {
		st.agent_statuses_by_channel[strings.clone(status.channel_id)] = list
	} else {
		st.agent_statuses_by_channel[status.channel_id] = list
	}
	return true
}

@(private)
purge_agent_statuses_for_actor_locked :: proc(st: ^Client_State, actor_id: string) -> bool {
	if actor_id == "" {
		return false
	}
	removed := false
	for _, &list in st.agent_statuses_by_channel {
		for i := len(list) - 1; i >= 0; i -= 1 {
			if list[i].actor_id == actor_id {
				free_agent_status(list[i])
				ordered_remove(&list, i)
				removed = true
			}
		}
	}
	return removed
}

@(private)
upsert_channel_draft_locked :: proc(st: ^Client_State, draft: protocol.Agent_Draft) -> bool {
	if draft.id == "" || draft.channel_id == "" {
		return false
	}
	if !is_draft_visible(draft.state) {
		return remove_channel_draft_locked(st, draft.channel_id, draft.id)
	}
	list, has := st.drafts_by_channel[draft.channel_id]
	if !has {
		list = make([dynamic]protocol.Agent_Draft)
	}
	owned := clone_agent_draft(draft)
	found := false
	for &existing in list {
		if existing.id == owned.id {
			free_agent_draft(existing)
			existing = owned
			found = true
			break
		}
	}
	if !found {
		append(&list, owned)
	}
	slice.sort_by(list[:], proc(a, b: protocol.Agent_Draft) -> bool {
		if a.created_at != b.created_at {
			return a.created_at < b.created_at
		}
		return a.id < b.id
	})
	if !has {
		st.drafts_by_channel[strings.clone(draft.channel_id)] = list
	} else {
		st.drafts_by_channel[draft.channel_id] = list
	}
	return true
}

@(private)
remove_channel_draft_locked :: proc(st: ^Client_State, channel_id, draft_id: string) -> bool {
	if draft_id == "" {
		return false
	}
	if channel_id != "" {
		if list, has := st.drafts_by_channel[channel_id]; has {
			for d, idx in list {
				if d.id == draft_id {
					free_agent_draft(d)
					ordered_remove(&list, idx)
					st.drafts_by_channel[channel_id] = list
					return true
				}
			}
		}
		return false
	}
	for _, &list in st.drafts_by_channel {
		for d, idx in list {
			if d.id == draft_id {
				free_agent_draft(d)
				ordered_remove(&list, idx)
				return true
			}
		}
	}
	return false
}

@(private)
upsert_channel_suggestion_locked :: proc(st: ^Client_State, sug: protocol.Agent_Suggestion) -> bool {
	if sug.id == "" || sug.channel_id == "" || sug.state != "pending" {
		return false
	}
	list, has := st.suggestions_by_channel[sug.channel_id]
	if !has {
		list = make([dynamic]protocol.Agent_Suggestion)
	}
	owned := clone_agent_suggestion(sug)
	found := false
	for &existing in list {
		if existing.id == owned.id {
			free_agent_suggestion(existing)
			existing = owned
			found = true
			break
		}
	}
	if !found {
		append(&list, owned)
	}
	slice.sort_by(list[:], proc(a, b: protocol.Agent_Suggestion) -> bool {
		if a.created_at != b.created_at {
			return a.created_at < b.created_at
		}
		return a.id < b.id
	})
	if !has {
		st.suggestions_by_channel[strings.clone(sug.channel_id)] = list
	} else {
		st.suggestions_by_channel[sug.channel_id] = list
	}
	return true
}

@(private)
remove_channel_suggestion_locked :: proc(st: ^Client_State, channel_id, suggestion_id: string) -> bool {
	if suggestion_id == "" {
		return false
	}
	if channel_id != "" {
		if list, has := st.suggestions_by_channel[channel_id]; has {
			for s, idx in list {
				if s.id == suggestion_id {
					free_agent_suggestion(s)
					ordered_remove(&list, idx)
					st.suggestions_by_channel[channel_id] = list
					return true
				}
			}
		}
		return false
	}
	for _, &list in st.suggestions_by_channel {
		for s, idx in list {
			if s.id == suggestion_id {
				free_agent_suggestion(s)
				ordered_remove(&list, idx)
				return true
			}
		}
	}
	return false
}

// Updates the cached agent profile & paused flag cleanly from REST responses or WS events.
state_set_agent_profile :: proc(st: ^Client_State, prof: protocol.Agent_Profile) {
	if prof.actor_id == "" {
		return
	}
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	set_agent_profile_locked(st, prof)
	bump_version_locked(st)
}

@(private)
set_agent_profile_locked :: proc(st: ^Client_State, prof: protocol.Agent_Profile) {
	if prof.actor_id == "" {
		return
	}
	owned := clone_agent_profile(prof)
	if old, exists := st.agent_profiles_by_id[prof.actor_id]; exists {
		free_agent_profile(old)
		st.agent_profiles_by_id[prof.actor_id] = owned
	} else {
		st.agent_profiles_by_id[strings.clone(prof.actor_id)] = owned
	}
	if prof.client_name != "" {
		if old_cn, exists := st.agent_clients_by_id[prof.actor_id]; exists {
			free_non_empty(old_cn)
			st.agent_clients_by_id[prof.actor_id] = strings.clone(prof.client_name)
		} else {
			st.agent_clients_by_id[strings.clone(prof.actor_id)] = strings.clone(prof.client_name)
		}
	}
	if prof.enabled {
		delete_owned_str_key_bool(&st.paused_agent_ids, prof.actor_id)
	} else {
		if !(prof.actor_id in st.paused_agent_ids) {
			st.paused_agent_ids[strings.clone(prof.actor_id)] = true
		}
		_ = purge_agent_statuses_for_actor_locked(st, prof.actor_id)
	}
}

state_upsert_draft :: proc(st: ^Client_State, draft: protocol.Agent_Draft) {
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	if upsert_channel_draft_locked(st, draft) {
		bump_version_locked(st)
	}
}

state_remove_draft :: proc(st: ^Client_State, channel_id, draft_id: string) {
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	if remove_channel_draft_locked(st, channel_id, draft_id) {
		bump_version_locked(st)
	}
}

state_remove_suggestion :: proc(st: ^Client_State, channel_id, suggestion_id: string) {
	sync.mutex_lock(&st.mu)
	defer sync.mutex_unlock(&st.mu)
	if remove_channel_suggestion_locked(st, channel_id, suggestion_id) {
		bump_version_locked(st)
	}
}
