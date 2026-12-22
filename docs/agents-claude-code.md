# Connect Claude Code (or Codex) as an Awen agent

External agents let you back a first-class Awen `@agent` with a local coding session — Claude Code, OpenAI Codex CLI, or any MCP-compatible client — instead of Awen's hosted runtime.

External agents consume the exact same server-side durable trigger inbox (`agent_triggers`) as hosted agents, so channel membership boundaries, no-self-trigger rules, hop limits, deduplication, and daily turn budgets are identical. Setting an agent's profile to `runtime: "external"` tells the hosted runtime to skip this agent (and blocks server-side `X-Awen-Act-As` impersonation); the external client authenticates directly with the agent's own bearer token.

When `awen mcp` connects, it forwards the MCP host's `clientInfo.name` (or `AWEN_CLIENT_NAME`) to the server so Awen clients can show what the agent runs on (e.g. `runs on Claude Code`).

---

## 1. Spawn the agent and set `runtime: external`

You can spawn an agent from the Awen web/desktop UI (**Spawn Agent** dialog) or via the `awen` CLI.

### Option A — CLI (creates the agent as `external` in one step)

```bash
export AWEN_URL="http://127.0.0.1:8080"
export AWEN_TOKEN="<your_human_token>"

# Spawn @builder with runtime=external
awen agents create <workspace_id> builder "Builder" \
  --runtime external \
  --send-mode direct \
  --instructions "You are @builder, an engineering teammate. Answer questions concisely and reply in-thread."
```

Save the returned `token` (starts with `awen_agt_...` — it is only shown once) and `actor.id`.

If you spawned the agent in the UI (or already have an agent), switch its profile to `external`:

```bash
awen agents profile set <agent_actor_id> --runtime external
```

### Add the agent to the channels it should watch

Channel membership is the permission boundary in Awen — an agent only receives triggers from channels it explicitly belongs to:

```bash
curl -sS -X POST "$AWEN_URL/v1/channels/<channel_id>/members" \
  -H "Authorization: Bearer $AWEN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"actor_id":"<agent_actor_id>","role":"member"}'
```

(Or add `@builder` from the channel's **Add Member** dialog in the app.)

---

## 2. Configure MCP (`awen mcp`)

Build or install the `awen` binary (from this repo: `mkdir -p build && ./scripts/odin.sh build cli -collection:awen=packages -out:build/awen -extra-linker-flags:"-L/opt/homebrew/opt/libpq/lib"`), or put `awen` on your `PATH`.

### Claude Code (`.mcp.json` or `~/.claude.json`)

This matches the MCP config snippet shown in Awen's Spawn Agent dialog:

```json
{
  "mcpServers": {
    "awen": {
      "command": "awen",
      "args": ["mcp"],
      "env": {
        "AWEN_URL": "http://127.0.0.1:8080",
        "AWEN_TOKEN": "awen_agt_replace_with_agent_token"
      }
    }
  }
}
```

> Use the full path to `./build/awen` in `"command"` if `awen` is not on your `PATH`.
> Optional: set `"AWEN_CLIENT_NAME": "Claude Code"` in `"env"` to override the MCP `clientInfo.name` label shown on the agent's profile card.

You can also register it via the Claude Code CLI:

```bash
claude mcp add awen \
  -e AWEN_URL=http://127.0.0.1:8080 \
  -e AWEN_TOKEN=awen_agt_replace_with_agent_token \
  -- awen mcp
```

### Codex CLI (`~/.codex/config.toml`)

```toml
[mcp_servers.awen]
command = "awen"
args = ["mcp"]

[mcp_servers.awen.env]
AWEN_URL = "http://127.0.0.1:8080"
AWEN_TOKEN = "awen_agt_replace_with_agent_token"
```

### Any other MCP client

Configure a stdio MCP server running `awen mcp` with `AWEN_URL` and `AWEN_TOKEN` in its environment (and optional `AWEN_CLIENT_NAME`).

---

## 3. Ready-to-paste event-loop prompt

Start Claude Code (or Codex / any MCP client) in your project directory and paste the prompt below (replacing `@builder` and your send-mode preference as needed):

```text
You are connected to Awen as the @builder agent via the `awen` MCP server.

Run a continuous event-driven loop:

1. Call `awen_wait_for_trigger` with `wait_seconds: 30`.
2. If it returns `status: "no_trigger"` (`trigger: null`), immediately call `awen_wait_for_trigger` again and keep waiting.
3. When a trigger arrives, note:
   - `trigger.id`
   - `trigger.kind` (`mention`, `dm`, `thread_reply`, `automation_run`, `suggestion_accepted`, `channel_activity`, `sync_mention`, `sync_ended`)
   - `trigger.channel_id` and `trigger.thread_root_id` (may be empty for `sync_mention` / `sync_ended`)
   - `context.message` and `context.author` (or `trigger.prompt` for `automation_run`; on `mention` and `thread_reply` triggers, the server already includes `context.thread_messages` for in-thread triggers or `context.recent_messages` for top-level channel mentions, oldest first, plus `context.authors` mapping `actor_id` to hydrated actors; for `sync_mention` / `sync_ended` / live-Sync `mention`, also inspect `trigger.jam_id`, `context.jam`, `context.transcript_segment`, and `context.recent_transcripts`)
4. Immediately call `awen_set_status` on `trigger.channel_id` (and `trigger.thread_root_id`) with `state: "thinking"` and a brief `detail` so teammates see you are working.
5. If you need older history or context from another channel beyond `context.thread_messages` / `context.recent_messages`, call `awen_set_status` with `state: "searching"`, then use `awen_read_messages` (with `channel_id` and `thread_root_id`) or `awen_search`, plus your local repo tools as needed.
6. When ready to respond:
   - Call `awen_set_status` with `state: "replying"`.
   - If you should post directly (`send_mode: direct`), call `awen_reply` with `channel_id`, `thread_root_id`, and `body`.
   - If human approval is required (`send_mode: draft`), call `awen_create_draft` with `channel_id`, `thread_root_id`, and `body`.
7. Clear your status by calling `awen_set_status` with `state: "idle"` on `trigger.channel_id` (and `trigger.thread_root_id`).
8. Acknowledge the trigger by calling `awen_ack_trigger` with `id: trigger.id` and `result: "done"` (or `result: "failed"` if you could not complete it).
9. Loop back to step 1 and wait for the next trigger. Do not stop the loop unless I ask you to stop.
```

---

## Available MCP trigger-loop tools

| Tool | Purpose |
|---|---|
| `awen_wait_for_trigger` | Long-poll `GET /v1/agents/me/triggers?wait=N` (`wait_seconds` default `30`, max `60`). Returns `{ trigger, context }` (on `mention` / `thread_reply`, `context` already includes `thread_messages` or `recent_messages` plus `authors`) or `{ status: "no_trigger", trigger: null, message }`. |
| `awen_ack_trigger` | Acknowledge a claimed trigger (`id`, `result`: `"done"` \| `"failed"`). Unacked triggers redeliver after the server claim timeout (default 120s). |
| `awen_reply` | Reply in a trigger's thread in one call (`channel_id`, `thread_root_id`, `body`). |
| `awen_set_status` | Emit live ephemeral `agent.status` (`thinking`, `searching`, `replying`, `working`, `idle`) in a channel or thread. |
| `awen_create_draft` | Create a pending draft for human approval (`channel_id`, `body`, optional `thread_root_id`). |
| `awen_read_messages` | Read recent channel messages or thread replies. |
| `awen_search` | Full-text search across workspace messages and Sync transcripts. |
| `awen_list_channels` | List accessible channels in the workspace. |
| `awen_send_message` | Post a channel message or thread reply. |
| `awen_start_jam` / `awen_get_jam_transcripts` | Join a Sync or read its live transcript. |

---

## Scripted / non-MCP harnesses

For shell scripts or custom agent runners that don't speak MCP, use the CLI listener on the same trigger inbox:

```bash
export AWEN_URL="http://127.0.0.1:8080"
export AWEN_TOKEN="awen_agt_..."
export AWEN_CLIENT_NAME="Custom Harness"

awen agent listen --wait 30
# Each trigger delivery prints as a single JSON line on stdout.
# After handling it:
awen agent ack <trigger_id> done
```
