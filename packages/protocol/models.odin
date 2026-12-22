package protocol

import "core:crypto"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:strings"
import "core:time"

VERSION :: "0.4.0"

Workspace :: struct {
	id:                  string `json:"id"`,
	slug:                string `json:"slug"`,
	name:                string `json:"name"`,
	external_org_id:     string `json:"external_org_id,omitempty"`,
	storage_limit_bytes: i64    `json:"storage_limit_bytes,omitempty"`,
	session_max_age:     i64    `json:"session_max_age,omitempty"`,
	role:                string `json:"role,omitempty"`,
	created_at:          i64    `json:"created_at"`,
}

User :: struct {
	id:               string `json:"id"`,
	issuer:           string `json:"issuer"`,
	subject:          string `json:"subject"`,
	email:            string `json:"email"`,
	display_name:     string `json:"display_name"`,
	entitlement_json: string `json:"entitlement_json,omitempty"`,
	created_at:       i64    `json:"created_at"`,
	updated_at:       i64    `json:"updated_at"`,
}

Browser_Session :: struct {
	id:         string `json:"id"`, // SHA-256 hex of raw cookie
	user_id:    string `json:"user_id"`,
	issuer:     string `json:"issuer"`,
	subject:    string `json:"subject"`,
	sid:        string `json:"sid"`,
	auth_time:  i64    `json:"auth_time"`,
	expires_at: i64    `json:"expires_at"`,
	revoked_at: i64    `json:"revoked_at,omitempty"`,
	created_at: i64    `json:"created_at"`,
}

Push_Device :: struct {
	id:              string `json:"id"`,
	workspace_id:    string `json:"workspace_id"`,
	actor_id:        string `json:"actor_id"`,
	device_token_id: string `json:"device_token_id,omitempty"`,
	platform:        string `json:"platform"`, // "apns" | "fcm"
	device_token:    string `json:"device_token"`,
	blind_wake:      bool   `json:"blind_wake"`,
	created_at:      i64    `json:"created_at"`,
}

Actor :: struct {
	id:               string `json:"id"`,
	workspace_id:     string `json:"workspace_id"`,
	user_id:          string `json:"user_id,omitempty"`,
	accounts_subject: string `json:"accounts_subject,omitempty"`,
	kind:             string `json:"kind"`, // "human" | "agent"
	handle:           string `json:"handle"`,
	display_name:     string `json:"display_name"`,
	avatar_url:       string `json:"avatar_url"`,
	owner_actor_id:   string `json:"owner_actor_id,omitempty"`,
	status:           string `json:"status"`, // "active" | "revoked"
	status_text:      string `json:"status_text,omitempty"`,
	status_emoji:     string `json:"status_emoji,omitempty"`,
	dnd_until:        i64    `json:"dnd_until,omitempty"`,
	created_at:       i64    `json:"created_at"`,
}

Agent_Profile :: struct {
	actor_id:          string          `json:"actor_id"`,
	workspace_id:      string          `json:"workspace_id"`,
	instructions:      string          `json:"instructions"`,
	model:             string          `json:"model,omitempty"`,
	autonomy:          string          `json:"autonomy"`, // "on_request" | "suggest" | "act"
	send_mode:         string          `json:"send_mode"`, // "draft" | "direct"
	runtime:           string          `json:"runtime"`, // "hosted" | "external"
	enabled:           bool            `json:"enabled"`,
	daily_turn_budget: Maybe(i32)      `json:"daily_turn_budget"`, // nil = unlimited / workspace default
	allowed_tools:     Maybe([]string) `json:"allowed_tools"`, // nil = safe default set
	created_at:        i64             `json:"created_at"`,
	updated_at:        i64             `json:"updated_at"`,
	client_name:       string          `json:"client_name,omitempty"`, // runtime client reported by external agents
	accounts_agent_id: Maybe(string)   `json:"accounts_agent_id"`, // nil = not linked to an Accounts agent
	index_page_ids:    []string        `json:"index_page_ids,omitempty"`, // #77 VisiWrite index pages loaded into cached prompt
	playbook_page_ids: []string        `json:"playbook_page_ids,omitempty"`, // #77 VisiWrite playbook pages read on demand
	daily_log_enabled: bool            `json:"daily_log_enabled"`, // #77 append checkpoint to Daily · YYYY-MM-DD after turns
}

Nightly_Summary_Config :: struct {
	workspace_id:           string `json:"workspace_id"`,
	enabled:                bool   `json:"enabled"`,
	agent_actor_id:         string `json:"agent_actor_id,omitempty"`,
	automation_id:          string `json:"automation_id,omitempty"`,
	cron_expr:              string `json:"cron_expr"`,
	timezone:               string `json:"timezone"`,
	max_tokens_per_run:     i32    `json:"max_tokens_per_run"`,
	max_tokens_per_channel: i32    `json:"max_tokens_per_channel"`,
	last_run_at:            i64    `json:"last_run_at"`,
	last_message_cutoff_at: i64    `json:"last_message_cutoff_at"`,
	updated_at:             i64    `json:"updated_at"`,
}

Nightly_Summary_Change :: struct {
	document_id: string `json:"document_id"`,
	title:       string `json:"title"`,
	url:         string `json:"url,omitempty"`,
	kind:        string `json:"kind"`, // "channel_note" | "workspace_page" | "working_on" | "glossary"
	status:      string `json:"status"`, // "created" | "updated" | "suggested" | "skipped_human_edited" | "unchanged"
}

Nightly_Summary_Run :: struct {
	id:               string                   `json:"id"`,
	workspace_id:     string                   `json:"workspace_id"`,
	agent_actor_id:   string                   `json:"agent_actor_id,omitempty"`,
	trigger_id:       string                   `json:"trigger_id,omitempty"`,
	status:           string                   `json:"status"`, // "running" | "completed" | "partial" | "failed"
	started_at:       i64                      `json:"started_at"`,
	finished_at:      i64                      `json:"finished_at"`,
	cutoff_from:      i64                      `json:"cutoff_from"`,
	cutoff_to:        i64                      `json:"cutoff_to"`,
	channels_scanned: i32                      `json:"channels_scanned"`,
	channels_skipped: i32                      `json:"channels_skipped"`,
	tokens_used:      i32                      `json:"tokens_used"`,
	changes:          []Nightly_Summary_Change `json:"changes"`,
	errors:           []string                 `json:"errors"`,
}

Channel_Notif_Pref :: struct {
	channel_id: string `json:"channel_id"`,
	level:      string `json:"level"`, // "all" | "mentions" | "muted"
	updated_at: i64    `json:"updated_at"`,
}

Channel :: struct {
	id:               string `json:"id"`,
	workspace_id:     string `json:"workspace_id"`,
	kind:             string `json:"kind"`, // "public" | "private" | "dm" | "group_dm"
	name:             string `json:"name"`,
	topic:            string `json:"topic"`,
	dm_key:           string `json:"dm_key,omitempty"`,
	unread_count:     i32    `json:"unread_count"`,
	last_message_seq: i64    `json:"last_message_seq"`,
	created_by:       string `json:"created_by"`,
	archived_at:      i64    `json:"archived_at,omitempty"`,
	created_at:       i64    `json:"created_at"`,
}

Attachment :: struct {
	id:           string `json:"id"`,
	workspace_id: string `json:"workspace_id"`,
	channel_id:   string `json:"channel_id"`,
	message_id:   string `json:"message_id,omitempty"`,
	uploader_id:  string `json:"uploader_id"`,
	object_key:   string `json:"object_key"`,
	filename:     string `json:"filename"`,
	mime_type:    string `json:"mime_type"`,
	byte_size:    i64    `json:"byte_size"`,
	width:        i32    `json:"width,omitempty"`,
	height:       i32    `json:"height,omitempty"`,
	blurhash:     string `json:"blurhash,omitempty"`,
	download_url: string `json:"download_url,omitempty"`,
	created_at:   i64    `json:"created_at"`,
}

Link_Unfurl :: struct {
	url:         string `json:"url"`,
	title:       string `json:"title,omitempty"`,
	description: string `json:"description,omitempty"`,
	site_name:   string `json:"site_name,omitempty"`,
	image_url:   string `json:"image_url,omitempty"`,
}

Message_Approval :: struct {
	approved_by: string `json:"approved_by"`,
	edited:      bool   `json:"edited"`,
	draft_id:    string `json:"draft_id,omitempty"`,
}

External_Thread :: struct {
	app:     string `json:"app"`,
	channel: string `json:"channel"`,
	label:   string `json:"label"`,
	state:   string `json:"state"`, // "waiting" | "active" | "resolved"
	url:     string `json:"url,omitempty"`,
}

Message :: struct {
	id:                     string                  `json:"id"`,
	seq:                    i64                     `json:"seq"`,
	workspace_id:           string                  `json:"workspace_id"`,
	channel_id:             string                  `json:"channel_id"`,
	thread_root_id:         string                  `json:"thread_root_id,omitempty"`,
	also_send_to_channel:   bool                    `json:"also_send_to_channel,omitempty"`,
	author_id:              string                  `json:"author_id"`,
	body:                   string                  `json:"body"`,
	client_nonce:           string                  `json:"client_nonce,omitempty"`,
	reply_count:            i32                     `json:"reply_count"`,
	last_reply_at:          i64                     `json:"last_reply_at,omitempty"`,
	thread_participant_ids: []string                `json:"thread_participant_ids,omitempty"`,
	attachments:            []Attachment            `json:"attachments,omitempty"`,
	reactions:              []Reaction              `json:"reactions,omitempty"`,
	unfurls:                []Link_Unfurl           `json:"unfurls,omitempty"`,
	edited_at:              i64                     `json:"edited_at,omitempty"`,
	deleted_at:             i64                     `json:"deleted_at,omitempty"`,
	created_at:             i64                     `json:"created_at"`,
	approval:               Maybe(Message_Approval) `json:"approval,omitempty"`,
	// True when an agent posted this without being asked (proactive post or approved proactive draft).
	proactive:              bool                    `json:"proactive,omitempty"`,
	external_thread:        Maybe(External_Thread)  `json:"external_thread,omitempty"`,
	internal:               bool                    `json:"internal,omitempty"`,
}

Agent_Draft :: struct {
	id:                string `json:"id"`,
	workspace_id:      string `json:"workspace_id"`,
	channel_id:        string `json:"channel_id"`,
	thread_root_id:    string `json:"thread_root_id,omitempty"`,
	agent_actor_id:    string `json:"agent_actor_id"`,
	body:              string `json:"body"`,
	state:             string `json:"state"`, // "pending" | "sending" | "sent" | "edited_sent" | "discarded" | "failed" | "voided"
	delivery_mode:     string `json:"delivery_mode,omitempty"`, // "awen" | "external"
	external_ref:      string `json:"external_ref,omitempty"`,
	internal:          bool   `json:"internal,omitempty"`,
	edited:            bool   `json:"edited,omitempty"`,
	delivery_error:    string `json:"delivery_error,omitempty"`,
	void_reason:       string `json:"void_reason,omitempty"`,
	sending_timed_out: bool   `json:"sending_timed_out,omitempty"`,
	resolved_by:       string `json:"resolved_by,omitempty"`,
	resolved_at:       i64    `json:"resolved_at,omitempty"`,
	message_id:        string `json:"message_id,omitempty"`,
	created_at:        i64    `json:"created_at"`,
}

Thread_Summary :: struct {
	root:           Message   `json:"root"`,
	channel_id:     string    `json:"channel_id"`,
	channel_name:   string    `json:"channel_name"`,
	channel_kind:   string    `json:"channel_kind"`,
	recent_replies: []Message `json:"recent_replies"`,
	unread:         bool      `json:"unread"`,
}

Activity_Item :: struct {
	id:           string  `json:"id"`,
	kind:         string  `json:"kind"`, // "mention" | "reaction"
	channel_id:   string  `json:"channel_id"`,
	channel_name: string  `json:"channel_name"`,
	channel_kind: string  `json:"channel_kind"`,
	actor_id:     string  `json:"actor_id"`,
	emoji:        string  `json:"emoji,omitempty"`,
	message:      Message `json:"message"`,
	created_at:   i64     `json:"created_at"`,
}

Bookmark_Item :: struct {
	message_id:   string  `json:"message_id"`,
	channel_id:   string  `json:"channel_id"`,
	channel_name: string  `json:"channel_name"`,
	channel_kind: string  `json:"channel_kind"`,
	created_at:   i64     `json:"created_at"`,
	message:      Message `json:"message"`,
}

Reminder :: struct {
	id:           string `json:"id"`,
	workspace_id: string `json:"workspace_id"`,
	channel_id:   string `json:"channel_id"`,
	actor_id:     string `json:"actor_id"`,
	text:         string `json:"text"`,
	remind_at:    i64    `json:"remind_at"`,
	delivered_at: i64    `json:"delivered_at,omitempty"`,
	created_at:   i64    `json:"created_at"`,
}

Scheduled_Message :: struct {
	id:             string `json:"id"`,
	workspace_id:   string `json:"workspace_id"`,
	channel_id:     string `json:"channel_id"`,
	thread_root_id: string `json:"thread_root_id,omitempty"`,
	author_id:      string `json:"author_id"`,
	body:           string `json:"body"`,
	send_at:        i64    `json:"send_at"`,
	sent_at:        i64    `json:"sent_at,omitempty"`,
	canceled_at:    i64    `json:"canceled_at,omitempty"`,
	created_at:     i64    `json:"created_at"`,
}

Reaction :: struct {
	message_id: string `json:"message_id"`,
	actor_id:   string `json:"actor_id"`,
	emoji:      string `json:"emoji"`,
	created_at: i64    `json:"created_at"`,
}

Custom_Emoji :: struct {
	id:           string `json:"id"`,
	workspace_id: string `json:"workspace_id"`,
	shortcode:    string `json:"shortcode"`,
	object_key:   string `json:"object_key,omitempty"`,
	image_url:    string `json:"image_url"`,
	created_by:   string `json:"created_by"`,
	created_at:   i64    `json:"created_at"`,
}

Channel_Pin :: struct {
	workspace_id: string `json:"workspace_id"`,
	channel_id:   string `json:"channel_id"`,
	message_id:   string `json:"message_id"`,
	pinned_by:    string `json:"pinned_by"`,
	pinned_at:    i64    `json:"pinned_at"`,
}

Pinned_Item :: struct {
	workspace_id: string  `json:"workspace_id"`,
	channel_id:   string  `json:"channel_id"`,
	message_id:   string  `json:"message_id"`,
	pinned_by:    string  `json:"pinned_by"`,
	pinned_at:    i64     `json:"pinned_at"`,
	message:      Message `json:"message"`,
}

Channel_Member_Info :: struct {
	actor:     Actor  `json:"actor"`,
	role:      string `json:"role"`,
	joined_at: i64    `json:"joined_at"`,
}

Read_Cursor :: struct {
	actor_id:      string `json:"actor_id"`,
	channel_id:    string `json:"channel_id"`,
	last_read_seq: i64    `json:"last_read_seq"`,
	manual_unread: bool   `json:"manual_unread"`,
	updated_at:    i64    `json:"updated_at"`,
}

Jam :: struct {
	id:                  string   `json:"id"`,
	workspace_id:        string   `json:"workspace_id"`,
	channel_id:          string   `json:"channel_id"`,
	livekit_room:        string   `json:"livekit_room"`,
	title:               string   `json:"title"`,
	status:              string   `json:"status"`, // "active" | "ended"
	started_by:          string   `json:"started_by"`,
	started_at:          i64      `json:"started_at"`,
	ended_at:            i64      `json:"ended_at,omitempty"`,
	transcribing:        bool     `json:"transcribing"`,
	listening_agent_ids: []string `json:"listening_agent_ids,omitempty"`,
}

Jam_Transcript :: struct {
	id:               string `json:"id"`,
	jam_id:           string `json:"jam_id"`,
	workspace_id:     string `json:"workspace_id"`,
	channel_id:       string `json:"channel_id"`,
	speaker_actor_id: string `json:"speaker_actor_id,omitempty"`,
	speaker_label:    string `json:"speaker_label"`,
	text:             string `json:"text"`,
	start_ms:         i64    `json:"start_ms"`,
	end_ms:           i64    `json:"end_ms"`,
	is_final:         bool   `json:"is_final"`,
	created_at:       i64    `json:"created_at"`,
}

Event :: struct {
	seq:          i64    `json:"seq"`,
	id:           string `json:"id"`,
	workspace_id: string `json:"workspace_id"`,
	channel_id:   string `json:"channel_id,omitempty"`,
	actor_id:     string `json:"actor_id"`,
	type:         string `json:"type"`,
	payload_json: string `json:"payload_json"`,
	created_at:   i64    `json:"created_at"`,
}

Audit_Log_Entry :: struct {
	id:           string `json:"id"`,
	workspace_id: string `json:"workspace_id"`,
	actor_id:     string `json:"actor_id"`,
	action:       string `json:"action"`,
	target_id:    string `json:"target_id"`,
	detail:       string `json:"detail"`,
	created_at:   i64    `json:"created_at"`,
}

Search_Hit :: struct {
	source:     string `json:"source"`, // "message" | "jam_transcript"
	id:         string `json:"id"`,
	channel_id: string `json:"channel_id"`,
	actor_id:   string `json:"actor_id,omitempty"`,
	label:      string `json:"label,omitempty"`,
	snippet:    string `json:"snippet"`,
	created_at: i64    `json:"created_at"`,
}

Slack_Import_User :: struct {
	id:           string `json:"id"`,
	handle:       string `json:"handle,omitempty"`,
	name:         string `json:"name,omitempty"`,
	display_name: string `json:"display_name,omitempty"`,
	real_name:    string `json:"real_name,omitempty"`,
	email:        string `json:"email,omitempty"`,
	avatar_url:   string `json:"avatar_url,omitempty"`,
	is_bot:       bool   `json:"is_bot,omitempty"`,
}

Slack_Import_Channel :: struct {
	id:         string   `json:"id,omitempty"`,
	name:       string   `json:"name"`,
	topic:      string   `json:"topic,omitempty"`,
	purpose:    string   `json:"purpose,omitempty"`,
	is_private: bool     `json:"is_private,omitempty"`,
	members:    []string `json:"members,omitempty"`,
}

Slack_Import_Reaction :: struct {
	name:  string   `json:"name"`,
	users: []string `json:"users,omitempty"`,
}

Slack_Import_Message :: struct {
	ts:        string                  `json:"ts"`,
	thread_ts: string                  `json:"thread_ts,omitempty"`,
	user:      string                  `json:"user,omitempty"`,
	text:      string                  `json:"text"`,
	reactions: []Slack_Import_Reaction `json:"reactions,omitempty"`,
}

Slack_Import_Request :: struct {
	users:    []Slack_Import_User               `json:"users,omitempty"`,
	channels: []Slack_Import_Channel            `json:"channels,omitempty"`,
	messages: map[string][]Slack_Import_Message `json:"messages,omitempty"`,
}

Slack_Import_Result :: struct {
	channels_created:   int `json:"channels_created"`,
	actors_created:     int `json:"actors_created"`,
	messages_imported:  int `json:"messages_imported"`,
	replies_imported:   int `json:"replies_imported"`,
	reactions_imported: int `json:"reactions_imported"`,
	skipped:            int `json:"skipped"`,
}

Agent_Status :: struct {
	actor_id:       string `json:"actor_id"`,
	channel_id:     string `json:"channel_id"`,
	thread_root_id: string `json:"thread_root_id,omitempty"`,
	state:          string `json:"state"`, // "thinking" | "searching" | "replying" | "working" | "idle"
	detail:         string `json:"detail,omitempty"`,
	updated_at:     i64    `json:"updated_at"`,
	expires_at:     i64    `json:"expires_at,omitempty"`,
}

MAX_TYPING_LABEL_CHARS :: 64

Typing_Ephemeral :: struct {
	op:             string `json:"op"`,
	type:           string `json:"type"`,
	channel_id:     string `json:"channel_id"`,
	thread_root_id: string `json:"thread_root_id,omitempty"`,
	actor_id:       string `json:"actor_id"`,
	label:          string `json:"label,omitempty"`,
	ts:             i64    `json:"ts"`,
}

Agent_Automation :: struct {
	id:             string `json:"id"`,
	workspace_id:   string `json:"workspace_id"`,
	agent_actor_id: string `json:"agent_actor_id"`,
	schedule:       string `json:"schedule"`,
	timezone:       string `json:"timezone"`,
	channel_id:     string `json:"channel_id"`,
	prompt:         string `json:"prompt"`,
	enabled:        bool   `json:"enabled"`,
	next_run_at:    i64    `json:"next_run_at"`,
	last_run_at:    i64    `json:"last_run_at,omitempty"`,
	last_result:    string `json:"last_result,omitempty"`,
	created_by:     string `json:"created_by"`,
	created_at:     i64    `json:"created_at"`,
	updated_at:     i64    `json:"updated_at"`,
}

Agent_Automation_Due :: struct {
	automation_id:  string `json:"automation_id"`,
	workspace_id:   string `json:"workspace_id"`,
	agent_actor_id: string `json:"agent_actor_id"`,
	channel_id:     string `json:"channel_id"`,
	prompt:         string `json:"prompt"`,
	schedule:       string `json:"schedule"`,
	timezone:       string `json:"timezone"`,
	triggered_at:   i64    `json:"triggered_at"`,
	manual:         bool   `json:"manual,omitempty"`,
}

Agent_Trigger :: struct {
	id:                        string      `json:"id"`,
	workspace_id:              string      `json:"workspace_id"`,
	agent_actor_id:            string      `json:"agent_actor_id"`,
	kind:                      string      `json:"kind"`, // "mention" | "dm" | "thread_reply" | "thread_reaction" | "suggestion_accepted" | "automation_run" | "channel_activity" | "sync_mention" | "sync_ended" | "draft_resolved"
	channel_id:                string      `json:"channel_id"`,
	thread_root_id:            string      `json:"thread_root_id,omitempty"`,
	message_id:                string      `json:"message_id,omitempty"`,
	automation_id:             string      `json:"automation_id,omitempty"`,
	prompt:                    string      `json:"prompt,omitempty"`,
	source_seq:                i64         `json:"source_seq"`,
	hop_count:                 i32         `json:"hop_count"`,
	state:                     string      `json:"state"`, // "pending" | "claimed" | "done" | "failed" | "dropped"
	claimed_at:                i64         `json:"claimed_at,omitempty"`,
	completed_at:              i64         `json:"completed_at,omitempty"`,
	created_at:                i64         `json:"created_at"`,
	suggestion_id:             string      `json:"suggestion_id,omitempty"`,
	message_ids:               []string    `json:"message_ids,omitempty"`,
	jam_id:                    string      `json:"jam_id,omitempty"`,
	transcript_id:             string      `json:"transcript_id,omitempty"`,
	reaction_actor_id: string   `json:"reaction_actor_id,omitempty"`,
	emoji:             string   `json:"emoji,omitempty"`,
	action:            string   `json:"action,omitempty"`, // "added" | "removed"
	draft_id:                  string      `json:"draft_id,omitempty"`,
	external_ref:              string      `json:"external_ref,omitempty"`,
	decision:                  string      `json:"decision,omitempty"`, // "send" | "discard"
	body:                      string      `json:"body,omitempty"`,
	edited:                    Maybe(bool) `json:"edited,omitempty"`,
	resolver_actor_id:         string      `json:"resolver_actor_id,omitempty"`,
	resolver_accounts_subject: string      `json:"resolver_accounts_subject,omitempty"`,
}

Agent_Trigger_Context :: struct {
	channel_id:                string                `json:"channel_id"`,
	channel_name:              string                `json:"channel_name"`,
	channel_kind:              string                `json:"channel_kind"`,
	channel_topic:             string                `json:"channel_topic,omitempty"`,
	thread_root_id:            string                `json:"thread_root_id,omitempty"`,
	message_id:         string                `json:"message_id,omitempty"`,
	emoji:              string                `json:"emoji,omitempty"`,
	action:             string                `json:"action,omitempty"`, // "added" | "removed"
	message:                   Maybe(Message)        `json:"message,omitempty"`,
	author:                    Maybe(Actor)          `json:"author,omitempty"`,
	thread_messages:           []Message             `json:"thread_messages,omitempty"`,
	recent_messages:           []Message             `json:"recent_messages,omitempty"`,
	authors:                   map[string]Actor      `json:"authors,omitempty"`,
	prompt:                    string                `json:"prompt,omitempty"`,
	automation_id:             string                `json:"automation_id,omitempty"`,
	suggestion_id:             string                `json:"suggestion_id,omitempty"`,
	message_ids:               []string              `json:"message_ids,omitempty"`,
	messages:                  []Message             `json:"messages,omitempty"`,
	effective_autonomy:        string                `json:"effective_autonomy,omitempty"`,
	jam_id:                    string                `json:"jam_id,omitempty"`,
	jam:                       Maybe(Jam)            `json:"jam,omitempty"`,
	transcript_segment:        Maybe(Jam_Transcript) `json:"transcript_segment,omitempty"`,
	recent_transcripts:        []Jam_Transcript      `json:"recent_transcripts,omitempty"`,
	draft_id:                  string                `json:"draft_id,omitempty"`,
	external_ref:              string                `json:"external_ref,omitempty"`,
	decision:                  string                `json:"decision,omitempty"`,
	body:                      string                `json:"body,omitempty"`,
	edited:                    Maybe(bool)           `json:"edited,omitempty"`,
	resolver_actor_id:         string                `json:"resolver_actor_id,omitempty"`,
	resolver_accounts_subject: string                `json:"resolver_accounts_subject,omitempty"`,
	draft:                     Maybe(Agent_Draft)    `json:"draft,omitempty"`,
}

Agent_Trigger_Delivery :: struct {
	trigger: Maybe(Agent_Trigger)         `json:"trigger"`,
	ctx:     Maybe(Agent_Trigger_Context) `json:"context,omitempty"`,
}

Agent_Suggestion :: struct {
	id:              string `json:"id"`,
	workspace_id:    string `json:"workspace_id"`,
	channel_id:      string `json:"channel_id"`,
	thread_root_id:  string `json:"thread_root_id,omitempty"`,
	agent_actor_id:  string `json:"agent_actor_id"`,
	summary:         string `json:"summary"`,
	proposed_action: string `json:"proposed_action"`,
	state:           string `json:"state"`, // "pending" | "accepted" | "dismissed" | "expired"
	resolved_by:     string `json:"resolved_by,omitempty"`,
	resolved_at:     i64    `json:"resolved_at,omitempty"`,
	created_at:      i64    `json:"created_at"`,
	expires_at:      i64    `json:"expires_at,omitempty"`,
}

Agent_Channel_Autonomy :: struct {
	workspace_id:   string `json:"workspace_id"`,
	agent_actor_id: string `json:"agent_actor_id"`,
	channel_id:     string `json:"channel_id"`,
	autonomy:       string `json:"autonomy"`, // "on_request" | "suggest" | "act"
	updated_by:     string `json:"updated_by,omitempty"`,
	updated_at:     i64    `json:"updated_at"`,
}

now_unix :: proc() -> i64 {
	return time.to_unix_seconds(time.now())
}

random_hex :: proc(num_bytes: int, allocator := context.allocator) -> string {
	buf := make([]byte, num_bytes, context.temp_allocator)
	crypto.rand_bytes(buf)
	encoded := hex.encode(buf, context.temp_allocator)
	return strings.to_lower(string(encoded), allocator)
}

new_id :: proc(prefix: string, allocator := context.allocator) -> string {
	suffix := random_hex(12, context.temp_allocator)
	return fmt.aprintf("%s_%s", prefix, suffix, allocator = allocator)
}

hash_token :: proc(raw_token: string, allocator := context.allocator) -> string {
	digest: [32]byte
	hash.hash_string_to_buffer(.SHA256, raw_token, digest[:])
	encoded := hex.encode(digest[:], context.temp_allocator)
	return strings.to_lower(string(encoded), allocator)
}
