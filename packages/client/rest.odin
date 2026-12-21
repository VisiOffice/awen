package client

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

import "awen:httpclient"
import "awen:protocol"

API_Client :: struct {
	base_url:     string,
	token:        string,
	workspace_id: string,
}

Health_Response :: struct {
	ok:        bool   `json:"ok"`,
	service:   string `json:"service"`,
	version:   string `json:"version"`,
	auth_mode: string `json:"auth_mode"`,
}

Native_Exchange_Response :: struct {
	device_token:    string               `json:"device_token"`,
	device_token_id: string               `json:"device_token_id"`,
	user:            protocol.User        `json:"user"`,
	workspaces:      []protocol.Workspace `json:"workspaces"`,
}

Me_Response :: struct {
	actor:      protocol.Actor       `json:"actor"`,
	workspace:  protocol.Workspace   `json:"workspace"`,
	workspaces: []protocol.Workspace `json:"workspaces"`,
}

Upload_Response :: struct {
	attachment:   protocol.Attachment `json:"attachment"`,
	upload_url:   string              `json:"upload_url"`,
	download_url: string              `json:"download_url"`,
}

Active_Jam_Response :: struct {
	active: bool         `json:"active"`,
	jam:    protocol.Jam `json:"jam"`,
}

Jam_Join_Response :: struct {
	jam:         protocol.Jam `json:"jam"`,
	livekit_url: string       `json:"livekit_url"`,
	token:       string       `json:"token"`,
}

api_client_init :: proc(base_url, token: string, workspace_id := "", allocator := context.allocator) -> API_Client {
	return API_Client{
		base_url     = strings.clone(strings.trim_right(base_url, "/"), allocator),
		token        = strings.clone(token, allocator),
		workspace_id = strings.clone(workspace_id, allocator),
	}
}

api_client_destroy :: proc(c: ^API_Client) {
	delete(c.base_url)
	delete(c.token)
	delete(c.workspace_id)
	c^ = {}
}

api_client_set_workspace :: proc(c: ^API_Client, workspace_id: string, allocator := context.allocator) {
	delete(c.workspace_id)
	c.workspace_id = strings.clone(workspace_id, allocator)
}

// Builds the system-browser OIDC login URL for native desktop/mobile apps.
native_login_url :: proc(base_url: string, callback_uri := "awen://auth/callback", allocator := context.temp_allocator) -> string {
	clean := strings.trim_right(base_url, "/")
	return fmt.aprintf(
		"%s/auth/login?client=native&native_redirect=%s",
		clean,
		protocol.form_url_encode(callback_uri, context.temp_allocator),
		allocator = allocator,
	)
}

// Extracts the one-time handoff `code` from an `awen://auth/callback?code=...`
// or RFC 8252 loopback `http://127.0.0.1:<port>/auth/callback?code=...` URL.
parse_auth_callback_code :: proc(callback_url: string, allocator := context.temp_allocator) -> (code: string, ok: bool) {
	is_scheme := strings.has_prefix(callback_url, "awen://")
	is_loopback := strings.has_prefix(callback_url, "http://127.0.0.1") || strings.has_prefix(callback_url, "http://localhost")
	if !is_scheme && !is_loopback {
		return "", false
	}
	q_idx := strings.index_byte(callback_url, '?')
	if q_idx < 0 || q_idx + 1 >= len(callback_url) {
		return "", false
	}
	query := callback_url[q_idx + 1:]
	if hash_idx := strings.index_byte(query, '#'); hash_idx >= 0 {
		query = query[:hash_idx]
	}
	pairs := strings.split(query, "&", context.temp_allocator)
	for p in pairs {
		eq := strings.index_byte(p, '=')
		if eq <= 0 {
			continue
		}
		k := p[:eq]
		if k == "code" {
			v := p[eq + 1:]
			if v != "" {
				return strings.clone(v, allocator), true
			}
		}
	}
	return "", false
}

@(private)
api_headers :: proc(c: ^API_Client, workspace_override := "", authenticated := true, has_body := false) -> []string {
	hdrs := make([dynamic]string, 0, 4, context.temp_allocator)
	append(&hdrs, "Accept: application/json")
	if has_body {
		append(&hdrs, "Content-Type: application/json")
	}
	if authenticated && c.token != "" {
		append(&hdrs, fmt.tprintf("Authorization: Bearer %s", c.token))
	}
	ws := workspace_override if workspace_override != "" else c.workspace_id
	if ws != "" {
		append(&hdrs, fmt.tprintf("X-Awen-Workspace: %s", ws))
	}
	return hdrs[:]
}

// Set when the server answers 401: the device token was revoked (sign-out in another
// app, back-channel logout from Accounts, an admin removing the person) or expired.
// The app polls take_unauthorized() and shows its signed-out screen.
@(private)
g_unauthorized: bool

mark_unauthorized :: proc() {
	sync.atomic_store(&g_unauthorized, true)
}

take_unauthorized :: proc() -> bool {
	return sync.atomic_exchange(&g_unauthorized, false)
}

@(private)
api_error_message :: proc(resp: httpclient.Response, allocator := context.temp_allocator) -> string {
	if resp.status == 401 {
		mark_unauthorized()
	}
	if resp.err != "" {
		return strings.clone(resp.err, allocator)
	}
	Err_Env :: struct {
		error: string `json:"error"`,
	}
	env: Err_Env
	if json.unmarshal(transmute([]byte)resp.body, &env, allocator = context.temp_allocator) == nil && env.error != "" {
		return fmt.aprintf("HTTP %d: %s", resp.status, env.error, allocator = allocator)
	}
	return fmt.aprintf("HTTP %d", resp.status, allocator = allocator)
}

// Signs this device out on the server (revokes its device token) and returns the
// Accounts sign-out URL to open in the browser, which ends the Accounts session too.
api_logout :: proc(c: ^API_Client, allocator := context.allocator) -> (signout_url: string, err: string) {
	url := fmt.tprintf("%s/auth/logout", c.base_url)
	resp := httpclient.post(url, "{}", api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		if resp.status == 401 {
			return "", "" // already signed out on the server
		}
		return "", api_error_message(resp, allocator)
	}
	Logout_Resp :: struct {
		signout_url: string `json:"signout_url"`,
	}
	r: Logout_Resp
	if uerr := json.unmarshal(transmute([]byte)resp.body, &r, allocator = context.temp_allocator); uerr != nil {
		return "", "failed to decode logout response"
	}
	return strings.clone(r.signout_url, allocator), ""
}

api_health :: proc(c: ^API_Client, allocator := context.temp_allocator) -> (res: Health_Response, err: string) {
	url := fmt.tprintf("%s/v1/health", c.base_url)
	resp := httpclient.get(url, api_headers(c, authenticated = false), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode health response"
	}
	return res, ""
}

api_exchange_native_code :: proc(
	c: ^API_Client,
	code: string,
	platform := "desktop",
	label := "Awen Desktop",
	allocator := context.allocator,
) -> (
	res: Native_Exchange_Response,
	err: string,
) {
	Body :: struct {
		code:     string `json:"code"`,
		platform: string `json:"platform"`,
		label:    string `json:"label"`,
	}
	payload, _ := json.marshal(Body{code = code, platform = platform, label = label}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/auth/native/exchange", c.base_url)
	resp := httpclient.post(url, string(payload), api_headers(c, authenticated = false, has_body = true), 15, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode native exchange response"
	}
	return res, ""
}

api_get_me :: proc(c: ^API_Client, workspace_override := "", allocator := context.allocator) -> (res: Me_Response, err: string) {
	url := fmt.tprintf("%s/v1/me", c.base_url)
	resp := httpclient.get(url, api_headers(c, workspace_override = workspace_override), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode /v1/me response"
	}
	return res, ""
}

api_list_actors :: proc(c: ^API_Client, workspace_id: string, allocator := context.allocator) -> (actors: []protocol.Actor, err: string) {
	url := fmt.tprintf("%s/v1/workspaces/%s/actors", c.base_url, workspace_id)
	resp := httpclient.get(url, api_headers(c, workspace_override = workspace_id), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		actors: []protocol.Actor `json:"actors"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode actors"
	}
	return w.actors, ""
}

api_list_channels :: proc(c: ^API_Client, workspace_id: string, allocator := context.allocator) -> (channels: []protocol.Channel, err: string) {
	url := fmt.tprintf("%s/v1/workspaces/%s/channels", c.base_url, workspace_id)
	resp := httpclient.get(url, api_headers(c, workspace_override = workspace_id), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		channels: []protocol.Channel `json:"channels"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode channels"
	}
	return w.channels, ""
}

api_create_channel :: proc(
	c: ^API_Client,
	workspace_id, name, kind, topic: string,
	allocator := context.allocator,
) -> (
	ch: protocol.Channel,
	err: string,
) {
	Body :: struct {
		name:  string `json:"name"`,
		kind:  string `json:"kind"`,
		topic: string `json:"topic"`,
	}
	payload, _ := json.marshal(Body{name = name, kind = kind, topic = topic}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/workspaces/%s/channels", c.base_url, workspace_id)
	resp := httpclient.post(url, string(payload), api_headers(c, workspace_override = workspace_id, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &ch, allocator = allocator); uerr != nil {
		return {}, "failed to decode channel"
	}
	return ch, ""
}

api_update_channel :: proc(
	c: ^API_Client,
	channel_id: string,
	name: Maybe(string) = nil,
	topic: Maybe(string) = nil,
	archived: Maybe(bool) = nil,
	allocator := context.allocator,
) -> (
	ch: protocol.Channel,
	err: string,
) {
	parts := make([dynamic]string, 0, 3, context.temp_allocator)
	if nv, ok := name.?; ok {
		b, _ := json.marshal(nv, allocator = context.temp_allocator)
		append(&parts, fmt.tprintf(`"name":%s`, string(b)))
	}
	if tv, ok := topic.?; ok {
		b, _ := json.marshal(tv, allocator = context.temp_allocator)
		append(&parts, fmt.tprintf(`"topic":%s`, string(b)))
	}
	if av, ok := archived.?; ok {
		append(&parts, fmt.tprintf(`"archived":%s`, "true" if av else "false"))
	}
	payload := strings.concatenate({"{", strings.join(parts[:], ",", context.temp_allocator), "}"}, context.temp_allocator)
	url := fmt.tprintf("%s/v1/channels/%s", c.base_url, channel_id)
	resp := httpclient.patch(url, payload, api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &ch, allocator = allocator); uerr != nil {
		return {}, "failed to decode updated channel"
	}
	return ch, ""
}

api_create_or_get_dm :: proc(
	c: ^API_Client,
	workspace_id: string,
	participant_actor_ids: []string,
	allocator := context.allocator,
) -> (
	ch: protocol.Channel,
	err: string,
) {
	Body :: struct {
		participant_actor_ids: []string `json:"participant_actor_ids"`,
	}
	payload, _ := json.marshal(Body{participant_actor_ids = participant_actor_ids}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/workspaces/%s/dms", c.base_url, workspace_id)
	resp := httpclient.post(url, string(payload), api_headers(c, workspace_override = workspace_id, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &ch, allocator = allocator); uerr != nil {
		return {}, "failed to decode dm channel"
	}
	return ch, ""
}

Message_Page :: struct {
	messages: []protocol.Message `json:"messages"`,
	has_more: bool               `json:"has_more"`,
}

api_list_messages_page :: proc(
	c: ^API_Client,
	channel_id: string,
	thread_root_id := "",
	before_seq: i64 = 0,
	around_seq: i64 = 0,
	limit := 100,
	allocator := context.allocator,
) -> (
	page: Message_Page,
	err: string,
) {
	url := fmt.tprintf("%s/v1/channels/%s/messages?limit=%d", c.base_url, channel_id, limit)
	if thread_root_id != "" {
		url = fmt.tprintf("%s&thread_root_id=%s", url, protocol.form_url_encode(thread_root_id, context.temp_allocator))
	}
	if before_seq > 0 {
		url = fmt.tprintf("%s&before_seq=%d", url, before_seq)
	}
	if around_seq > 0 {
		url = fmt.tprintf("%s&around_seq=%d", url, around_seq)
	}
	resp := httpclient.get(url, api_headers(c), 15, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &page, allocator = allocator); uerr != nil {
		return {}, "failed to decode messages"
	}
	return page, ""
}

api_list_messages :: proc(
	c: ^API_Client,
	channel_id: string,
	thread_root_id := "",
	limit := 100,
	allocator := context.allocator,
) -> (
	msgs: []protocol.Message,
	err: string,
) {
	page, perr := api_list_messages_page(c, channel_id, thread_root_id = thread_root_id, limit = limit, allocator = allocator)
	return page.messages, perr
}

api_post_message :: proc(
	c: ^API_Client,
	channel_id, body: string,
	thread_root_id := "",
	attachment_ids: []string = nil,
	also_send_to_channel := false,
	internal := false,
	allocator := context.allocator,
) -> (
	msg: protocol.Message,
	err: string,
) {
	Body :: struct {
		body:                 string   `json:"body"`,
		thread_root_id:       string   `json:"thread_root_id"`,
		also_send_to_channel: bool     `json:"also_send_to_channel"`,
		internal:             bool     `json:"internal,omitempty"`,
		client_nonce:         string   `json:"client_nonce"`,
		attachment_ids:       []string `json:"attachment_ids,omitempty"`,
	}
	nonce := fmt.tprintf("desk_%d_%s", time.time_to_unix_nano(time.now()), protocol.random_hex(4, context.temp_allocator))
	payload, _ := json.marshal(
		Body{
			body                 = body,
			thread_root_id       = thread_root_id,
			also_send_to_channel = false if internal else also_send_to_channel,
			internal             = internal,
			client_nonce         = nonce,
			attachment_ids       = attachment_ids,
		},
		allocator = context.temp_allocator,
	)
	url := fmt.tprintf("%s/v1/channels/%s/messages", c.base_url, channel_id)
	resp := httpclient.post(url, string(payload), api_headers(c, has_body = true), 15, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &msg, allocator = allocator); uerr != nil {
		return {}, "failed to decode posted message"
	}
	return msg, ""
}

api_send_typing :: proc(c: ^API_Client, channel_id: string, thread_root_id := "", label := "") -> string {
	Body :: struct {
		thread_root_id: string `json:"thread_root_id,omitempty"`,
		label:          string `json:"label,omitempty"`,
	}
	payload, _ := json.marshal(
		Body{thread_root_id = thread_root_id, label = label},
		allocator = context.temp_allocator,
	)
	url := fmt.tprintf("%s/v1/channels/%s/typing", c.base_url, channel_id)
	resp := httpclient.post(url, string(payload), api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_add_reaction :: proc(c: ^API_Client, message_id, emoji: string) -> string {
	Body :: struct {
		emoji: string `json:"emoji"`,
	}
	payload, _ := json.marshal(Body{emoji = emoji}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/messages/%s/reactions", c.base_url, message_id)
	resp := httpclient.post(url, string(payload), api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_remove_reaction :: proc(c: ^API_Client, message_id, emoji: string) -> string {
	url := fmt.tprintf(
		"%s/v1/messages/%s/reactions/%s",
		c.base_url,
		message_id,
		protocol.form_url_encode(emoji, context.temp_allocator),
	)
	resp := httpclient.del(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_mark_read :: proc(c: ^API_Client, channel_id: string, last_read_seq: i64) -> string {
	Body :: struct {
		last_read_seq: i64  `json:"last_read_seq"`,
		manual_unread: bool `json:"manual_unread"`,
	}
	payload, _ := json.marshal(Body{last_read_seq = last_read_seq, manual_unread = false}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/channels/%s/read", c.base_url, channel_id)
	resp := httpclient.post(url, string(payload), api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_search :: proc(c: ^API_Client, workspace_id, query: string, allocator := context.allocator) -> (hits: []protocol.Search_Hit, err: string) {
	url := fmt.tprintf(
		"%s/v1/workspaces/%s/search?q=%s",
		c.base_url,
		workspace_id,
		protocol.form_url_encode(query, context.temp_allocator),
	)
	resp := httpclient.get(url, api_headers(c, workspace_override = workspace_id), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		hits: []protocol.Search_Hit `json:"hits"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode search hits"
	}
	return w.hits, ""
}

api_upload_bytes :: proc(
	c: ^API_Client,
	channel_id, filename, mime_type: string,
	data: []byte,
	width: i32 = 0,
	height: i32 = 0,
	allocator := context.allocator,
) -> (
	res: Upload_Response,
	err: string,
) {
	Body :: struct {
		filename:  string `json:"filename"`,
		mime_type: string `json:"mime_type"`,
		byte_size: i64    `json:"byte_size"`,
		width:     i32    `json:"width,omitempty"`,
		height:    i32    `json:"height,omitempty"`,
	}
	payload, _ := json.marshal(
		Body{filename = filename, mime_type = mime_type, byte_size = i64(len(data)), width = width, height = height},
		allocator = context.temp_allocator,
	)
	url := fmt.tprintf("%s/v1/channels/%s/uploads", c.base_url, channel_id)
	resp := httpclient.post(url, string(payload), api_headers(c, has_body = true), 15, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode upload response"
	}
	put_resp := httpclient.put_bytes(
		res.upload_url,
		data,
		{fmt.tprintf("Content-Type: %s", mime_type)},
		60,
		context.temp_allocator,
	)
	if put_resp.err != "" || put_resp.status < 200 || put_resp.status >= 300 {
		return {}, api_error_message(put_resp, context.temp_allocator)
	}
	return res, ""
}

api_get_attachment :: proc(
	c: ^API_Client,
	attachment_id: string,
	allocator := context.allocator,
) -> (
	res: Upload_Response,
	err: string,
) {
	url := fmt.tprintf("%s/v1/attachments/%s", c.base_url, attachment_id)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode attachment response"
	}
	return res, ""
}

// Downloads raw attachment bytes. Sends Bearer + workspace headers unless the
// URL is already query-authenticated via an S3 SigV4 presigned signature.
api_download_bytes :: proc(
	c: ^API_Client,
	raw_url: string,
	allocator := context.allocator,
	max_bytes := 8 * 1024 * 1024,
) -> (
	data: []byte,
	err: string,
) {
	if raw_url == "" {
		return nil, "empty download url"
	}
	url := raw_url
	if strings.has_prefix(raw_url, "/") {
		url = fmt.tprintf("%s%s", c.base_url, raw_url)
	}
	hdrs: []string = nil
	if !strings.contains(url, "X-Amz-Signature=") {
		h := make([dynamic]string, 0, 2, context.temp_allocator)
		if c.token != "" {
			append(&h, fmt.tprintf("Authorization: Bearer %s", c.token))
		}
		if c.workspace_id != "" {
			append(&h, fmt.tprintf("X-Awen-Workspace: %s", c.workspace_id))
		}
		hdrs = h[:]
	}
	resp := httpclient.get(url, hdrs, 20, context.temp_allocator, max_bytes)
	if resp.err != "" || resp.status < 200 || resp.status >= 300 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	out, aerr := make([]byte, len(resp.body), allocator)
	if aerr != nil {
		return nil, "out of memory"
	}
	copy(out, transmute([]byte)resp.body)
	return out, ""
}

api_start_or_join_jam :: proc(
	c: ^API_Client,
	channel_id: string,
	title := "",
	allocator := context.allocator,
) -> (
	res: Jam_Join_Response,
	err: string,
) {
	Body :: struct {
		title: string `json:"title"`,
	}
	payload, _ := json.marshal(Body{title = title}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/channels/%s/jams", c.base_url, channel_id)
	resp := httpclient.post(url, string(payload), api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode jam join response"
	}
	return res, ""
}

// Profile pictures (see docs/protocol.md "Profile Pictures").

// Uploads image bytes (PNG, JPEG, WebP or GIF, at most 2 MB) as the signed-in
// person's profile picture and returns their updated actor.
api_set_my_avatar :: proc(
	c: ^API_Client,
	workspace_id: string,
	data: []byte,
	mime_type: string,
	allocator := context.allocator,
) -> (
	actor: protocol.Actor,
	err: string,
) {
	url := fmt.tprintf("%s/v1/workspaces/%s/me/avatar", c.base_url, workspace_id)
	hdrs := make([dynamic]string, 0, 5, context.temp_allocator)
	append(&hdrs, ..api_headers(c, workspace_override = workspace_id))
	append(&hdrs, fmt.tprintf("Content-Type: %s", mime_type if mime_type != "" else "application/octet-stream"))
	resp := httpclient.put_bytes(url, data, hdrs[:], 60, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &actor, allocator = allocator); uerr != nil {
		return {}, "failed to decode actor"
	}
	return actor, ""
}

api_remove_my_avatar :: proc(c: ^API_Client, workspace_id: string, allocator := context.allocator) -> (actor: protocol.Actor, err: string) {
	url := fmt.tprintf("%s/v1/workspaces/%s/me/avatar", c.base_url, workspace_id)
	resp := httpclient.del(url, api_headers(c, workspace_override = workspace_id), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &actor, allocator = allocator); uerr != nil {
		return {}, "failed to decode actor"
	}
	return actor, ""
}
