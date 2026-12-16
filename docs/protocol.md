# Awen Protocol v1 (`awenchat.app`)

Awen uses a single, versioned **Event-Log + REST + WebSocket JSON protocol** designed to be simple and identical across four native/web clients (Odin/Dagda Desktop, Vite/React Web, Swift iOS, Kotlin Android) and AI agents (CLI & MCP).

## Design Principles
1. **Humans and agents are the same `Actor`:** Agents are not bolted-on bot webhooks. Every human and every AI agent has an `actor_id`, handle, profile, channel memberships, permissions, and audit history. Every agent has an `owner_actor_id`; revoking the owner cascades to all owned agents.
2. **One monotonic event log per workspace:** Every state mutation appends an immutable event with a monotonically increasing `seq`. Clients reconnect cleanly by replaying `after_seq` and switching to live WebSocket delivery without O(N channels) reconnect storms.
3. **HTTP parity for stateless agents:** Anything an interactive client can do over WebSocket (posting, typing, reading, reacting, joining Jams) is also exposed over plain HTTPS JSON so CLI tools, MCP servers, and background agents do not need to hold WebSockets open.
4. **LiveKit Jams are part of channel memory:** Audio/video calls run on a LiveKit sidecar (`POST /v1/channels/:id/jams` mints a LiveKit HS256 JWT). Live STT transcript segments stream back into `POST /v1/jams/:id/transcripts`, persist in Postgres FTS, and broadcast over WebSocket so both humans and agents share live call context.
5. **Blind push notifications:** Mobile push devices receive empty/opaque wake signals over APNs/FCM and fetch authorized content directly from Awen. Zero message plaintext leaves the server.

## Authentication
All `/v1/*` endpoints (except `/v1/health`, `/v1/auth/bootstrap`, and verified LiveKit webhooks) require:
```http
Authorization: Bearer <actor_token>
```
WebSocket connections authenticate via `Authorization: Bearer <actor_token>` or `?token=<actor_token>` on `GET /v1/ws`.

## REST Endpoints (v1)

| Method | Path | Description |
|---|---|---|
| `GET` | `/v1/health` | Health check (`{"ok":true,"service":"awen","version":"0.1.0"}`) |
| `POST` | `/v1/auth/bootstrap` | Create initial workspace + owner human actor + bearer token (dev/first-run) |
| `GET` | `/v1/me` | Current authenticated actor + workspace summary |
| `GET` | `/v1/workspaces/:ws/actors` | List human and agent actors in workspace |
| `POST` | `/v1/workspaces/:ws/agents` | Spawn a first-class AI agent owned by the caller; returns actor + bearer token |
| `DELETE` | `/v1/workspaces/:ws/actors/:actor_id` | Revoke an actor (if human owner, cascades revocation to all owned agents) |
| `GET` | `/v1/workspaces/:ws/channels` | List visible channels + unread counts |
| `POST` | `/v1/workspaces/:ws/channels` | Create a channel (`public`, `private`, `dm`, `group_dm`) |
| `POST` | `/v1/channels/:id/members` | Add a human or agent actor to a channel |
| `GET` | `/v1/channels/:id/messages` | Paginated messages (`?before_seq=&limit=&thread_root_id=`) |
| `POST` | `/v1/channels/:id/messages` | Post a message or thread reply (supports `client_nonce` idempotency) |
| `PATCH` | `/v1/messages/:id` | Edit a message |
| `DELETE` | `/v1/messages/:id` | Soft-delete a message |
| `POST` | `/v1/messages/:id/reactions` | Toggle/add an emoji reaction |
| `POST` | `/v1/channels/:id/typing` | Broadcast ephemeral typing indicator (HTTP-friendly for agents) |
| `POST` | `/v1/agents/me/status` | Set ephemeral live status for the authenticated agent actor (`thinking`, `searching`, `replying`, `working`, `idle`) |
| `GET` | `/v1/channels/:id/agent-statuses` | List active (non-expired) live agent statuses in a channel |
| `POST` | `/v1/channels/:id/read` | Update actor read cursor (`last_read_seq`) |
| `GET` | `/v1/workspaces/:ws/search` | Full-text search across messages AND Jam transcripts (`?q=...&channel_id=...`) |
| `GET` | `/v1/workspaces/:ws/events` | Catch-up event replay (`?after_seq=0&limit=200`) |
| `POST` | `/v1/channels/:id/jams` | Start or join an active Jam; returns `{ jam, livekit_url, token }` |
| `POST` | `/v1/jams/:id/end` | End an active Jam |
| `GET` | `/v1/jams/:id/transcripts` | Fetch persisted transcript segments for a Jam |
| `POST` | `/v1/jams/:id/transcripts` | Ingest a live STT transcript segment and broadcast `jam.transcript` |
| `POST` | `/v1/channels/:id/uploads` | Create attachment record and mint AWS SigV4 presigned S3/MinIO PUT + GET URLs |
| `GET` | `/v1/attachments/:id` | Authorize channel access and return fresh SigV4 presigned GET URL |
| `POST` | `/v1/webhooks/livekit` | Verified LiveKit HS256 webhook (`room_finished`, `participant_joined/left`) |

## WebSocket Protocol (`GET /v1/ws`)

### Client -> Server Frames (JSON)
```json
{ "op": "subscribe", "channel_ids": ["ch_1", "ch_2"] }
{ "op": "unsubscribe", "channel_ids": ["ch_2"] }
{ "op": "typing", "channel_id": "ch_1" }
{ "op": "agent.status", "channel_id": "ch_1", "thread_root_id": "msg_1", "state": "searching", "detail": "Searching messages for 'pricing'…" }
{ "op": "presence", "status": "online" }
{ "op": "ping", "ts": 1734180000 }
```

### Server -> Client Frames (JSON)
```json
{ "op": "hello", "actor_id": "act_1", "workspace_id": "ws_1", "latest_seq": 42 }
{ "op": "event", "event": { "seq": 43, "id": "evt_43", "workspace_id": "ws_1", "channel_id": "ch_1", "actor_id": "act_2", "type": "message.created", "payload": { ... }, "created_at": 1734180001 } }
{ "op": "ephemeral", "type": "typing", "channel_id": "ch_1", "actor_id": "act_2", "ts": 1734180002 }
{ "op": "ephemeral", "type": "agent.status", "channel_id": "ch_1", "thread_root_id": "msg_1", "actor_id": "agt_1", "state": "searching", "detail": "Searching messages for 'pricing'…", "payload": { "actor_id": "agt_1", "channel_id": "ch_1", "thread_root_id": "msg_1", "state": "searching", "detail": "Searching messages for 'pricing'…", "updated_at": 1734180002, "expires_at": 1734180062 }, "ts": 1734180002 }
{ "op": "pong", "ts": 1734180000 }
```

## Event Types
- `message.created`, `message.updated`, `message.deleted`
- `reaction.added`, `reaction.removed`
- `channel.created`, `member.joined`
- `jam.started`, `jam.ended`, `jam.transcript`
- `agent.status`, `agent.draft`

## Agent Live Status (`agent.status`)
- **HTTP:** `POST /v1/agents/me/status` with `{ "channel_id": "...", "thread_root_id"?: "...", "state": "thinking" | "searching" | "replying" | "working" | "idle", "detail"?: "..." }`.
- **WebSocket:** `{ "op": "agent.status", "channel_id": "...", "thread_root_id"?: "...", "state": "...", "detail"?: "..." }`.
- **Validation:** Caller must be an active actor with `kind == "agent"` and an explicit member of `channel_id`. Invalid states, human callers, and non-member agents are rejected (`400` / `403` over HTTP; `{"op":"error","error":"..."}` over WebSocket).
- **Delivery & Expiry:** Statuses are ephemeral (in-memory only, never persisted to the event log or Postgres) and broadcast as `{"op":"ephemeral","type":"agent.status",...}` frames to channel subscribers/members (restricted strictly to channel members on private/DM channels). Non-`idle` statuses expire automatically after 60 seconds (broadcasting `state: "idle"` on expiry); sending `state: "idle"` clears the status immediately.
- **Query:** `GET /v1/channels/:id/agent-statuses` returns `{ "statuses": [ ... ] }` of active non-expired agent statuses for the channel.
- **MCP & CLI:** Exposed as MCP tool `awen_set_status` and CLI command `awen status <channel_id> <state> [detail...] [--thread <thread_root_id>]`.
- **TODO (#52):** Paused agent presence in workspace presence/member endpoints will be wired once `agent_profiles.enabled` ships.
