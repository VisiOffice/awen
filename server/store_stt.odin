package server

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"

import "awen:pq"
import "awen:protocol"

// Live Speech-to-Text (STT) bridge support for Syncs (issue #61).
//
// Runtime-only endpoints (authenticated strictly with `Authorization: Bearer <AWEN_RUNTIME_SECRET>`):
//   GET  /v1/runtime/jams[?workspace_id=<ws_id>]   -> list active Syncs
//   POST /v1/runtime/jams/:id/token                -> mint hidden subscribe-only LiveKit JWT
//   POST /v1/runtime/jams/:id/transcribing         -> toggle per-Sync `transcribing` flag
//
// Service transcript ingestion (no `X-Awen-Act-As` required):
//   POST /v1/jams/:id/transcripts with `Authorization: Bearer <AWEN_RUNTIME_SECRET>`
//   Requires `speaker_actor_id` to be a current/past participant of the Sync or a member of its channel.
//   Only final segments (`is_final: true`) are persisted; interim segments (`is_final: false`) are
//   broadcast ephemerally over WebSocket as `op: "ephemeral", type: "jam.transcript"`.

@(private)
jam_participant_key :: proc(jam_id, actor_id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s:%s", jam_id, actor_id, allocator = allocator)
}

@(private)
record_jam_participant_locked :: proc(s: ^Store, jam_id, actor_id: string) {
	clean_j := strings.trim_space(jam_id)
	clean_a := strings.trim_space(actor_id)
	if clean_j == "" || clean_a == "" {
		return
	}
	k := jam_participant_key(clean_j, clean_a, context.temp_allocator)
	if !(k in s.jam_participants) {
		s.jam_participants[strings.clone(k)] = true
	}
}

store_record_jam_participant :: proc(s: ^Store, jam_id, actor_id: string) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	j, ok := s.jams[jam_id]
	if !ok {
		return
	}
	a, aok := s.actors[actor_id]
	if !aok || a.workspace_id != j.workspace_id {
		return
	}
	record_jam_participant_locked(s, jam_id, actor_id)
}

store_list_runtime_active_jams :: proc(
	s: ^Store,
	workspace_id := "",
	allocator := context.temp_allocator,
) -> []protocol.Jam {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	out := make([dynamic]protocol.Jam, 0, 8, allocator)
	for _, j in s.jams {
		if j.status != "active" {
			continue
		}
		if workspace_id != "" && j.workspace_id != workspace_id {
			continue
		}
		append(&out, hydrate_jam_locked(s, j, allocator))
	}
	slice.sort_by(out[:], proc(a, b: protocol.Jam) -> bool {
		if a.started_at != b.started_at {
			return a.started_at < b.started_at
		}
		return a.id < b.id
	})
	return out[:]
}

store_get_jam_for_runtime :: proc(
	s: ^Store,
	jam_id: string,
	workspace_hint := "",
) -> (
	jam: protocol.Jam,
	http_status: int,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	j, ok := s.jams[jam_id]
	if !ok {
		return {}, 404, "sync not found"
	}
	if workspace_hint != "" && j.workspace_id != workspace_hint {
		return {}, 403, "forbidden: sync does not belong to requested workspace"
	}
	return hydrate_jam_locked(s, j), 200, ""
}

store_set_jam_transcribing :: proc(
	s: ^Store,
	jam_id: string,
	transcribing: bool,
	workspace_hint := "",
) -> (
	jam: protocol.Jam,
	member_actor_ids: []string,
	restrict_members: bool,
	changed: bool,
	http_status: int,
	err_msg: string,
) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	j, ok := s.jams[jam_id]
	if !ok {
		return {}, nil, false, false, 404, "sync not found"
	}
	if workspace_hint != "" && j.workspace_id != workspace_hint {
		return {}, nil, false, false, 403, "forbidden: sync does not belong to requested workspace"
	}
	if j.status != "active" {
		if transcribing {
			return {}, nil, false, false, 409, "sync has ended"
		}
		// Idempotent teardown when worker disconnects after Sync ended.
		j.transcribing = false
		s.jams[jam_id] = j
		return hydrate_jam_locked(s, j), nil, false, false, 200, ""
	}

	changed = j.transcribing != transcribing
	j.transcribing = transcribing
	s.jams[jam_id] = j

	if ch, cok := s.channels[j.channel_id]; cok && ch.kind != "public" {
		restrict_members = true
		member_actor_ids = collect_channel_member_ids_locked(s, ch.id, context.temp_allocator)
	}
	return hydrate_jam_locked(s, j), member_actor_ids, restrict_members, changed, 200, ""
}

@(private)
is_valid_sync_speaker_locked :: proc(s: ^Store, j: protocol.Jam, ch: protocol.Channel, speaker: protocol.Actor) -> bool {
	if speaker.workspace_id != j.workspace_id {
		return false
	}
	if j.started_by == speaker.id {
		return true
	}
	pk := jam_participant_key(j.id, speaker.id, context.temp_allocator)
	if _, was_participant := s.jam_participants[pk]; was_participant {
		return true
	}
	// Channel membership is the permission boundary for agents (#51).
	if speaker.kind == "agent" {
		_, is_member := s.members[member_key(ch.id, speaker.id)]
		return is_member
	}
	return can_access_channel_locked(s, speaker, ch)
}

@(private)
persist_final_transcript_locked :: proc(
	s: ^Store,
	j: protocol.Jam,
	event_actor_id: string,
	tr: protocol.Jam_Transcript,
) -> protocol.Event {
	append(&s.jam_transcripts, tr)
	if s.pg != nil {
		_ = pg_exec_checked(
			s.pg,
			"INSERT INTO jam_transcripts (id, jam_id, workspace_id, channel_id, speaker_actor_id, speaker_label, text, start_ms, end_ms, is_final, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)",
			{
				tr.id,
				tr.jam_id,
				tr.workspace_id,
				tr.channel_id,
				pq.opt_str(tr.speaker_actor_id),
				tr.speaker_label,
				tr.text,
				fmt.tprintf("%d", tr.start_ms),
				fmt.tprintf("%d", tr.end_ms),
				"true",
				fmt.tprintf("%d", tr.created_at),
			},
		)
	}
	evt := append_event_locked(s, j.workspace_id, j.channel_id, event_actor_id, "jam.transcript", tr)
	evaluate_sync_transcript_triggers_locked(s, j, tr, event_actor_id, evt.seq)
	return evt
}

// Service-authenticated transcript ingestion (Authorization: Bearer <AWEN_RUNTIME_SECRET>, no X-Awen-Act-As).
store_add_jam_transcript_runtime :: proc(
	s: ^Store,
	jam_id: string,
	speaker_actor_id: string,
	speaker_label: string,
	text: string,
	start_ms: i64,
	end_ms: i64,
	is_final: bool,
	workspace_hint := "",
) -> (
	tr: protocol.Jam_Transcript,
	evt: protocol.Event,
	member_actor_ids: []string,
	restrict_members: bool,
	http_status: int,
	err_msg: string,
) {
	clean_speaker := strings.trim_space(speaker_actor_id)
	if clean_speaker == "" {
		return {}, {}, nil, false, 400, "speaker_actor_id is required for runtime transcript ingestion"
	}
	if strings.trim_space(text) == "" {
		return {}, {}, nil, false, 400, "transcript text is required"
	}

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	j, ok := s.jams[jam_id]
	if !ok {
		return {}, {}, nil, false, 404, "sync not found"
	}
	if workspace_hint != "" && j.workspace_id != workspace_hint {
		return {}, {}, nil, false, 403, "forbidden: sync does not belong to requested workspace"
	}
	if j.status != "active" || j.ended_at != 0 {
		return {}, {}, nil, false, 409, "sync has ended"
	}
	ch, cok := s.channels[j.channel_id]
	if !cok {
		return {}, {}, nil, false, 404, "channel not found"
	}
	speaker, sok := s.actors[clean_speaker]
	if !sok || !is_valid_sync_speaker_locked(s, j, ch, speaker) {
		return {}, {}, nil, false, 403, "forbidden: speaker_actor_id must be a participant of this sync or member of its channel"
	}

	if ch.kind != "public" {
		restrict_members = true
		member_actor_ids = collect_channel_member_ids_locked(s, ch.id, context.temp_allocator)
	}

	now := protocol.now_unix()
	label := strings.trim_space(speaker_label)
	if label == "" {
		label = speaker.display_name if speaker.display_name != "" else speaker.handle
	}

	if !is_final {
		tr = protocol.Jam_Transcript{
			id               = protocol.new_id("tr", context.temp_allocator),
			jam_id           = strings.clone(j.id, context.temp_allocator),
			workspace_id     = strings.clone(j.workspace_id, context.temp_allocator),
			channel_id       = strings.clone(j.channel_id, context.temp_allocator),
			speaker_actor_id = strings.clone(speaker.id, context.temp_allocator),
			speaker_label    = strings.clone(label, context.temp_allocator),
			text             = strings.clone(text, context.temp_allocator),
			start_ms         = start_ms,
			end_ms           = end_ms,
			is_final         = false,
			created_at       = now,
		}
		return tr, {}, member_actor_ids, restrict_members, 200, ""
	}

	tr = protocol.Jam_Transcript{
		id               = protocol.new_id("tr"),
		jam_id           = strings.clone(j.id),
		workspace_id     = strings.clone(j.workspace_id),
		channel_id       = strings.clone(j.channel_id),
		speaker_actor_id = strings.clone(speaker.id),
		speaker_label    = strings.clone(label),
		text             = strings.clone(text),
		start_ms         = start_ms,
		end_ms           = end_ms,
		is_final         = true,
		created_at       = now,
	}
	evt = persist_final_transcript_locked(s, j, speaker.id, tr)
	return tr, evt, member_actor_ids, restrict_members, 201, ""
}

// Actor-authenticated transcript ingestion supporting interim (ephemeral) and final (persisted) segments.
store_add_jam_transcript_actor :: proc(
	s: ^Store,
	actor: protocol.Actor,
	jam_id: string,
	speaker_actor_id: string,
	speaker_label: string,
	text: string,
	start_ms: i64,
	end_ms: i64,
	is_final: bool,
) -> (
	tr: protocol.Jam_Transcript,
	evt: protocol.Event,
	member_actor_ids: []string,
	restrict_members: bool,
	http_status: int,
	err_msg: string,
) {
	if strings.trim_space(text) == "" {
		return {}, {}, nil, false, 400, "transcript text is required"
	}

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)

	j, ok := s.jams[jam_id]
	if !ok {
		return {}, {}, nil, false, 404, "jam not found"
	}
	ch, cok := s.channels[j.channel_id]
	if !cok || ch.workspace_id != actor.workspace_id {
		return {}, {}, nil, false, 404, "jam not found"
	}
	// Channel membership is the permission boundary for agents (#51).
	if actor.kind == "agent" {
		if _, is_member := s.members[member_key(ch.id, actor.id)]; !is_member {
			return {}, {}, nil, false, 403, "forbidden: agent is not a member of channel"
		}
	} else if !can_access_channel_locked(s, actor, ch) {
		return {}, {}, nil, false, 404, "jam not found"
	}
	if j.status != "active" || j.ended_at != 0 {
		return {}, {}, nil, false, 409, "sync has ended"
	}

	clean_speaker := strings.trim_space(speaker_actor_id)
	if clean_speaker == "" {
		clean_speaker = actor.id
	}
	resolved_speaker: protocol.Actor
	has_resolved_speaker := false
	if clean_speaker != actor.id {
		if !actor_is_workspace_admin_locked(s, actor) {
			return {}, {}, nil, false, 403, "forbidden: only workspace admins can attribute transcripts to another speaker"
		}
		sp, sp_ok := s.actors[clean_speaker]
		if !sp_ok || sp.workspace_id != j.workspace_id {
			return {}, {}, nil, false, 400, "invalid speaker_actor_id: actor not found in workspace"
		}
		if !is_valid_sync_speaker_locked(s, j, ch, sp) {
			return {}, {}, nil, false, 403, "forbidden: speaker_actor_id must be a participant of this sync or member of its channel"
		}
		resolved_speaker = sp
		has_resolved_speaker = true
	} else {
		resolved_speaker = actor
		has_resolved_speaker = true
	}

	if ch.kind != "public" {
		restrict_members = true
		member_actor_ids = collect_channel_member_ids_locked(s, ch.id, context.temp_allocator)
	}

	now := protocol.now_unix()
	label := strings.trim_space(speaker_label)
	if label == "" {
		if has_resolved_speaker {
			label = resolved_speaker.display_name if resolved_speaker.display_name != "" else resolved_speaker.handle
		} else {
			label = actor.display_name if actor.display_name != "" else actor.handle
		}
	}

	if !is_final {
		tr = protocol.Jam_Transcript{
			id               = protocol.new_id("tr", context.temp_allocator),
			jam_id           = strings.clone(j.id, context.temp_allocator),
			workspace_id     = strings.clone(j.workspace_id, context.temp_allocator),
			channel_id       = strings.clone(j.channel_id, context.temp_allocator),
			speaker_actor_id = strings.clone(clean_speaker, context.temp_allocator),
			speaker_label    = strings.clone(label, context.temp_allocator),
			text             = strings.clone(text, context.temp_allocator),
			start_ms         = start_ms,
			end_ms           = end_ms,
			is_final         = false,
			created_at       = now,
		}
		return tr, {}, member_actor_ids, restrict_members, 200, ""
	}

	tr = protocol.Jam_Transcript{
		id               = protocol.new_id("tr"),
		jam_id           = strings.clone(j.id),
		workspace_id     = strings.clone(j.workspace_id),
		channel_id       = strings.clone(j.channel_id),
		speaker_actor_id = strings.clone(clean_speaker),
		speaker_label    = strings.clone(label),
		text             = strings.clone(text),
		start_ms         = start_ms,
		end_ms           = end_ms,
		is_final         = true,
		created_at       = now,
	}
	evt = persist_final_transcript_locked(s, j, actor.id, tr)
	return tr, evt, member_actor_ids, restrict_members, 201, ""
}

// Broadcasts an ephemeral interim `jam.transcript` frame over WebSocket (never persisted).
hub_broadcast_interim_transcript :: proc(
	h: ^Hub,
	tr: protocol.Jam_Transcript,
	fallback_actor_id := "",
	member_actor_ids: []string = nil,
	restrict_members := false,
) {
	Interim_Transcript_Ephemeral :: struct {
		op:         string                  `json:"op"`,
		type:       string                  `json:"type"`,
		channel_id: string                  `json:"channel_id"`,
		actor_id:   string                  `json:"actor_id,omitempty"`,
		jam_id:     string                  `json:"jam_id"`,
		is_final:   bool                    `json:"is_final"`,
		payload:    protocol.Jam_Transcript `json:"payload"`,
		ts:         i64                     `json:"ts"`,
	}

	aid := tr.speaker_actor_id if tr.speaker_actor_id != "" else fallback_actor_id
	data, err := json.marshal(
		Interim_Transcript_Ephemeral{
			op         = "ephemeral",
			type       = "jam.transcript",
			channel_id = tr.channel_id,
			actor_id   = aid,
			jam_id     = tr.jam_id,
			is_final   = false,
			payload    = tr,
			ts         = tr.created_at,
		},
		allocator = context.temp_allocator,
	)
	if err != nil {
		return
	}
	hub_send_channel_frame(h, tr.workspace_id, tr.channel_id, data, member_actor_ids, restrict_members)
}

// Broadcasts an ephemeral `jam.transcribing` frame when a Sync's live transcription status changes.
hub_broadcast_jam_transcribing :: proc(
	h: ^Hub,
	jam: protocol.Jam,
	member_actor_ids: []string = nil,
	restrict_members := false,
) {
	Jam_Transcribing_Ephemeral :: struct {
		op:                  string       `json:"op"`,
		type:                string       `json:"type"`,
		channel_id:          string       `json:"channel_id"`,
		jam_id:              string       `json:"jam_id"`,
		transcribing:        bool         `json:"transcribing"`,
		listening_agent_ids: []string     `json:"listening_agent_ids,omitempty"`,
		payload:             protocol.Jam `json:"payload"`,
		ts:                  i64          `json:"ts"`,
	}

	data, err := json.marshal(
		Jam_Transcribing_Ephemeral{
			op                  = "ephemeral",
			type                = "jam.transcribing",
			channel_id          = jam.channel_id,
			jam_id              = jam.id,
			transcribing        = jam.transcribing,
			listening_agent_ids = jam.listening_agent_ids,
			payload             = jam,
			ts                  = protocol.now_unix(),
		},
		allocator = context.temp_allocator,
	)
	if err != nil {
		return
	}
	hub_send_channel_frame(h, jam.workspace_id, jam.channel_id, data, member_actor_ids, restrict_members)
}

// Broadcasts an updated `jam.transcribing` frame with refreshed `listening_agent_ids` when an
// agent's membership changes in `channel_id` while a transcribing Sync is active.
server_broadcast_channel_sync_listening_update :: proc(
	srv: ^Server,
	channel_id: string,
	target_actor_id := "",
) {
	if channel_id == "" {
		return
	}
	hydrated: protocol.Jam
	member_actor_ids: []string
	restrict_members := false
	should_broadcast := false
	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		if target_actor_id != "" {
			if target, tok := srv.store.actors[target_actor_id]; !tok || target.kind != "agent" {
				return
			}
		}
		j, found := find_active_jam_in_channel_locked(&srv.store, channel_id)
		if !found || !j.transcribing {
			return
		}
		hydrated = hydrate_jam_locked(&srv.store, j, context.temp_allocator)
		if ch, cok := srv.store.channels[j.channel_id]; cok && ch.kind != "public" {
			restrict_members = true
			member_actor_ids = collect_channel_member_ids_locked(&srv.store, ch.id, context.temp_allocator)
		}
		should_broadcast = true
	}
	if should_broadcast {
		hub_broadcast_jam_transcribing(&srv.hub, hydrated, member_actor_ids, restrict_members)
	}
}

// Broadcasts updated `jam.transcribing` frames for every channel with an active transcribing Sync
// where `agent_actor_id` is a member (e.g., when `profile.enabled` is toggled mid-Sync).
server_broadcast_agent_sync_listening_updates :: proc(
	srv: ^Server,
	agent_actor_id: string,
) {
	if agent_actor_id == "" {
		return
	}
	Update :: struct {
		jam:              protocol.Jam,
		member_actor_ids: []string,
		restrict_members: bool,
	}
	updates := make([dynamic]Update, 0, 4, context.temp_allocator)
	{
		sync.mutex_lock(&srv.store.mu)
		defer sync.mutex_unlock(&srv.store.mu)
		for _, j in srv.store.jams {
			if j.status != "active" || !j.transcribing {
				continue
			}
			if _, is_member := srv.store.members[member_key(j.channel_id, agent_actor_id)]; !is_member {
				continue
			}
			upd := Update{
				jam = hydrate_jam_locked(&srv.store, j, context.temp_allocator),
			}
			if ch, cok := srv.store.channels[j.channel_id]; cok && ch.kind != "public" {
				upd.restrict_members = true
				upd.member_actor_ids = collect_channel_member_ids_locked(&srv.store, ch.id, context.temp_allocator)
			}
			append(&updates, upd)
		}
	}
	for u in updates {
		hub_broadcast_jam_transcribing(&srv.hub, u.jam, u.member_actor_ids, u.restrict_members)
	}
}

// Broadcasts a channel-scoped ephemeral frame strictly to channel members when the channel is private/DM.
hub_broadcast_ephemeral_to_channel_members :: proc(
	srv: ^Server,
	workspace_id, channel_id, kind, actor_id: string,
) {
	Ephemeral :: struct {
		op:         string `json:"op"`,
		type:       string `json:"type"`,
		channel_id: string `json:"channel_id,omitempty"`,
		actor_id:   string `json:"actor_id"`,
		ts:         i64    `json:"ts"`,
	}
	data, err := json.marshal(
		Ephemeral{
			op         = "ephemeral",
			type       = kind,
			channel_id = channel_id,
			actor_id   = actor_id,
			ts         = protocol.now_unix(),
		},
		allocator = context.temp_allocator,
	)
	if err != nil {
		return
	}

	restrict_members := false
	member_actor_ids: []string = nil
	{
		sync.mutex_lock(&srv.store.mu)
		if ch, cok := srv.store.channels[channel_id]; cok && ch.workspace_id == workspace_id {
			if ch.kind != "public" {
				restrict_members = true
				member_actor_ids = collect_channel_member_ids_locked(&srv.store, ch.id, context.temp_allocator)
			}
		} else {
			restrict_members = true
		}
		sync.mutex_unlock(&srv.store.mu)
	}

	hub_send_channel_frame(&srv.hub, workspace_id, channel_id, data, member_actor_ids, restrict_members)
}

@(private)
hub_send_channel_frame :: proc(
	h: ^Hub,
	workspace_id: string,
	channel_id: string,
	data: []byte,
	member_actor_ids: []string,
	restrict_members: bool,
) {
	frame := protocol.encode_ws_frame(.Text, data, nil, context.temp_allocator)

	sync.mutex_lock(&h.mu)
	targets := make([dynamic]^Ws_Client, context.temp_allocator)
	for _, c in h.clients {
		if c.closed || c.workspace_id != workspace_id {
			continue
		}
		if len(c.channels) > 0 && !(channel_id in c.channels) {
			continue
		}
		if restrict_members {
			allowed := false
			for mid in member_actor_ids {
				if c.actor_id == mid {
					allowed = true
					break
				}
			}
			if !allowed {
				continue
			}
		}
		sync.atomic_add(&c.refs, 1)
		append(&targets, c)
	}
	sync.mutex_unlock(&h.mu)

	for c in targets {
		sync.mutex_lock(&c.send_mu)
		if !c.closed {
			_ = protocol.send_all(c.sock, frame)
		}
		sync.mutex_unlock(&c.send_mu)
		ws_client_release(c)
	}
}

// Handles runtime-only Sync endpoints under `/v1/runtime/jams...` (runtime secret already verified).
handle_runtime_jams_route :: proc(srv: ^Server, req: Http_Request, segs: []string) -> Http_Response {
	explicit_ws := ""
	if ws_hdr, has_ws := get_header_ci(req, "x-awen-workspace"); has_ws {
		explicit_ws = strings.trim_space(ws_hdr)
	}

	// GET /v1/runtime/jams[?workspace_id=<ws_id>]
	if len(segs) == 3 && req.method == "GET" {
		ws_filter := strings.trim_space(query_param(req.query, "workspace_id"))
		if ws_filter == "" {
			ws_filter = explicit_ws
		}
		Resp :: struct {
			jams: []protocol.Jam `json:"jams"`,
		}
		return json_response(200, Resp{jams = store_list_runtime_active_jams(&srv.store, ws_filter)})
	}

	if len(segs) == 5 && req.method == "POST" {
		jam_id := segs[3]
		action := segs[4]

		switch action {
		case "token":
			jam, status, serr := store_get_jam_for_runtime(&srv.store, jam_id, explicit_ws)
			if serr != "" {
				return json_error(status, serr)
			}
			if jam.status != "active" {
				return json_error(409, "sync has ended")
			}
			if strings.trim_space(srv.cfg.livekit_api_key) == "" || strings.trim_space(srv.cfg.livekit_api_secret) == "" {
				return json_error(503, "LiveKit credentials are not configured")
			}
			Body :: struct {
				identity:     string `json:"identity"`,
				display_name: string `json:"display_name"`,
			}
			b: Body
			if len(req.body) > 0 {
				if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
					return json_error(400, "invalid JSON body")
				}
			}
			identity := strings.trim_space(b.identity)
			if identity == "" {
				identity = fmt.tprintf("awen_stt_%s", jam.id)
			}
			display_name := strings.trim_space(b.display_name)
			if display_name == "" {
				display_name = "Awen Transcription"
			}
			lk_token, tok_ok := protocol.mint_livekit_subscriber_token(
				srv.cfg.livekit_api_key,
				srv.cfg.livekit_api_secret,
				identity,
				display_name,
				jam.livekit_room,
				3600,
				context.temp_allocator,
			)
			if !tok_ok {
				return json_error(500, "failed to mint LiveKit subscriber token")
			}
			Token_Resp :: struct {
				jam:         protocol.Jam `json:"jam"`,
				livekit_url: string       `json:"livekit_url"`,
				token:       string       `json:"token"`,
				identity:    string       `json:"identity"`,
			}
			return json_response(200, Token_Resp{
				jam         = jam,
				livekit_url = srv.cfg.livekit_url,
				token       = lk_token,
				identity    = identity,
			})

		case "transcribing":
			Body :: struct {
				transcribing: Maybe(bool) `json:"transcribing"`,
			}
			b: Body
			if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
				return json_error(400, "invalid JSON body")
			}
			flag, has_flag := b.transcribing.?
			if !has_flag {
				return json_error(400, "transcribing boolean is required")
			}
			jam, member_ids, restrict, changed, status, serr := store_set_jam_transcribing(&srv.store, jam_id, flag, explicit_ws)
			if serr != "" {
				return json_error(status, serr)
			}
			if changed {
				hub_broadcast_jam_transcribing(&srv.hub, jam, member_ids, restrict)
			}
			return json_response(200, jam)
		}
	}

	return json_error(404, "not found")
}

// Handles `POST /v1/jams/:id/transcripts` when authenticated via `Authorization: Bearer <AWEN_RUNTIME_SECRET>`
// WITHOUT `X-Awen-Act-As` (service-level STT worker ingestion).
handle_runtime_jam_transcript :: proc(srv: ^Server, req: Http_Request, jam_id: string) -> Http_Response {
	explicit_ws := ""
	if ws_hdr, has_ws := get_header_ci(req, "x-awen-workspace"); has_ws {
		explicit_ws = strings.trim_space(ws_hdr)
	}

	Body :: struct {
		speaker_actor_id: string      `json:"speaker_actor_id"`,
		speaker_label:    string      `json:"speaker_label"`,
		text:             string      `json:"text"`,
		start_ms:         i64         `json:"start_ms"`,
		end_ms:           i64         `json:"end_ms"`,
		is_final:         Maybe(bool) `json:"is_final"`,
	}
	b: Body
	if err := json.unmarshal(transmute([]byte)req.body, &b, allocator = context.temp_allocator); err != nil {
		return json_error(400, "invalid JSON body")
	}
	is_final := b.is_final.? or_else true

	tr, evt, member_ids, restrict, status, serr := store_add_jam_transcript_runtime(
		&srv.store,
		jam_id,
		b.speaker_actor_id,
		b.speaker_label,
		b.text,
		b.start_ms,
		b.end_ms,
		is_final,
		explicit_ws,
	)
	if serr != "" {
		return json_error(status, serr)
	}
	if !is_final {
		hub_broadcast_interim_transcript(&srv.hub, tr, "", member_ids, restrict)
		return json_response(200, tr)
	}
	hub_broadcast_event_to_channel_members(srv, evt)
	server_notify_triggers_for_seq(srv, evt.seq)
	return json_response(201, tr)
}

// Checks whether a request is a service-authenticated transcript ingestion call
// (`Authorization: Bearer <AWEN_RUNTIME_SECRET>` without `X-Awen-Act-As`).
is_runtime_service_transcript_request :: proc(srv: ^Server, req: Http_Request, segs: []string) -> bool {
	if req.method != "POST" || len(segs) != 4 || segs[1] != "jams" || segs[3] != "transcripts" {
		return false
	}
	if _, has_act_as := get_header_ci(req, "x-awen-act-as"); has_act_as {
		return false
	}
	auth_bearer := extract_authorization_bearer(req)
	return runtime_secret_matches(auth_bearer, srv.cfg.runtime_secret)
}
