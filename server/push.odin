package server

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"

import "awen:httpclient"
import "awen:protocol"

Push_Config :: struct {
	webhook_url:           string, // Optional generic blind-wake push relay (OSS / tests)
	webhook_secret:        string, // Optional Bearer secret for webhook_url
	apns_topic:            string, // iOS bundle ID, e.g. "app.visioffice.awen"
	apns_bearer_token:     string, // Optional direct APNs JWT/token override
	apns_key_id:           string, // 10-char Apple Key ID (AWEN_APNS_KEY_ID)
	apns_team_id:          string, // 10-char Apple Team ID (AWEN_APNS_TEAM_ID)
	apns_private_key:      string, // PEM .p8 private key contents (AWEN_APNS_PRIVATE_KEY)
	apns_private_key_path: string, // Optional path to .p8 file (AWEN_APNS_PRIVATE_KEY_PATH)
	apns_sandbox:          bool,
	fcm_project_id:        string, // Firebase project ID for FCM HTTP v1
	fcm_bearer_token:      string, // Optional OAuth2 Bearer token for FCM HTTP v1
}

push_config_enabled :: proc(cfg: Push_Config) -> bool {
	return cfg.webhook_url != "" ||
		cfg.apns_bearer_token != "" ||
		apns_config_auto_enabled(cfg) ||
		(cfg.fcm_project_id != "" && cfg.fcm_bearer_token != "")
}

@(private)
Push_Dispatch_Job :: struct {
	cfg:              Push_Config,
	apns_owned_token: string, // Owned ES256 JWT minted for this job (freed by worker)
	workspace_id:     string,
	channel_id:       string,
	event_seq:        i64,
	sender_name:      string,
	channel_name:     string,
	channel_kind:     string,
	preview:          string,
	devices:          []protocol.Push_Device,
}

@(private)
store_push_message_context :: proc(
	s: ^Store,
	channel_id, author_id: string,
	allocator := context.allocator,
) -> (
	sender_name, channel_name, channel_kind: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if act, ok := s.actors[author_id]; ok {
		name := act.display_name if act.display_name != "" else act.handle
		sender_name = strings.clone(name, allocator)
	}
	if ch, ok := s.channels[channel_id]; ok {
		channel_name = strings.clone(ch.name, allocator)
		channel_kind = strings.clone(ch.kind, allocator)
	}
	return
}

// Normalizes message text into a single-line notification preview capped at 140 runes.
push_preview_text :: proc(body: string, has_attachments: bool, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, min(len(body), 160), allocator)
	prev_space := true
	rune_count := 0
	truncated := false
	for r in body {
		is_ws := r == ' ' || r == '\n' || r == '\r' || r == '\t'
		if is_ws {
			if !prev_space && rune_count < 140 {
				strings.write_byte(&b, ' ')
				rune_count += 1
				prev_space = true
			}
			continue
		}
		if rune_count >= 140 {
			truncated = true
			break
		}
		strings.write_rune(&b, r)
		rune_count += 1
		prev_space = false
	}
	res := strings.trim_space(strings.to_string(b))
	if res == "" {
		strings.builder_destroy(&b)
		return strings.clone("Sent an attachment" if has_attachments else "New message", allocator)
	}
	if truncated {
		strings.write_string(&b, "…")
		return strings.trim_space(strings.to_string(b))
	}
	return res
}

// Builds the JSON payload and APNs headers for a device.
// Devices with `blind_wake == true` NEVER receive message content, sender names,
// or channel names — only a generic alert + wake metadata so iOS delivers reliably.
build_apns_payload :: proc(
	dev: protocol.Push_Device,
	workspace_id, channel_id: string,
	event_seq: i64,
	sender_name, channel_name, channel_kind, preview: string,
	allocator := context.temp_allocator,
) -> (
	body: string,
	push_type: string,
	priority: string,
	ok: bool,
) {
	Aps_Alert :: struct {
		title:    string `json:"title"`,
		subtitle: string `json:"subtitle,omitempty"`,
		body:     string `json:"body"`,
	}
	Aps_Body :: struct {
		alert:             Aps_Alert `json:"alert"`,
		sound:             string    `json:"sound"`,
		thread_id:         string    `json:"thread-id"`,
		content_available: int       `json:"content-available"`,
	}
	Apns_Payload :: struct {
		aps:          Aps_Body `json:"aps"`,
		awen_wake:    bool     `json:"awen_wake"`,
		workspace_id: string   `json:"workspace_id"`,
		channel_id:   string   `json:"channel_id"`,
		event_seq:    i64      `json:"event_seq"`,
	}

	alert: Aps_Alert
	if dev.blind_wake {
		alert = Aps_Alert{
			title = "Awen",
			body  = "New message",
		}
	} else if channel_kind == "dm" {
		alert = Aps_Alert{
			title = sender_name if sender_name != "" else "Direct Message",
			body  = preview if preview != "" else "New message",
		}
	} else if channel_kind == "group_dm" {
		alert = Aps_Alert{
			title    = channel_name if channel_name != "" else "Group Message",
			subtitle = sender_name,
			body     = preview if preview != "" else "New message",
		}
	} else {
		title := fmt.tprintf("#%s", channel_name) if channel_name != "" else "Awen"
		alert = Aps_Alert{
			title    = title,
			subtitle = sender_name,
			body     = preview if preview != "" else "New message",
		}
	}

	raw, err := json.marshal(
		Apns_Payload{
			aps = Aps_Body{
				alert             = alert,
				sound             = "default",
				thread_id         = channel_id,
				content_available = 1,
			},
			awen_wake    = true,
			workspace_id = workspace_id,
			channel_id   = channel_id,
			event_seq    = event_seq,
		},
		allocator = allocator,
	)
	if err != nil {
		return "", "", "", false
	}
	return string(raw), "alert", "10", true
}

// Dispatches push notifications to offline channel members.
// Webhook relays and devices with `blind_wake == true` NEVER include message content,
// sender names, or channel names.
push_dispatch_message_wake :: proc(srv: ^Server, msg: protocol.Message) {
	if !push_config_enabled(srv.cfg.push) {
		return
	}
	candidates := store_collect_push_targets(&srv.store, msg.workspace_id, msg.channel_id, msg.author_id, msg.body, context.temp_allocator)
	if len(candidates) == 0 {
		return
	}

	offline := make([dynamic]protocol.Push_Device, 0, len(candidates))
	for pd in candidates {
		if hub_is_actor_online(&srv.hub, msg.workspace_id, pd.actor_id) {
			continue
		}
		append(
			&offline,
			protocol.Push_Device{
				id           = strings.clone(pd.id),
				actor_id     = strings.clone(pd.actor_id),
				platform     = strings.clone(pd.platform),
				device_token = strings.clone(pd.device_token),
				blind_wake   = pd.blind_wake,
				created_at   = pd.created_at,
			},
		)
	}
	if len(offline) == 0 {
		delete(offline)
		return
	}

	job := new(Push_Dispatch_Job)
	job.cfg = srv.cfg.push
	if job.cfg.webhook_url == "" && job.cfg.apns_bearer_token == "" {
		has_apns := false
		for d in offline {
			if d.platform == "apns" {
				has_apns = true
				break
			}
		}
		if has_apns {
			if tok, ok := push_resolve_apns_bearer(job.cfg, &srv.apns_signer, allocator = context.allocator); ok {
				job.apns_owned_token = tok
				job.cfg.apns_bearer_token = tok
			}
		}
	}
	job.workspace_id = strings.clone(msg.workspace_id)
	job.channel_id = strings.clone(msg.channel_id)
	job.event_seq = msg.seq
	job.sender_name, job.channel_name, job.channel_kind = store_push_message_context(
		&srv.store,
		msg.channel_id,
		msg.author_id,
		context.allocator,
	)
	job.preview = push_preview_text(msg.body, len(msg.attachments) > 0, context.allocator)
	job.devices = offline[:]

	_ = thread.create_and_start_with_poly_data(job, push_dispatch_worker, self_cleanup = true)
}

@(private)
push_dispatch_worker :: proc(job: ^Push_Dispatch_Job) {
	defer {
		for d in job.devices {
			delete(d.id)
			delete(d.actor_id)
			delete(d.platform)
			delete(d.device_token)
		}
		delete(job.devices)
		if job.apns_owned_token != "" {
			delete(job.apns_owned_token)
		}
		delete(job.workspace_id)
		delete(job.channel_id)
		delete(job.sender_name)
		delete(job.channel_name)
		delete(job.channel_kind)
		delete(job.preview)
		free(job)
		free_all(context.temp_allocator)
	}

	for dev in job.devices {
		push_send_device(job, dev)
	}
}

@(private)
push_send_device :: proc(job: ^Push_Dispatch_Job, dev: protocol.Push_Device) {
	cfg := job.cfg
	workspace_id := job.workspace_id
	channel_id := job.channel_id
	event_seq := job.event_seq

	// 1. Generic blind-wake webhook relay (if configured) — always zero message text
	if cfg.webhook_url != "" {
		Webhook_Wake :: struct {
			awen_wake:    bool   `json:"awen_wake"`,
			blind_wake:   bool   `json:"blind_wake"`,
			platform:     string `json:"platform"`,
			device_token: string `json:"device_token"`,
			workspace_id: string `json:"workspace_id"`,
			channel_id:   string `json:"channel_id"`,
			event_seq:    i64    `json:"event_seq"`,
		}
		if body, err := json.marshal(
			Webhook_Wake{
				awen_wake    = true,
				blind_wake   = true,
				platform     = dev.platform,
				device_token = dev.device_token,
				workspace_id = workspace_id,
				channel_id   = channel_id,
				event_seq    = event_seq,
			},
			allocator = context.temp_allocator,
		); err == nil {
			hdrs := make([dynamic]string, 0, 3, context.temp_allocator)
			append(&hdrs, "Content-Type: application/json")
			if cfg.webhook_secret != "" {
				append(&hdrs, fmt.tprintf("Authorization: Bearer %s", cfg.webhook_secret))
			}
			_ = httpclient.post(cfg.webhook_url, string(body), hdrs[:], 5, context.temp_allocator)
		}
		return
	}

	// 2. Direct Apple APNs (HTTP/2 alert push; honors dev.blind_wake)
	if dev.platform == "apns" && cfg.apns_bearer_token != "" {
		host := "https://api.sandbox.push.apple.com" if cfg.apns_sandbox else "https://api.push.apple.com"
		topic := cfg.apns_topic if cfg.apns_topic != "" else "app.visioffice.awen"
		url := fmt.tprintf("%s/3/device/%s", host, dev.device_token)
		if body, push_type, priority, ok := build_apns_payload(
			dev,
			workspace_id,
			channel_id,
			event_seq,
			job.sender_name,
			job.channel_name,
			job.channel_kind,
			job.preview,
			context.temp_allocator,
		); ok {
			resp := httpclient.post(
				url,
				body,
				{
					"Content-Type: application/json",
					fmt.tprintf("authorization: bearer %s", cfg.apns_bearer_token),
					fmt.tprintf("apns-push-type: %s", push_type),
					fmt.tprintf("apns-priority: %s", priority),
					fmt.tprintf("apns-topic: %s", topic),
				},
				5,
				context.temp_allocator,
			)
			if resp.err != "" || resp.status != 200 {
				fmt.eprintfln(
					"[push/apns] delivery failed status=%d err=%s body=%s",
					resp.status,
					resp.err,
					resp.body,
				)
			}
		}
		return
	}

	// 3. Direct Firebase FCM HTTP v1 data-only high-priority wake (zero message text)
	if dev.platform == "fcm" && cfg.fcm_project_id != "" && cfg.fcm_bearer_token != "" {
		url := fmt.tprintf("https://fcm.googleapis.com/v1/projects/%s/messages:send", cfg.fcm_project_id)
		Fcm_Data :: struct {
			awen_wake:    string `json:"awen_wake"`,
			workspace_id: string `json:"workspace_id"`,
			channel_id:   string `json:"channel_id"`,
			event_seq:    string `json:"event_seq"`,
		}
		Fcm_Android :: struct {
			priority: string `json:"priority"`,
		}
		Fcm_Msg :: struct {
			token:   string      `json:"token"`,
			android: Fcm_Android `json:"android"`,
			data:    Fcm_Data    `json:"data"`,
		}
		Fcm_Envelope :: struct {
			message: Fcm_Msg `json:"message"`,
		}
		if body, err := json.marshal(
			Fcm_Envelope{
				message = Fcm_Msg{
					token   = dev.device_token,
					android = Fcm_Android{priority = "high"},
					data = Fcm_Data{
						awen_wake    = "1",
						workspace_id = workspace_id,
						channel_id   = channel_id,
						event_seq    = fmt.tprintf("%d", event_seq),
					},
				},
			},
			allocator = context.temp_allocator,
		); err == nil {
			_ = httpclient.post(
				url,
				string(body),
				{
					"Content-Type: application/json",
					fmt.tprintf("Authorization: Bearer %s", cfg.fcm_bearer_token),
				},
				5,
				context.temp_allocator,
			)
		}
	}
}
