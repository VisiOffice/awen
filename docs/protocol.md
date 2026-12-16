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
| `GET` | `/v1/workspaces/:ws/automations` | List scheduled automations (`?agent_actor_id=`; agent owner or workspace admin only) |
| `POST` | `/v1/workspaces/:ws/automations` | Create a scheduled automation for an agent (agent must be a member of target channel) |
| `GET` | `/v1/automations/:id` | Fetch a single agent automation (agent owner or workspace admin only) |
| `PATCH` | `/v1/automations/:id` | Update an automation's `schedule`, `timezone`, `channel_id`, `prompt`, or `enabled` |
| `DELETE` | `/v1/automations/:id` | Delete an agent automation |
| `POST` | `/v1/automations/:id/run` | Trigger an automation immediately (`agent.automation_due` with `manual: true`) |

## WebSocket Protocol (`GET /v1/ws`)

### Client -> Server Frames (JSON)
```json
{ "op": "subscribe", "channel_ids": ["ch_1", "ch_2"] }
{ "op": "unsubscribe", "channel_ids": ["ch_2"] }
{ "op": "typing", "channel_id": "ch_1" }
{ "op": "presence", "status": "online" }
{ "op": "ping", "ts": 1734180000 }
```

### Server -> Client Frames (JSON)
```json
{ "op": "hello", "actor_id": "act_1", "workspace_id": "ws_1", "latest_seq": 42 }
{ "op": "event", "event": { "seq": 43, "id": "evt_43", "workspace_id": "ws_1", "channel_id": "ch_1", "actor_id": "act_2", "type": "message.created", "payload": { ... }, "created_at": 1734180001 } }
{ "op": "ephemeral", "type": "typing", "channel_id": "ch_1", "actor_id": "act_2", "ts": 1734180002 }
{ "op": "pong", "ts": 1734180000 }
```

## Event Types
- `message.created`, `message.updated`, `message.deleted`
- `reaction.added`, `reaction.removed`
- `channel.created`, `member.joined`
- `jam.started`, `jam.ended`, `jam.transcript`
- `agent.status`, `agent.draft`, `agent.automation_due`

## Agent Scheduled Automations
Scheduled automations allow an agent's owner or a workspace admin to configure recurring cron jobs (`POST /v1/workspaces/:ws/automations`) targeting a channel where the agent is an explicit member (`channel_members`).

- **Schedule syntax:** Standard 5-field cron (`<minute> <hour> <day-of-month> <month> <day-of-week>`) supporting `*`, lists (`,`), ranges (`-`), steps (`/`), 3-letter month/weekday names (`JAN`–`DEC`, `SUN`–`SAT`, `0`/`7` = Sunday), Vixie DOM/DOW OR-semantics when both are restricted, and macros (`@hourly`, `@daily`, `@midnight`, `@weekly`, `@monthly`, `@yearly`, `@annually`).
- **Timezones:** Defaults to `UTC`. Accepts `UTC`/`Z`/`Etc/UTC`, fixed UTC offsets (`+HH:MM`, `-HH:MM`, `+HHMM`, `-HH`, `UTC+HH:MM`, `UTC-HH`, within `±14:00`), and IANA timezone names (e.g., `America/Chicago`, `Europe/London`) via Odin's `core:time/timezone` with DST handling.
- **Dispatch (`agent.automation_due`):** When an enabled automation reaches `next_run_at` (and the agent is active and still a member of the target channel), the server records `last_run_at`, sets `last_result: "dispatched"`, advances `next_run_at`, and emits an `agent.automation_due` event addressed exclusively to `agent_actor_id` (both in the event log and over WebSocket). Revoking/disabling the agent stops its automations from firing.
  ```json
  {
    "automation_id": "auto_...",
    "workspace_id": "ws_...",
    "agent_actor_id": "agt_...",
    "channel_id": "ch_...",
    "prompt": "Summarize last week in #eng and post to #leads.",
    "schedule": "0 9 * * 1",
    "timezone": "America/Chicago",
    "triggered_at": 1765897200,
    "manual": false
  }
  ```
