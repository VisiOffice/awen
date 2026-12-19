package client

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

import "awen:httpclient"
import "awen:protocol"

Notification_Prefs_Response :: struct {
	dnd_until: i64                         `json:"dnd_until"`,
	channels:  []protocol.Channel_Notif_Pref `json:"channels"`,
}

Bootstrap_Response :: struct {
	workspace:       protocol.Workspace `json:"workspace"`,
	actor:           protocol.Actor     `json:"actor"`,
	default_channel: protocol.Channel   `json:"default_channel"`,
	token:           string             `json:"token"`,
}

api_bootstrap_local :: proc(
	c: ^API_Client,
	slug, workspace_name, handle, display_name: string,
	allocator := context.allocator,
) -> (
	res: Bootstrap_Response,
	err: string,
) {
	Body :: struct {
		slug:           string `json:"slug"`,
		workspace_name: string `json:"workspace_name"`,
		handle:         string `json:"handle"`,
		display_name:   string `json:"display_name"`,
	}
	payload, _ := json.marshal(
		Body{slug = slug, workspace_name = workspace_name, handle = handle, display_name = display_name},
		allocator = context.temp_allocator,
	)
	url := fmt.tprintf("%s/v1/auth/bootstrap", c.base_url)
	resp := httpclient.post(url, string(payload), api_headers(c, authenticated = false, has_body = true), 15, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode bootstrap response"
	}
	return res, ""
}

api_get_presence :: proc(c: ^API_Client, workspace_id: string, allocator := context.allocator) -> (ids: []string, err: string) {
	url := fmt.tprintf("%s/v1/workspaces/%s/presence", c.base_url, workspace_id)
	resp := httpclient.get(url, api_headers(c, workspace_override = workspace_id), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		online_actor_ids: []string `json:"online_actor_ids"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode presence"
	}
	return w.online_actor_ids, ""
}

api_update_my_status :: proc(
	c: ^API_Client,
	status_text, status_emoji: string,
	allocator := context.allocator,
) -> (
	actor: protocol.Actor,
	err: string,
) {
	Body :: struct {
		status_text:  string `json:"status_text"`,
		status_emoji: string `json:"status_emoji"`,
	}
	payload, _ := json.marshal(Body{status_text = status_text, status_emoji = status_emoji}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/me/status", c.base_url)
	resp := httpclient.patch(url, string(payload), api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &actor, allocator = allocator); uerr != nil {
		return {}, "failed to decode status response"
	}
	return actor, ""
}

api_set_dnd :: proc(
	c: ^API_Client,
	minutes: int = 0,
	dnd_until: i64 = 0,
	allocator := context.allocator,
) -> (
	actor: protocol.Actor,
	err: string,
) {
	payload: string
	if minutes > 0 {
		Mins_Body :: struct {
			minutes: int `json:"minutes"`,
		}
		raw, _ := json.marshal(Mins_Body{minutes = minutes}, allocator = context.temp_allocator)
		payload = string(raw)
	} else {
		Until_Body :: struct {
			dnd_until: i64 `json:"dnd_until"`,
		}
		raw, _ := json.marshal(Until_Body{dnd_until = dnd_until}, allocator = context.temp_allocator)
		payload = string(raw)
	}
	url := fmt.tprintf("%s/v1/me/dnd", c.base_url)
	resp := httpclient.patch(url, payload, api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &actor, allocator = allocator); uerr != nil {
		return {}, "failed to decode dnd response"
	}
	return actor, ""
}

api_list_stars :: proc(c: ^API_Client, allocator := context.allocator) -> (ids: []string, err: string) {
	url := fmt.tprintf("%s/v1/me/stars", c.base_url)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		channel_ids: []string `json:"channel_ids"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode stars"
	}
	return w.channel_ids, ""
}

api_star_channel :: proc(c: ^API_Client, channel_id: string) -> string {
	url := fmt.tprintf("%s/v1/me/stars/%s", c.base_url, channel_id)
	resp := httpclient.post(url, "{}", api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_unstar_channel :: proc(c: ^API_Client, channel_id: string) -> string {
	url := fmt.tprintf("%s/v1/me/stars/%s", c.base_url, channel_id)
	resp := httpclient.del(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_get_notification_prefs :: proc(
	c: ^API_Client,
	allocator := context.allocator,
) -> (
	res: Notification_Prefs_Response,
	err: string,
) {
	url := fmt.tprintf("%s/v1/me/notifications", c.base_url)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode notification prefs"
	}
	return res, ""
}

api_set_channel_notification_level :: proc(c: ^API_Client, channel_id, level: string) -> string {
	Body :: struct {
		level: string `json:"level"`,
	}
	payload, _ := json.marshal(Body{level = level}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/channels/%s/notifications", c.base_url, channel_id)
	resp := httpclient.do_request("PUT", url, api_headers(c, has_body = true), string(payload), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_edit_message :: proc(
	c: ^API_Client,
	message_id, body: string,
	allocator := context.allocator,
) -> (
	msg: protocol.Message,
	err: string,
) {
	Body :: struct {
		body: string `json:"body"`,
	}
	payload, _ := json.marshal(Body{body = body}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/messages/%s", c.base_url, message_id)
	resp := httpclient.patch(url, string(payload), api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &msg, allocator = allocator); uerr != nil {
		return {}, "failed to decode edited message"
	}
	return msg, ""
}

api_delete_message :: proc(c: ^API_Client, message_id: string) -> string {
	url := fmt.tprintf("%s/v1/messages/%s", c.base_url, message_id)
	resp := httpclient.del(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_list_channel_pins :: proc(c: ^API_Client, channel_id: string, allocator := context.allocator) -> (pins: []protocol.Pinned_Item, err: string) {
	url := fmt.tprintf("%s/v1/channels/%s/pins", c.base_url, channel_id)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		pins: []protocol.Pinned_Item `json:"pins"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode pins"
	}
	return w.pins, ""
}

api_pin_message :: proc(c: ^API_Client, channel_id, message_id: string) -> string {
	url := fmt.tprintf("%s/v1/channels/%s/pins/%s", c.base_url, channel_id, message_id)
	resp := httpclient.post(url, "{}", api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_unpin_message :: proc(c: ^API_Client, channel_id, message_id: string) -> string {
	url := fmt.tprintf("%s/v1/channels/%s/pins/%s", c.base_url, channel_id, message_id)
	resp := httpclient.del(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_list_threads :: proc(c: ^API_Client, workspace_id: string, limit := 30, allocator := context.allocator) -> (threads: []protocol.Thread_Summary, err: string) {
	url := fmt.tprintf("%s/v1/workspaces/%s/threads?limit=%d", c.base_url, workspace_id, limit)
	resp := httpclient.get(url, api_headers(c, workspace_override = workspace_id), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		threads: []protocol.Thread_Summary `json:"threads"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode threads"
	}
	return w.threads, ""
}

api_list_activity :: proc(c: ^API_Client, workspace_id: string, limit := 50, allocator := context.allocator) -> (items: []protocol.Activity_Item, err: string) {
	url := fmt.tprintf("%s/v1/workspaces/%s/activity?limit=%d", c.base_url, workspace_id, limit)
	resp := httpclient.get(url, api_headers(c, workspace_override = workspace_id), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		items: []protocol.Activity_Item `json:"items"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode activity"
	}
	return w.items, ""
}

api_list_bookmarks :: proc(c: ^API_Client, allocator := context.allocator) -> (items: []protocol.Bookmark_Item, err: string) {
	url := fmt.tprintf("%s/v1/me/bookmarks", c.base_url)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		bookmarks: []protocol.Bookmark_Item `json:"bookmarks"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode bookmarks"
	}
	return w.bookmarks, ""
}

api_add_bookmark :: proc(c: ^API_Client, message_id: string) -> string {
	url := fmt.tprintf("%s/v1/me/bookmarks/%s", c.base_url, message_id)
	resp := httpclient.post(url, "{}", api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_remove_bookmark :: proc(c: ^API_Client, message_id: string) -> string {
	url := fmt.tprintf("%s/v1/me/bookmarks/%s", c.base_url, message_id)
	resp := httpclient.del(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_create_reminder :: proc(
	c: ^API_Client,
	channel_id, text: string,
	remind_at: i64,
	allocator := context.allocator,
) -> (
	rem: protocol.Reminder,
	err: string,
) {
	Body :: struct {
		channel_id: string `json:"channel_id"`,
		text:       string `json:"text"`,
		remind_at:  i64    `json:"remind_at"`,
	}
	payload, _ := json.marshal(Body{channel_id = channel_id, text = text, remind_at = remind_at}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/me/reminders", c.base_url)
	resp := httpclient.post(url, string(payload), api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &rem, allocator = allocator); uerr != nil {
		return {}, "failed to decode reminder"
	}
	return rem, ""
}

api_list_reminders :: proc(c: ^API_Client, allocator := context.allocator) -> (items: []protocol.Reminder, err: string) {
	url := fmt.tprintf("%s/v1/me/reminders", c.base_url)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		reminders: []protocol.Reminder `json:"reminders"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode reminders"
	}
	return w.reminders, ""
}

// #33 Status & Reminders
api_delete_reminder :: proc(c: ^API_Client, reminder_id: string) -> string {
	url := fmt.tprintf("%s/v1/me/reminders/%s", c.base_url, reminder_id)
	resp := httpclient.del(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_schedule_message :: proc(
	c: ^API_Client,
	channel_id, body: string,
	send_at: i64,
	thread_root_id := "",
	allocator := context.allocator,
) -> (
	sm: protocol.Scheduled_Message,
	err: string,
) {
	Body :: struct {
		body:           string `json:"body"`,
		send_at:        i64    `json:"send_at"`,
		thread_root_id: string `json:"thread_root_id"`,
	}
	payload, _ := json.marshal(Body{body = body, send_at = send_at, thread_root_id = thread_root_id}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/channels/%s/scheduled", c.base_url, channel_id)
	resp := httpclient.post(url, string(payload), api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &sm, allocator = allocator); uerr != nil {
		return {}, "failed to decode scheduled message"
	}
	return sm, ""
}

api_list_scheduled_messages :: proc(
	c: ^API_Client,
	allocator := context.allocator,
) -> (
	items: []protocol.Scheduled_Message,
	err: string,
) {
	url := fmt.tprintf("%s/v1/me/scheduled", c.base_url)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		scheduled_messages: []protocol.Scheduled_Message `json:"scheduled_messages"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode scheduled messages"
	}
	return w.scheduled_messages, ""
}

api_cancel_scheduled_message :: proc(c: ^API_Client, scheduled_id: string) -> string {
	url := fmt.tprintf("%s/v1/me/scheduled/%s", c.base_url, scheduled_id)
	resp := httpclient.del(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

Agent_Create_Response :: struct {
	actor: protocol.Actor `json:"actor"`,
	token: string         `json:"token"`,
}

api_create_agent :: proc(
	c: ^API_Client,
	workspace_id, handle, display_name: string,
	allocator := context.allocator,
) -> (
	res: Agent_Create_Response,
	err: string,
) {
	Body :: struct {
		handle:       string `json:"handle"`,
		display_name: string `json:"display_name"`,
	}
	payload, _ := json.marshal(Body{handle = handle, display_name = display_name}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/workspaces/%s/agents", c.base_url, workspace_id)
	resp := httpclient.post(url, string(payload), api_headers(c, workspace_override = workspace_id, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode agent response"
	}
	return res, ""
}

api_get_active_jam :: proc(
	c: ^API_Client,
	channel_id: string,
	allocator := context.allocator,
) -> (
	res: Active_Jam_Response,
	err: string,
) {
	url := fmt.tprintf("%s/v1/channels/%s/jams", c.base_url, channel_id)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode active jam response"
	}
	return res, ""
}

api_leave_jam :: proc(
	c: ^API_Client,
	jam_id: string,
	allocator := context.allocator,
) -> (
	jam: protocol.Jam,
	err: string,
) {
	url := fmt.tprintf("%s/v1/jams/%s/end", c.base_url, jam_id)
	resp := httpclient.post(url, "{}", api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &jam, allocator = allocator); uerr != nil {
		return {}, "failed to decode jam response"
	}
	return jam, ""
}

// #37 Native Syncs: list persisted transcript segments for an active or ended Sync.
api_list_jam_transcripts :: proc(
	c: ^API_Client,
	jam_id: string,
	allocator := context.allocator,
) -> (
	items: []protocol.Jam_Transcript,
	err: string,
) {
	url := fmt.tprintf("%s/v1/jams/%s/transcripts", c.base_url, jam_id)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		transcripts: []protocol.Jam_Transcript `json:"transcripts"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode jam transcripts"
	}
	return w.transcripts, ""
}

// #37 Native Syncs: submit a manual transcript note or final speech segment to a Sync.
api_post_jam_transcript :: proc(
	c: ^API_Client,
	jam_id: string,
	text: string,
	speaker_label: string,
	speaker_actor_id := "",
	start_ms: i64 = 0,
	end_ms: i64 = 0,
	allocator := context.allocator,
) -> (
	tr: protocol.Jam_Transcript,
	err: string,
) {
	Body :: struct {
		speaker_actor_id: string `json:"speaker_actor_id,omitempty"`,
		speaker_label:    string `json:"speaker_label"`,
		text:             string `json:"text"`,
		start_ms:         i64    `json:"start_ms"`,
		end_ms:           i64    `json:"end_ms"`,
		is_final:         bool   `json:"is_final"`,
	}
	payload, _ := json.marshal(
		Body{
			speaker_actor_id = speaker_actor_id,
			speaker_label    = speaker_label,
			text             = text,
			start_ms         = start_ms,
			end_ms           = end_ms,
			is_final         = true,
		},
		allocator = context.temp_allocator,
	)
	url := fmt.tprintf("%s/v1/jams/%s/transcripts", c.base_url, jam_id)
	resp := httpclient.post(url, string(payload), api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &tr, allocator = allocator); uerr != nil {
		return {}, "failed to decode transcript response"
	}
	return tr, ""
}

api_list_custom_emoji :: proc(
	c: ^API_Client,
	workspace_id: string,
	allocator := context.allocator,
) -> (
	items: []protocol.Custom_Emoji,
	err: string,
) {
	url := fmt.tprintf("%s/v1/workspaces/%s/emoji", c.base_url, workspace_id)
	resp := httpclient.get(url, api_headers(c, workspace_override = workspace_id), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		emoji: []protocol.Custom_Emoji `json:"emoji"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode custom emoji"
	}
	return w.emoji, ""
}

Auth_Session_Response :: struct {
	signed_in:            bool   `json:"signedIn"`,
	auth_mode:            string `json:"authMode"`,
	visioffice_orgs:      bool   `json:"visiofficeOrgs"`,
	accounts_console_url: string `json:"accountsConsoleUrl"`,
	accounts_url_snake:   string `json:"accounts_console_url"`,
}

api_auth_session :: proc(
	c: ^API_Client,
	allocator := context.allocator,
) -> (
	res: Auth_Session_Response,
	err: string,
) {
	url := fmt.tprintf("%s/api/auth/session", c.base_url)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode auth session"
	}
	if res.accounts_console_url == "" && res.accounts_url_snake != "" {
		res.accounts_console_url = res.accounts_url_snake
	}
	return res, ""
}

// Resolves the VisiOffice Accounts Console URL for managing people & invites.
// Returns the URL reported by `/api/auth/session`, falls back to
// `https://accounts.visioffice.app` when connected to a `*.visioffice.app` host
// or VisiOffice-managed org, and returns "" for non-VisiOffice local servers.
resolve_accounts_console_url :: proc(
	server_url: string,
	session: Auth_Session_Response,
	external_org_id := "",
	allocator := context.temp_allocator,
) -> string {
	explicit := strings.trim_right(strings.trim_space(session.accounts_console_url), "/")
	if explicit != "" {
		return strings.clone(explicit, allocator)
	}
	if session.visioffice_orgs || strings.trim_space(external_org_id) != "" {
		return strings.clone("https://accounts.visioffice.app", allocator)
	}
	host := strings.trim_space(server_url)
	if strings.has_prefix(host, "https://") {
		host = host[len("https://"):]
	} else if strings.has_prefix(host, "http://") {
		host = host[len("http://"):]
	}
	if slash := strings.index_byte(host, '/'); slash >= 0 {
		host = host[:slash]
	}
	if colon := strings.index_byte(host, ':'); colon >= 0 {
		host = host[:colon]
	}
	low_host := strings.to_lower(host, context.temp_allocator)
	if low_host == "visioffice.app" || strings.has_suffix(low_host, ".visioffice.app") {
		return strings.clone("https://accounts.visioffice.app", allocator)
	}
	return ""
}

api_revoke_actor :: proc(
	c: ^API_Client,
	workspace_id, actor_id: string,
	allocator := context.allocator,
) -> (
	revoked_ids: []string,
	err: string,
) {
	url := fmt.tprintf("%s/v1/workspaces/%s/actors/%s", c.base_url, workspace_id, actor_id)
	resp := httpclient.del(url, api_headers(c, workspace_override = workspace_id), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		revoked_actor_ids: []string `json:"revoked_actor_ids"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode revoke actor response"
	}
	return w.revoked_actor_ids, ""
}

api_rename_workspace :: proc(
	c: ^API_Client,
	workspace_id, name: string,
	allocator := context.allocator,
) -> (
	ws: protocol.Workspace,
	err: string,
) {
	Body :: struct {
		name: string `json:"name"`,
	}
	payload, _ := json.marshal(Body{name = name}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/workspaces/%s", c.base_url, workspace_id)
	resp := httpclient.patch(url, string(payload), api_headers(c, workspace_override = workspace_id, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &ws, allocator = allocator); uerr != nil {
		return {}, "failed to decode workspace response"
	}
	return ws, ""
}

// #36 Admin Tabs & Custom Emoji
api_list_archived_channels :: proc(
	c: ^API_Client,
	workspace_id: string,
	allocator := context.allocator,
) -> (
	channels: []protocol.Channel,
	err: string,
) {
	url := fmt.tprintf("%s/v1/workspaces/%s/channels?include_archived=true", c.base_url, workspace_id)
	resp := httpclient.get(url, api_headers(c, workspace_override = workspace_id), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		channels: []protocol.Channel `json:"channels"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode archived channels"
	}
	kept := 0
	for ch in w.channels {
		if ch.archived_at > 0 {
			w.channels[kept] = ch
			kept += 1
		}
	}
	out := w.channels[:kept]
	slice.sort_by(out, proc(a, b: protocol.Channel) -> bool {
		return a.archived_at > b.archived_at
	})
	return out, ""
}

api_unarchive_channel :: proc(
	c: ^API_Client,
	channel_id: string,
	allocator := context.allocator,
) -> (
	ch: protocol.Channel,
	err: string,
) {
	return api_update_channel(c, channel_id, archived = false, allocator = allocator)
}

api_list_audit_logs :: proc(
	c: ^API_Client,
	workspace_id: string,
	limit := 50,
	allocator := context.allocator,
) -> (
	entries: []protocol.Audit_Log_Entry,
	err: string,
) {
	lim := limit if limit > 0 else 50
	url := fmt.tprintf("%s/v1/workspaces/%s/audit-logs?limit=%d", c.base_url, workspace_id, lim)
	resp := httpclient.get(url, api_headers(c, workspace_override = workspace_id), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		audit_logs: []protocol.Audit_Log_Entry `json:"audit_logs"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode audit logs"
	}
	return w.audit_logs, ""
}

Create_Emoji_Response :: struct {
	emoji:      protocol.Custom_Emoji `json:"emoji"`,
	upload_url: string                `json:"upload_url,omitempty"`,
}

api_create_custom_emoji_data_url :: proc(
	c: ^API_Client,
	workspace_id, shortcode, image_url: string,
	allocator := context.allocator,
) -> (
	res: Create_Emoji_Response,
	err: string,
) {
	Body :: struct {
		shortcode: string `json:"shortcode"`,
		image_url: string `json:"image_url"`,
	}
	payload, _ := json.marshal(Body{shortcode = shortcode, image_url = image_url}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/workspaces/%s/emoji", c.base_url, workspace_id)
	resp := httpclient.post(url, string(payload), api_headers(c, workspace_override = workspace_id, has_body = true), 15, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode custom emoji response"
	}
	return res, ""
}

api_create_custom_emoji_upload :: proc(
	c: ^API_Client,
	workspace_id, shortcode, filename, mime_type: string,
	data: []byte,
	allocator := context.allocator,
) -> (
	ce: protocol.Custom_Emoji,
	err: string,
) {
	Body :: struct {
		shortcode: string `json:"shortcode"`,
		filename:  string `json:"filename"`,
		mime_type: string `json:"mime_type"`,
		byte_size: i64    `json:"byte_size"`,
	}
	payload, _ := json.marshal(
		Body{shortcode = shortcode, filename = filename, mime_type = mime_type, byte_size = i64(len(data))},
		allocator = context.temp_allocator,
	)
	url := fmt.tprintf("%s/v1/workspaces/%s/emoji", c.base_url, workspace_id)
	resp := httpclient.post(url, string(payload), api_headers(c, workspace_override = workspace_id, has_body = true), 15, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return {}, api_error_message(resp, context.temp_allocator)
	}
	res: Create_Emoji_Response
	if uerr := json.unmarshal(transmute([]byte)resp.body, &res, allocator = allocator); uerr != nil {
		return {}, "failed to decode custom emoji upload response"
	}
	if res.upload_url != "" {
		put_resp := httpclient.put_bytes(
			res.upload_url,
			data,
			{fmt.tprintf("Content-Type: %s", mime_type)},
			30,
			context.temp_allocator,
		)
		if put_resp.err != "" || put_resp.status < 200 || put_resp.status >= 300 {
			_ = api_delete_custom_emoji(c, workspace_id, res.emoji.shortcode)
			return {}, api_error_message(put_resp, context.temp_allocator)
		}
	}
	return res.emoji, ""
}

api_delete_custom_emoji :: proc(c: ^API_Client, workspace_id, shortcode: string) -> string {
	url := fmt.tprintf(
		"%s/v1/workspaces/%s/emoji/%s",
		c.base_url,
		workspace_id,
		protocol.form_url_encode(shortcode, context.temp_allocator),
	)
	resp := httpclient.del(url, api_headers(c, workspace_override = workspace_id), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

// #32 Channel Details
api_list_channel_members :: proc(
	c: ^API_Client,
	channel_id: string,
	allocator := context.allocator,
) -> (
	members: []protocol.Channel_Member_Info,
	err: string,
) {
	url := fmt.tprintf("%s/v1/channels/%s/members", c.base_url, channel_id)
	resp := httpclient.get(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return nil, api_error_message(resp, context.temp_allocator)
	}
	Wrap :: struct {
		members: []protocol.Channel_Member_Info `json:"members"`,
	}
	w: Wrap
	if uerr := json.unmarshal(transmute([]byte)resp.body, &w, allocator = allocator); uerr != nil {
		return nil, "failed to decode channel members"
	}
	return w.members, ""
}

api_add_channel_member :: proc(
	c: ^API_Client,
	channel_id, actor_id: string,
	role := "member",
) -> string {
	Body :: struct {
		actor_id: string `json:"actor_id"`,
		role:     string `json:"role"`,
	}
	payload, _ := json.marshal(Body{actor_id = actor_id, role = role}, allocator = context.temp_allocator)
	url := fmt.tprintf("%s/v1/channels/%s/members", c.base_url, channel_id)
	resp := httpclient.post(url, string(payload), api_headers(c, has_body = true), 10, context.temp_allocator)
	if resp.err != "" || (resp.status != 200 && resp.status != 201) {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}

api_remove_channel_member :: proc(
	c: ^API_Client,
	channel_id, actor_id: string,
) -> string {
	url := fmt.tprintf("%s/v1/channels/%s/members/%s", c.base_url, channel_id, actor_id)
	resp := httpclient.del(url, api_headers(c), 10, context.temp_allocator)
	if resp.err != "" || resp.status != 200 {
		return api_error_message(resp, context.temp_allocator)
	}
	return ""
}
