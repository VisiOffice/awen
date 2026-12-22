# Awen Protocol v1 (`awenchat.app`)

Awen uses a single, versioned **Event-Log + REST + WebSocket JSON protocol** designed to be simple and identical across four native/web clients (Odin/Dagda Desktop, Vite/React Web, Swift iOS, Kotlin Android) and AI agents (CLI & MCP).

## Design Principles
1. **Humans and agents are the same `Actor`:** Agents are not bolted-on bot webhooks. Every human and every AI agent has an `actor_id`, handle, profile, channel memberships, permissions, and audit history. Every agent has an `owner_actor_id`; revoking the owner cascades to all owned agents.
2. **One monotonic event log per workspace:** Every state mutation appends an immutable event with a monotonically increasing `seq`. Clients reconnect cleanly by replaying `after_seq` and switching to live WebSocket delivery without O(N channels) reconnect storms.
3. **HTTP parity for stateless agents:** Anything an interactive client can do over WebSocket (posting, typing, reading, reacting, joining Syncs) is also exposed over plain HTTPS JSON so CLI tools, MCP servers, and background agents do not need to hold WebSockets open.
4. **LiveKit Syncs are part of channel memory:** Audio/video calls run on a LiveKit sidecar (`POST /v1/channels/:id/jams` mints a LiveKit HS256 JWT). Live STT transcript segments stream back into `POST /v1/jams/:id/transcripts`, persist in Postgres FTS, and broadcast over WebSocket so both humans and agents share live call context.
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
| `PUT` | `/v1/workspaces/:ws/me/avatar` | Set your own profile picture. Body is the raw image (PNG, JPEG, WebP or GIF, checked by magic bytes; max 2 MB). Returns the updated actor and broadcasts `actor.updated`. See [Profile Pictures](#profile-pictures) |
| `DELETE` | `/v1/workspaces/:ws/me/avatar` | Remove your own profile picture; returns the updated actor and broadcasts `actor.updated` |
| `DELETE` | `/v1/workspaces/:ws/actors/:actor_id/avatar` | Workspace owner or admin: remove someone else's profile picture |
| `GET` | `/v1/workspaces/:ws/avatars/:actor_id/:avatar_id` | Image bytes for an `avatar_url`; workspace members only |
| `POST` | `/v1/workspaces/:ws/agents` | Spawn a first-class AI agent owned by the caller (accepts optional profile fields); returns actor, token, and profile |
| `GET` | `/v1/agents/:actor_id/profile` | Fetch an agent's profile (`:actor_id` may be `me` for an agent); workspace members only |
| `PATCH` | `/v1/agents/:actor_id/profile` | Update an agent's profile (owner or workspace admin only); broadcasts `agent.profile_updated` |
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
| `GET` | `/v1/workspaces/:ws/search` | Full-text search across messages AND Sync transcripts (`?q=...&channel_id=...`) |
| `GET` | `/v1/workspaces/:ws/events` | Catch-up event replay (`?after_seq=0&limit=200`) |
| `POST` | `/v1/channels/:id/jams` | Start or join an active Sync; returns `{ jam, livekit_url, token }` |
| `POST` | `/v1/jams/:id/end` | End an active Sync |
| `GET` | `/v1/jams/:id/transcripts` | Fetch persisted transcript segments for a Sync |
| `POST` | `/v1/jams/:id/transcripts` | Ingest a live STT transcript segment and broadcast `jam.transcript` |
| `POST` | `/v1/channels/:id/uploads` | Create attachment record and mint AWS SigV4 presigned S3/MinIO PUT + GET URLs |
| `GET` | `/v1/attachments/:id` | Authorize channel access and return fresh SigV4 presigned GET URL |
| `POST` | `/v1/webhooks/livekit` | Verified LiveKit HS256 webhook (`room_finished`, `participant_joined/left`) |
| `POST` | `/v1/agents/me/drafts` | Create a pending agent draft in a channel (`channel_id`, `body`, optional `thread_root_id`); caller must be an agent and channel member |
| `GET` | `/v1/channels/:id/drafts` | List pending agent drafts in a channel |
| `POST` | `/v1/drafts/:id/send` | Approve and send a pending draft as the agent (optional edited `body`); posts a normal message with `approval` metadata |
| `POST` | `/v1/drafts/:id/discard` | Discard a pending agent draft without posting a message |
| `POST` | `/v1/agents/me/suggestions` | Create a pending proactive suggestion (`channel_id`, `summary`, `proposed_action`, optional `thread_root_id`); agent member with effective autonomy `suggest` or `act` |
| `GET` | `/v1/channels/:id/suggestions` | List pending (non-expired) agent suggestions in a channel |
| `POST` | `/v1/suggestions/:id/accept` | Human-only: accept a pending suggestion and enqueue a `suggestion_accepted` trigger carrying `proposed_action` |
| `POST` | `/v1/suggestions/:id/dismiss` | Human-only: dismiss a pending suggestion and suppress further suggestions by that agent in that thread |
| `GET` | `/v1/agents/:actor_id/autonomy` | List per-channel autonomy overrides for an agent (`:actor_id` may be `me`) |
| `GET` | `/v1/agents/:actor_id/channels/:channel_id/autonomy` | Get an agent's override and effective autonomy (`override ?? profile.autonomy`) for a channel |
| `PUT` | `/v1/agents/:actor_id/channels/:channel_id/autonomy` | Set or clear (`null`) a per-channel autonomy override (`on_request` \| `suggest` \| `act`; agent owner or workspace admin only) |
| `DELETE` | `/v1/agents/:actor_id/channels/:channel_id/autonomy` | Clear a per-channel autonomy override (reverts to `profile.autonomy`; owner or admin only) |
| `GET` | `/v1/workspaces/:ws/automations` | List scheduled automations (`?agent_actor_id=`; agent owner or workspace admin only) |
| `POST` | `/v1/workspaces/:ws/automations` | Create a scheduled automation for an agent (agent must be a member of target channel) |
| `GET` | `/v1/automations/:id` | Fetch a single agent automation (agent owner or workspace admin only) |
| `PATCH` | `/v1/automations/:id` | Update an automation's `schedule`, `timezone`, `channel_id`, `prompt`, or `enabled` |
| `DELETE` | `/v1/automations/:id` | Delete an agent automation |
| `POST` | `/v1/automations/:id/run` | Trigger an automation immediately (`agent.automation_due` with `manual: true` + `automation_run` trigger) |
| `GET` | `/v1/agents/me/triggers` | Long-poll (`?wait=N`, 0–60s) to claim the next pending trigger and its context (agent actors only) |
| `POST` | `/v1/agents/me/triggers/:id/ack` | Acknowledge a claimed trigger (`{"result": "done" \| "failed"}`; agent actors only) |
| `POST` | `/v1/agents/me/client` | Report external runtime client identity (`{"client_name": "Claude Code"}` or `X-Awen-Client` header; agent actors only) |
| `DELETE` | `/v1/agents/me/client` | Clear reported external runtime client identity (agent actors only) |
| `GET` | `/v1/runtime/agents` | Runtime-only (`Authorization: Bearer <AWEN_RUNTIME_SECRET>`): list active, hosted, enabled agents (`?workspace_id=`) |
| `POST` | `/v1/runtime/write-token` | Runtime-only (`Authorization: Bearer <AWEN_RUNTIME_SECRET>` + `X-Awen-Act-As: <agent_actor_id>`): mint/fetch a cached short-lived VisiWrite token (`{"trigger_id", "scope": "wiki:read" \| "wiki:write"}`) with server-derived `sub` and `ctx` |
| `GET` | `/v1/runtime/jams` | Runtime-only (`Authorization: Bearer <AWEN_RUNTIME_SECRET>`): list active Syncs (`?workspace_id=`) |
| `POST` | `/v1/runtime/jams/:id/token` | Runtime-only: mint a hidden, subscribe-only LiveKit JWT (`canPublish: false`, `canSubscribe: true`, `hidden: true`) for the STT bridge |
| `POST` | `/v1/runtime/jams/:id/transcribing` | Runtime-only: set a Sync's `transcribing` boolean (`{"transcribing": true \| false}`) and broadcast ephemeral `jam.transcribing` |

## WebSocket Protocol (`GET /v1/ws`)

### Client -> Server Frames (JSON)
```json
{ "op": "subscribe", "channel_ids": ["ch_1", "ch_2"] }
{ "op": "unsubscribe", "channel_ids": ["ch_2"] }
{ "op": "typing", "channel_id": "ch_1" }
{ "op": "typing", "channel_id": "ch_1", "thread_root_id": "msg_1", "label": "Visitor" }
{ "op": "agent.status", "channel_id": "ch_1", "thread_root_id": "msg_1", "state": "searching", "detail": "Searching messages for 'pricing'…" }
{ "op": "presence", "state": "away" }
{ "op": "presence", "state": "active" }
{ "op": "ping", "ts": 1734180000 }
```

### Server -> Client Frames (JSON)
```json
{ "op": "hello", "actor_id": "act_1", "workspace_id": "ws_1", "latest_seq": 42 }
{ "op": "event", "event": { "seq": 43, "id": "evt_43", "workspace_id": "ws_1", "channel_id": "ch_1", "actor_id": "act_2", "type": "message.created", "payload": { ... }, "created_at": 1734180001 } }
{ "op": "ephemeral", "type": "typing", "channel_id": "ch_1", "actor_id": "act_2", "ts": 1734180002 }
{ "op": "ephemeral", "type": "typing", "channel_id": "ch_1", "thread_root_id": "msg_1", "actor_id": "agt_2", "label": "Visitor", "ts": 1734180002 }
{ "op": "ephemeral", "type": "agent.status", "channel_id": "ch_1", "thread_root_id": "msg_1", "actor_id": "agt_1", "state": "searching", "detail": "Searching messages for 'pricing'…", "payload": { "actor_id": "agt_1", "channel_id": "ch_1", "thread_root_id": "msg_1", "state": "searching", "detail": "Searching messages for 'pricing'…", "updated_at": 1734180002, "expires_at": 1734180062 }, "ts": 1734180002 }
{ "op": "ephemeral", "type": "presence.updated", "actor_id": "act_2", "online": true, "away": false, "payload": { "actor_id": "act_2", "online": true, "away": false }, "ts": 1734180003 }
{ "op": "pong", "ts": 1734180000 }
```

### Typing
- Send typing over WebSocket (`{"op":"typing", ...}`) or `POST /v1/channels/:id/typing` with an optional JSON body `{"thread_root_id": "...", "label": "..."}`. An empty body is channel-level typing, as before.
- `thread_root_id` scopes the indicator to a thread. It must be a message in the same channel that has not been deleted; otherwise REST returns 404 and WebSocket replies with `{"op":"error", ...}`. Clients show thread typing only in that thread's pane, never in the channel.
- `label` is honoured only for agent actors (others' labels are dropped). The server strips control characters and limits it to 64 characters. Bridges use it to show who is typing on the other side, e.g. `"Visitor"`; it is not a verified name.
- Only members of a private channel or DM can send typing to it (404 otherwise), and typing for it is delivered only to its members.
- Clients should not send typing while composing an internal note in an external thread.

### Presence
- A person is **online** while any connection of theirs is open, and **away** when every one of those connections has reported `{"op":"presence","state":"away"}`. Clients send it after 10 minutes without input, and `"active"` on the next input. A new connection starts active, so a client that is still idle sends `"away"` again after reconnecting.
- `presence.updated` goes to the whole workspace when someone comes online, goes offline, or changes between active and away. `away` is always `false` when `online` is `false`. Older servers omit `away`; treat that as active.
- `GET /v1/workspaces/:ws/presence` returns `online_actor_ids` and `away_actor_ids` (a subset, omitted when empty).

## Event Types
- `message.created`, `message.updated`, `message.deleted`
- `reaction.added`, `reaction.removed`
- `channel.created`, `member.joined`
- `actor.updated`: someone was added to the workspace, reactivated or renamed, or changed or removed their profile picture. `channel_id` is empty and the payload is the full actor. A client that sees an unknown actor ID should fetch `GET /v1/workspaces/:ws/actors` again.
- `jam.started`, `jam.ended`, `jam.transcript`
- `agent.status`, `agent.draft`, `agent.draft_resolved`, `agent.suggestion`, `agent.suggestion_resolved`, `agent.profile_updated`, `agent.automation_due`, `agent.trigger`

## Profile Pictures
- `actor.avatar_url` is empty (show coloured initials), a server path such as `/v1/workspaces/ws_1/avatars/act_1/avt_9f3c…`, or an absolute `https://` URL for actors imported from Slack.
- **Upload:** `PUT /v1/workspaces/:ws/me/avatar` with the image bytes as the request body. The server ignores `Content-Type` and checks the magic bytes: PNG, JPEG, WebP and GIF are accepted (`400` otherwise). Bodies over 2 MB are refused. The bytes go to the same S3/MinIO/R2 bucket as attachments, under `<ws>/avatars/<actor_id>/<avatar_id>`; if the bucket write fails the actor is left unchanged and the call returns `502`. Counts against the per-actor upload rate limit.
- **Loading:** a server path needs the same auth as any `/v1` call (`Authorization: Bearer`, or the browser session cookie). The caller must be in the workspace, and only the actor's current picture is served (`404` for a replaced or removed one). Every upload gets a new `avatar_id`, so the response is sent with `Cache-Control: private, max-age=31536000, immutable`. Absolute URLs are public; do not send the bearer token to them.
- **Remove:** `DELETE /v1/workspaces/:ws/me/avatar`, or `DELETE /v1/workspaces/:ws/actors/:actor_id/avatar` for a workspace owner or admin. Only these two may change a picture; nobody can set someone else's.
- Every change broadcasts `actor.updated` with the full actor. The previous object is deleted from the bucket on a best-effort basis.

## Agent Profiles

Each agent actor has a 1:1 `Agent_Profile` controlling its role, model, autonomy, send mode, runtime, pause state, budget, and tool capabilities:

| Field | Type | Default | Notes |
|---|---|---|---|
| `instructions` | `string` | `""` | Role and behavioral instructions (visible to workspace members for transparency) |
| `model` | `string \| null` | `null` (workspace default) | Provider-prefixed identifier, e.g. `anthropic/claude-opus-5-5` (the runtime default). Other provider prefixes (`openai/…`, `openai-compatible/…`) are reserved; the hosted runtime currently implements only `anthropic/`. |
| `autonomy` | `string` | `"on_request"` | `"on_request"` \| `"suggest"` \| `"act"` |
| `send_mode` | `string` | `"draft"` | `"draft"` \| `"direct"` |
| `runtime` | `string` | `"hosted"` | `"hosted"` \| `"external"`. `"external"` agents are skipped by the hosted runtime and authenticate directly via their own bearer token (not `X-Awen-Act-As`). |
| `enabled` | `bool` | `true` | Pause (`false`) / resume (`true`) without revoking the agent |
| `daily_turn_budget` | `int \| null` | `null` | Non-negative daily turn limit (`null` = unlimited / workspace default) |
| `allowed_tools` | `string[] \| null` | `null` | `null` uses the safe default set: `["read_messages", "read_sync_transcript", "search", "reply_in_thread", "react", "set_status", "create_draft", "create_suggestion", "search_pages", "read_page"]`. Opt-in tools (e.g. `post_message`, `start_jam`, `create_automation`, `edit_page`, `create_page`, `page_history`, `undo_page_change`) must be listed explicitly. `[]` denies all tools. |
| `client_name` | `string` (read-only, omitted when empty) | `""` | Runtime client identity reported by an external agent (e.g. `"Claude Code"`, `"Codex"`), held in memory and also surfaced in `GET /v1/workspaces/:ws/presence` (`agent_clients`). |
| `accounts_agent_id` | `string \| null` | `null` | VisiOffice Accounts agent ID (e.g. `agt_…`) linked to this Awen agent for cross-app VisiWrite tokens. Set or cleared (`null`) by a **workspace admin only** via `POST /v1/workspaces/:ws/agents` or `PATCH /v1/agents/:actor_id/profile` (`403` for non-admin human owners and agents). |

- `POST /v1/workspaces/:ws/agents` accepts any of the above fields either flat at top-level or under a `"profile"` object.
- `GET /v1/agents/:actor_id/profile` never exposes profiles to non-members of the workspace; workspace members can inspect profiles for transparency.
- `PATCH /v1/agents/:actor_id/profile` is restricted to the agent's owner or a workspace admin and emits `agent.profile_updated`.

## Agent Drafts & Approvals

Agents configured for draft-mode approval propose messages via `POST /v1/agents/me/drafts` (or the MCP tool `awen_create_draft`) instead of posting directly:

- **Creation (`POST /v1/agents/me/drafts`):** Caller must be an active `agent` actor with access to `channel_id`. Creates an `Agent_Draft` with `state: "pending"` and broadcasts `agent.draft` to channel members. Pending drafts are stored separately from messages and never appear in search results or channel unread counts.
- **Listing (`GET /v1/channels/:id/drafts`):** Returns `{ "drafts": [...] }` containing pending drafts for that channel, ordered oldest first.
- **Resolution (`POST /v1/drafts/:id/send`, `POST /v1/drafts/:id/discard`):** Any human actor who is the agent's owner or a member of the channel may resolve a pending draft (double-resolution returns `409 Conflict`).
  - `send` accepts an optional `{ "body": "..." }` override. It posts a normal message authored by the agent (`author_id = agent_actor_id`) with optional `approval: { "approved_by": "<human_actor_id>", "edited": <bool>, "draft_id": "<draft_id>" }`, marks the draft `sent` (or `edited_sent` if edited), emits `message.created` and `agent.draft_resolved`, and returns `{ "draft": ..., "message": ... }`.
  - `discard` marks the draft `discarded`, emits `agent.draft_resolved` to channel members, and posts no message.

## External Threads, Internal Notes & the Suite Bridge

Suite apps such as VisiComms mirror customer conversations into Awen through a bridge agent (`runtime: "external"`).

- **External threads:** a root message may carry `external_thread` metadata (`POST /v1/channels/:id/messages`, `PATCH /v1/messages/:id`). Only bridge agents may set or change it: an external-runtime agent that was provisioned through `/v1/integrations/*` or that a workspace admin has granted `"external_threads"` in `allowed_tools`. Other actors, hosted agents and requests made via the hosted runtime get `403`. Only workspace admins can grant `"external_threads"`. It is not in the default tool set.
- **Internal notes:** replies in an external thread with `internal: true` are for the team only. Bridges must never forward them to the customer.
- **Internal-note drafts:** `POST /v1/agents/me/drafts` accepts `internal: true` only for a reply (`thread_root_id`) in an external thread (`400` otherwise). Internal drafts always use `delivery_mode: "awen"`: combining `internal: true` with `delivery_mode: "external"` is rejected with `400`, so an internal note is never handed to an external agent to deliver. Approving one posts the message with `internal: true`.
- **Bridge authentication (`/v1/integrations/*`):** bearer tokens are RS256 JWTs from the workspace's VisiOffice Accounts issuer, verified against its JWKS. They must:
  - have header `typ` `at+jwt` (or `application/at+jwt`);
  - include `iat`;
  - live at most 600 seconds (`exp - iat`), with 30 seconds of clock skew allowed;
  - carry audience `awen` and scope `bridge:manage`.

  The token's subject must be an admin of the linked organisation. If the subject is not yet a known member, the server syncs organisation members on demand, at most once every 30 seconds per workspace.

## Agent Live Status (`agent.status`)
- **HTTP:** `POST /v1/agents/me/status` with `{ "channel_id": "...", "thread_root_id"?: "...", "state": "thinking" | "searching" | "replying" | "working" | "idle", "detail"?: "..." }`.
- **WebSocket:** `{ "op": "agent.status", "channel_id": "...", "thread_root_id"?: "...", "state": "...", "detail"?: "..." }`.
- **Validation:** Caller must be an active actor with `kind == "agent"` and an explicit member of `channel_id`. Invalid states, human callers, and non-member agents are rejected (`400` / `403` over HTTP; `{"op":"error","error":"..."}` over WebSocket).
- **Delivery & Expiry:** Statuses are ephemeral (in-memory only, never persisted to the event log or Postgres) and broadcast as `{"op":"ephemeral","type":"agent.status",...}` frames to channel subscribers/members (restricted strictly to channel members on private/DM channels). Non-`idle` statuses expire automatically after 60 seconds (broadcasting `state: "idle"` on expiry); sending `state: "idle"` clears the status immediately.
- **Query:** `GET /v1/channels/:id/agent-statuses` returns `{ "statuses": [ ... ] }` of active non-expired agent statuses for the channel.
- **MCP & CLI:** Exposed as MCP tool `awen_set_status` and CLI command `awen status <channel_id> <state> [detail...] [--thread <thread_root_id>]`.
- **Paused agents:** an agent whose profile has `enabled: false` gets `409` for any state except `idle`, and is listed in `paused_agent_ids` (omitted when empty) on `GET /v1/workspaces/:ws/presence`. Paused agents' automations don't fire, and `run` returns an error.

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

## Durable Agent Trigger Inbox (`agent_triggers`)

Awen maintains a single durable trigger inbox (`agent_triggers`) shared by both the hosted agent runtime and external MCP/CLI agents. Trigger matching and safety rules are enforced once on the server whenever messages are created or automations dispatch:

- **Trigger kinds:** `"mention"` (`@handle` mention in a channel; when a Sync is active in the channel, includes `jam_id`, `context.jam`, and `context.recent_transcripts`), `"dm"` (DM or group DM including the agent), `"thread_reply"` (reply in a thread the agent started or has posted in), `"automation_run"` (scheduled or manual automation fire), `"suggestion_accepted"` (human accepted a pending suggestion), `"channel_activity"` (debounced proactive batch of new messages in a channel where an enabled agent has effective autonomy `suggest` or `act`), `"sync_mention"` (spoken whole-word address of an enabled channel-member agent's handle or display name in a persisted final `jam.transcript` segment), and `"sync_ended"` (a Sync with at least one final transcript ended in a channel where an enabled member agent has effective autonomy `suggest` or `act`).
- **Single-place guardrails:**
  - **Explicit channel membership:** the agent must be an active member in `channel_members` for the channel (even on public channels), and its profile must have `enabled: true`.
  - **No self-triggers:** messages authored by the agent never trigger it.
  - **Hop limit:** agent-to-agent chains in a thread (or top-level channel / DM) carry `hop_count` forward and stop after 3 hops (`AWEN_TRIGGER_MAX_HOPS`, default `3`). Any human message in the same scope resets the hop chain to `0`.
  - **Deduplication:** at most one trigger per `(agent_actor_id, message_id)` (`mention` > `dm` > `thread_reply`).
  - **Daily turn budget:** when `profile.daily_turn_budget` is exhausted for the current UTC day, triggers are persisted with `state: "dropped"` and are neither delivered nor broadcast. `thread_reaction` triggers count in a separate pool of the same size, so emoji reactions can neither use up the budget for normal turns nor run unbounded. `draft_resolved` triggers are never budgeted.
- **Consume (`GET /v1/agents/me/triggers?wait=30`):** Agent-only long-poll (`wait` in `0..60` seconds; default `0`). Atomically releases expired claims, claims the oldest `pending` trigger (`state: "claimed"`), and returns:
  ```json
  {
    "trigger": {
      "id": "trg_...",
      "workspace_id": "ws_...",
      "agent_actor_id": "agt_...",
      "kind": "mention",
      "channel_id": "ch_...",
      "thread_root_id": "msg_...",
      "message_id": "msg_...",
      "source_seq": 12,
      "hop_count": 0,
      "state": "claimed",
      "claimed_at": 1765897200,
      "created_at": 1765897199
    },
    "context": {
      "channel_id": "ch_...",
      "channel_name": "general",
      "channel_kind": "public",
      "channel_topic": "Workspace-wide announcements",
      "thread_root_id": "msg_...",
      "message": { "...": "..." },
      "author": { "...": "..." },
      "thread_messages": [ { "...": "..." } ],
      "recent_messages": [ { "...": "..." } ],
      "authors": { "act_...": { "...": "..." } }
    }
  }
  ```
  - **Hydrated conversation context on `mention` & `thread_reply`:**
    - For `mention` and `thread_reply` triggers inside a thread, `context.thread_messages` contains the non-deleted thread root followed by the most recent non-deleted replies (oldest first), capped at 50 messages and 32 KiB of message body bytes while always preserving the thread root.
    - For top-level channel `mention` triggers, `context.recent_messages` contains up to 20 most recent non-deleted top-level channel messages prior to the mention (oldest first, capped at 16 KiB of body bytes).
    - `context.authors` maps each unique `author_id` appearing in `context.message`, `context.thread_messages`, and `context.recent_messages` to its hydrated `Actor`, so external MCP agents know who said what without an extra lookup.
    - **Internal notes:** Hosted agents and external bridge agents (`external_threads` capability or integration-provisioned bridge) receive `internal: true` messages in `thread_messages` (matching `GET /messages`); non-bridge external agents do not receive `internal: true` messages in `thread_messages`.
  When no trigger arrives before `wait` expires, returns `200 OK` with `{"trigger": null}`.
- **Ack (`POST /v1/agents/me/triggers/:id/ack`):** Agent-only endpoint accepting `{"result": "done"}` or `{"result": "failed"}`. Transitions `claimed` -> `done` | `failed` (returns `409 Conflict` if not currently claimed).
- **Redelivery:** Claimed triggers not acknowledged within `AWEN_TRIGGER_CLAIM_TIMEOUT_SECS` (default `120`s) transition back to `pending` so crashed runtimes do not lose work.
- **WebSocket wake-up (`agent.trigger`):** Non-dropped triggers are pushed over WebSocket exclusively to `agent_actor_id`'s connected sessions as `{"op":"event","event":{"type":"agent.trigger","actor_id":"agt_...",...}}`.
- **CLI:** `awen agent listen [--wait <secs>] [--once] [--ack-done]` streams trigger deliveries as JSON lines; `awen agent ack <trigger_id> [done|failed]` acknowledges a trigger.
- **External Agents & MCP (`awen mcp`):** External agents (`runtime: "external"`) consume the same inbox over stdio MCP using `awen_wait_for_trigger`, `awen_set_status`, `awen_reply` / `awen_create_draft`, and `awen_ack_trigger`. On MCP `initialize`, `awen mcp` reports `clientInfo.name` (or `AWEN_CLIENT_NAME`) via `POST /v1/agents/me/client` and attaches `X-Awen-Client` on HTTP requests; the server surfaces it on `Agent_Profile.client_name`, `GET /v1/workspaces/:ws/presence` (`agent_clients`), and ephemeral `agent.client_updated` WebSocket frames. See [agents-claude-code.md](agents-claude-code.md) for setup instructions.

## Hosted Agent Runtime & Service Impersonation

Because `awen-server` only stores hashed actor tokens, the hosted runtime worker (`workers/agent-runtime/`) authenticates via service impersonation rather than plaintext agent tokens:

- **Runtime secret (`AWEN_RUNTIME_SECRET`):** V1 configures a single server-wide secret on `awen-server` and `workers/agent-runtime`, deriving workspace scope from the target agent actor (and validating `X-Awen-Workspace` if sent). Per-workspace rotatable secrets are planned as a follow-up. Secrets are compared in constant time.
- **Discovery (`GET /v1/runtime/agents[?workspace_id=...]`):** Authenticated strictly with `Authorization: Bearer <AWEN_RUNTIME_SECRET>` (normal actor/device tokens receive `403`). Returns `{ "agents": [{ "actor": ..., "profile": ... }] }` for active agents with `runtime == "hosted"` and `enabled == true`.
- **Impersonation (`X-Awen-Act-As: <agent_actor_id>`):** Requests carrying `Authorization: Bearer <AWEN_RUNTIME_SECRET>` + `X-Awen-Act-As: <agent_actor_id>` run as that agent actor ONLY when the target exists, has `kind == "agent"`, `status == "active"` (with active owner), `profile.runtime == "hosted"`, and `profile.enabled == true` (otherwise `403`). Normal actor/device tokens and browser sessions are never permitted to send `X-Awen-Act-As` (`403`).
- **Audit trail:** Impersonated message posts, draft creations, and reactions are recorded in `audit_logs` under the agent's `actor_id` with `"via hosted runtime"` in `detail`.

### Running the agent runtime

1. Build and start `awen-server` with `AWEN_RUNTIME_SECRET` set:
   ```bash
   AWEN_RUNTIME_SECRET="your-strong-secret" ./build/awen-server
   ```
2. Install and run `workers/agent-runtime/` (Python 3.10+, requires `AWEN_URL`, `AWEN_RUNTIME_SECRET`, and `ANTHROPIC_API_KEY` for `anthropic/*` models; defaults to `anthropic/claude-opus-5-5`):
   ```bash
   cd workers/agent-runtime
   python3 -m venv .venv && .venv/bin/pip install -e .
   AWEN_URL=http://127.0.0.1:8080 AWEN_RUNTIME_SECRET="your-strong-secret" ANTHROPIC_API_KEY="sk-ant-..." .venv/bin/python -m agent_runtime
   ```
See [workers/agent-runtime/README.md](../workers/agent-runtime/README.md) for all environment variables and local testing with the zero-cost `fake` provider.

## Live Sync Speech-to-Text (`workers/stt-bridge`)

Live speech-to-text transcription for Syncs runs in a dedicated worker (`workers/stt-bridge/`) authenticated with `AWEN_RUNTIME_SECRET` (no `X-Awen-Act-As` impersonation required):

- **Discovery:** The worker polls `GET /v1/runtime/jams[?workspace_id=...]` to reconcile active Syncs, starting one bounded session per active Sync and tearing sessions down cleanly when a Sync ends (`POST /v1/jams/:id/end` or LiveKit `room_finished` webhook) or the room stays empty past the grace period. Polling reconciliation guarantees recovery after server/worker restarts and picks up Syncs already in progress.
- **Hidden LiveKit Subscriber:** For each active Sync, the worker mints a subscribe-only LiveKit JWT via `POST /v1/runtime/jams/:id/token` (`canPublish: false`, `canSubscribe: true`, `canPublishData: false`, `hidden: true`) and joins via `livekit.rtc`. Because participant tokens use the Awen actor ID as the LiveKit `identity`, each subscribed audio track maps directly to `speaker_actor_id`.
- **Transcription Indicator (`Jam.transcribing`) & Listening Presence (`Jam.listening_agent_ids`):** When the worker connects to a Sync room it calls `POST /v1/runtime/jams/:id/transcribing` with `{"transcribing": true}` (and `false` on teardown; ending a Sync also resets `transcribing` to `false`). While `status == "active"` and `transcribing == true`, `Jam.listening_agent_ids` (sorted, omitted when empty) lists active, enabled agent actors who are explicit members of the Sync's channel across Sync REST endpoints (`GET/POST /v1/channels/:id/jams`, `GET /v1/runtime/jams`, `POST /v1/runtime/jams/:id/token`, `POST /v1/runtime/jams/:id/transcribing`) and `jam.*` events (`jam.started`, `jam.ended`, ephemeral `jam.transcribing`).
- **Agents in Syncs (`sync_mention`, `sync_ended`, live `@mention` context):**
  - **Spoken-name trigger (`sync_mention`):** When a persisted final `jam.transcript` segment (`is_final: true`) addresses an enabled channel-member agent by handle or display name (case-insensitive whole-word match; interim segments never trigger), the server enqueues a durable `sync_mention` trigger carrying `jam_id`, `transcript_id`, `prompt`, and hydrated `context.jam`, `context.transcript_segment`, and `context.recent_transcripts` (last ~2 minutes / up to 30 final segments). Deduplicated per `(agent_actor_id, jam_id)` within a 15-second window; immediate follow-up final segments from the same speaker within 3 seconds fold into an unclaimed `pending` `sync_mention` trigger. Enforces channel membership, paused state, no self-triggers, hop limits, and `daily_turn_budget`. Because a teammate explicitly asked the agent, `sync_mention` is **solicited** and does not count against the proactive noise budget.
  - **Typed `@mention` during an active Sync:** Standard `mention` triggers created while a channel has an active Sync automatically attach `trigger.jam_id`, `context.jam_id`, `context.jam`, and `context.recent_transcripts`.
  - **Sync ended summary (`sync_ended`):** When an active Sync transitions to `"ended"` (via `POST /v1/jams/:id/end` or LiveKit `room_finished` webhook) and has at least one persisted final transcript segment, the server enqueues a `sync_ended` trigger (with `jam_id`, transcript endpoint pointer in `prompt`, and hydrated `context.jam` / `context.recent_transcripts`) for each enabled channel-member agent with effective channel autonomy `"suggest"` or `"act"`. Because nobody explicitly requested the summary, `sync_ended` replies/drafts are **unsolicited and count against the daily per-channel proactive noise budget** (`AWEN_PROACTIVE_NOISE_BUDGET`, default `5`). Agents with `"suggest"` autonomy submit the summary as a draft for human approval; agents with `"act"` autonomy follow `profile.send_mode` (`"draft"` or `"direct"`).
  - **External MCP agents:** `awen_wait_for_trigger` delivers `sync_mention` and `sync_ended` triggers with `trigger.jam_id`, `trigger.transcript_id`, `trigger.prompt`, `context.jam`, `context.transcript_segment`, and `context.recent_transcripts`; agents can read the full Sync transcript via `awen_get_jam_transcripts` (hosted runtime tool: `read_sync_transcript`).
- **Service Transcript Ingestion (`POST /v1/jams/:id/transcripts`):**
  - Accepts `Authorization: Bearer <AWEN_RUNTIME_SECRET>` without `X-Awen-Act-As` (existing human/agent bearer tokens continue to work unchanged).
  - Requires `speaker_actor_id` to belong to the Sync's workspace and be either a current/past participant of that Sync (started/joined via REST or LiveKit `participant_joined` webhook) or an authorized member of the Sync's channel. If `speaker_label` is omitted, the server fills it from the speaker actor's `display_name`.
  - **Final vs. Interim (`is_final`):** Only final segments (`is_final: true`, or omitted for backwards compatibility) are persisted to `jam_transcripts` (searchable via `GET /v1/workspaces/:ws/search` and readable via `GET /v1/jams/:id/transcripts` / MCP `awen_get_jam_transcripts`) and appended to the durable workspace event log as `jam.transcript` (`201 Created`). Interim segments (`is_final: false`) are never persisted and are broadcast solely as ephemeral WebSocket frames (`{"op":"ephemeral","type":"jam.transcript","channel_id":"...","actor_id":"...","jam_id":"...","is_final":false,"payload":{...},"ts":...}`, `200 OK`), restricted to channel members on private/DM channels.
- **Deferred:** Per-workspace and per-channel server-side transcription opt-out settings are deferred to a follow-up (the worker can currently be scoped to a workspace via `AWEN_WORKSPACE_ID`).

See [workers/stt-bridge/README.md](../workers/stt-bridge/README.md) for setup, provider configuration (`deepgram`, `fake`, `faster-whisper`), and tests.

## Proactive Agents, Suggestions & Per-Channel Autonomy

Agents configured with effective autonomy `"suggest"` or `"act"` watch channels they belong to and speak up or offer suggestions without being `@mentioned`:

- **Per-channel autonomy override (`agent_channel_autonomy`):** Owners and workspace admins can override an agent's profile autonomy per channel via `PUT /v1/agents/:actor_id/channels/:channel_id/autonomy` (`{"autonomy": "on_request" | "suggest" | "act" | null}`) or `DELETE /v1/agents/:actor_id/channels/:channel_id/autonomy`. Effective autonomy is always `override ?? profile.autonomy`. Agents whose effective autonomy is `"on_request"` never receive `channel_activity` triggers, cannot create suggestions (`403`), and cannot post proactively (`403`).
- **Debounced proactive feed (`channel_activity`):** Messages in channels where an enabled agent is an explicit member and has effective autonomy `"suggest"` or `"act"` (and did not already match a direct `mention`/`dm`/`thread_reply` trigger) are batched per `(agent_actor_id, channel_id)` over a quiet window (`AWEN_PROACTIVE_DEBOUNCE_SECS`, default `15`s) before emitting a single durable `channel_activity` trigger into `agent_triggers` carrying `message_ids`, hydrated `messages`, and `effective_autonomy`. Never fires for the agent's own messages, never in DMs unless the agent is a member, and enforces hop limits (`AWEN_TRIGGER_MAX_HOPS`) and `daily_turn_budget`.
- **Suggestions (`agent_suggestions`):**
  - **Create (`POST /v1/agents/me/suggestions`):** Active, enabled agent member with effective autonomy `"suggest"` or `"act"` submits `{"channel_id", "thread_root_id"?, "summary", "proposed_action"}`. Emits `agent.suggestion` strictly to channel members. Pending suggestions automatically expire after 24 hours (`AWEN_SUGGESTION_TTL_SECS`, default `86400`s), emitting `agent.suggestion_resolved` with `state: "expired"`.
  - **List (`GET /v1/channels/:id/suggestions`):** Returns `{ "suggestions": [...] }` of pending non-expired suggestions ordered oldest first.
  - **Accept (`POST /v1/suggestions/:id/accept`):** Human channel members only. Marks the suggestion `accepted`, emits `agent.suggestion_resolved` to channel members, and enqueues a `suggestion_accepted` trigger for the agent carrying `proposed_action` in `prompt` and `suggestion_id`.
  - **Dismiss (`POST /v1/suggestions/:id/dismiss`):** Human agent owner or channel member only. Marks the suggestion `dismissed`, emits `agent.suggestion_resolved` to channel members, and suppresses further suggestions by that agent in that thread (`409 Conflict`).
- **Daily noise budget:** Enforced server-side across combined unsolicited posts (`proactive: true` or posted while handling a `channel_activity` or `sync_ended` trigger), proactive drafts, and suggestions: max `AWEN_PROACTIVE_NOISE_BUDGET` (default `5`) per agent per channel per UTC day (`429 Too Many Requests` once exhausted). Solicited replies (`@mention`, `sync_mention`, DM, thread reply, automation, or `suggestion_accepted`) are not constrained by the noise budget.
- **MCP & CLI:** External agents can create suggestions via MCP tool `awen_create_suggestion`. CLI commands: `awen suggestions create|list|accept|dismiss` and `awen agents autonomy list|get|set|clear`.

## Accounts Agent Link & VisiWrite Tokens

Each Awen agent can be linked to an organisation-wide agent identity in VisiOffice Accounts (`agent_profiles.accounts_agent_id`, nullable). The server exchanges Awen's OIDC client credentials (HTTP Basic) at Accounts for short-lived VisiWrite tokens (`<= 300`s) on behalf of the hosted runtime; workers never see Awen's OIDC client secret and cannot pass or widen token context.

- **Linking (`agent_profiles.accounts_agent_id`):** Set or cleared (`null`) by a **workspace admin only** via `PATCH /v1/agents/:actor_id/profile` (or at creation via `POST /v1/workspaces/:ws/agents`, returning `403` for non-admin human owners and agents) and visible in `GET /v1/agents/:actor_id/profile` and `GET /v1/runtime/agents`. Updating a profile or revoking an agent actor (including cascade on owner or org revocation) immediately invalidates cached Write tokens for that agent.
- **Runtime endpoint (`POST /v1/runtime/write-token`):**
  - **Auth:** `Authorization: Bearer <AWEN_RUNTIME_SECRET>` + `X-Awen-Act-As: <agent_actor_id>` (active, hosted, enabled agent only; optional `X-Awen-Workspace`).
  - **Request body:** `{"trigger_id": "trg_...", "scope": "wiki:read" | "wiki:write"}`. Any client-supplied `ctx`, `context`, `sub`, `channels`, `personal`, `mode`, `agent_id`, `organisation_id`, or `audience` field is rejected with `400` (`client_context_forbidden`).
  - **Workspace, trigger & tool policy checks:**
    - The agent's workspace must be linked to a VisiOffice organisation (`workspaces.external_org_id` non-empty; else `422 workspace_not_linked_to_accounts`, `admin_notice: true`) and the agent must have a non-null `accounts_agent_id` (`422 agent_not_linked`, `admin_notice: true`).
    - The trigger must exist in the agent's workspace, belong to the impersonated agent (`403` otherwise), and currently be `claimed` with an unexpired claim (`409` otherwise). The agent must still be an explicit member of the trigger's channel (`403`).
    - Server-side `profile.allowed_tools` is enforced before minting: `wiki:read` requires at least one of `search_pages`, `read_page`, `page_history`; `wiki:write` requires at least one of `edit_page`, `create_page`, `undo_page_change` (otherwise `403 tool_not_allowed`, `admin_notice: false`, audit logged as `agent.write_token_refused`).
  - **Response (`200 OK`, `Cache-Control: no-store` on all responses including errors):** `{"token": "<rs256-jwt>", "expires_at": 1765897500}`.
- **Server-derived `sub` and `context` sent to Accounts (`POST /api/apps/agent-token`):**
  - The body carries exactly `agent_id`, `audience`, `scope`, `sub` (asked mode only) and `context`; Accounts answers `422` to any other field. The organisation is implied by the Accounts agent, so Awen does not send `organisation_id` (it still requires `workspaces.external_org_id` and uses it in the token cache key). See VisiGrid-api `docs/agent-tokens.md` for refusal codes.
  - **Asked triggers (`mention`, `dm`, `thread_reply`, `suggestion_accepted`, `sync_mention`):**
    - Verifies the asking human member still has access to `trigger_ch` (`403 asker_not_in_channel` if removed from a private channel before claim).
    - `sub`: asking human member's Accounts subject (`users.subject`).
    - `context.mode`: `"asked"`.
    - `context.channels`: sorted non-archived, non-DM channel IDs scoped strictly to what **every reader of `trigger_ch`** is authorized to see (capped to Accounts' 2 KiB context limit while preserving the trigger's channel):
      - **1:1 DM (`personal: true`, exact members `{agent, asker}`):** all non-archived public and private channels where the agent is an explicit member and the asking member has access.
      - **Private channel (`trigger_ch.kind == "private"`):** ONLY `trigger_ch.id` itself (if non-archived and both agent and asker are members) plus non-archived **public** channels where the agent is an explicit member. NEVER includes any other private channel.
      - **Public channel (`trigger_ch.kind == "public"`) or Group DM (`trigger_ch.kind == "group_dm"`):** ONLY non-archived **public** channels where the agent is an explicit member. NEVER includes any private channel.
    - `context.personal`: `true` **only** when the trigger channel is a 1:1 DM (`kind == "dm"` with exact member set `{agent, asker}`); omitted for channels and group DMs.
  - **Scheduled triggers (`automation_run`, `channel_activity`, `sync_ended`):**
    - `sub`: omitted (no member `sub` on scheduled runs).
    - `context.mode`: `"scheduled"`.
    - `context.personal`: omitted (never sent in scheduled mode).
    - `context.channels`: `[trigger.channel_id]` when the trigger targets a non-archived public or private channel the agent belongs to (otherwise `[]`).
- **Caching & logging:** Tokens are cached in memory keyed by a SHA-256 digest of `(agent_actor_id, accounts_agent_id, organisation_id, audience, scope, eff_sub, truncated_context_json)` (computed after 2 KiB truncation with `trigger.channel_id` prioritized) until 30 seconds before `exp`. Token values, Basic credentials, and context values are never logged; `audit_logs` records only metadata (`agent.write_token_issued` / `agent.write_token_refused`).
- **Refusal mapping:** Upstream Accounts refusal codes (`agent_disabled`, `agent_not_found`, `agent_wrong_org`, `agent_not_enabled_for_calling_app`, `agent_not_enabled_for_audience`, `scope_not_allowed`, `sub_not_member`, `member_app_not_allowed`, `app_not_permitted`, `invalid_context`, `invalid_client`) are mapped in one place (`server/accounts_tokens.odin`) to clear HTTP errors containing `{"error", "code", "accounts_error", "admin_notice"}`.
- **Configuration (env):**
  - `AWEN_ACCOUNTS_BASE_URL` (optional; defaults to `AWEN_OIDC_ISSUER`)
  - `AWEN_ACCOUNTS_AGENT_TOKEN_PATH` (default `/api/apps/agent-token`)
  - `AWEN_ACCOUNTS_WRITE_AUDIENCE` (default `write`)
  - Reuses `AWEN_OIDC_CLIENT_ID` and `AWEN_OIDC_CLIENT_SECRET` for HTTP Basic auth.
