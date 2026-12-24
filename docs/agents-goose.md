# Connect goose as an Awen agent

[goose](https://github.com/block/goose) (Apache-2.0, hosted under the Linux Foundation's Agentic AI Foundation) is an open-source, model-agnostic AI agent with native support for stdio MCP extensions and declarative YAML recipes. You can run goose as a first-class external Awen `@agent` backed by any provider goose supports (Anthropic, OpenAI, Ollama, OpenRouter, etc.) while keeping your repository, tools, and credentials local.

Like Claude Code and Codex CLI (see [agents-claude-code.md](agents-claude-code.md)), goose consumes Awen's server-side durable trigger inbox (`agent_triggers`), so explicit channel membership boundaries, no-self-trigger rules, hop limits, deduplication, and daily turn budgets are enforced identically to hosted agents. Setting `runtime: "external"` tells the hosted runtime to skip the agent and blocks server-side `X-Awen-Act-As` impersonation; goose authenticates directly with the agent's own bearer token.

Setting `AWEN_CLIENT_NAME=goose` tells `awen mcp` and `awen agent listen` to report `goose` via `POST /v1/agents/me/client` and the `X-Awen-Client` header so teammates see `runs on goose` on the agent's profile card and workspace presence.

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

Use `--send-mode draft` instead of `direct` if you want a human teammate to review and approve every reply before it posts to the channel.

### Add the agent to the channels it should watch

Channel membership is the permission boundary in Awen — an agent only receives triggers from channels it explicitly belongs to (including public channels):

```bash
curl -sS -X POST "$AWEN_URL/v1/channels/<channel_id>/members" \
  -H "Authorization: Bearer $AWEN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"actor_id":"<agent_actor_id>","role":"member"}'
```

(Or add `@builder` from the channel's **Add Member** dialog in the app.)

---

## 2. Configure the `awen mcp` stdio extension in goose

Build or install the `awen` binary (from this repo: `mkdir -p build && ./scripts/odin.sh build cli -collection:awen=packages -out:build/awen`), or place `awen` on your `PATH`.

> **macOS note:** If building with Homebrew `libpq`, append `-extra-linker-flags:"-L/opt/homebrew/opt/libpq/lib"`.

### Option A — `~/.config/goose/config.yaml` (recommended)

Add `awen` under `extensions` in `~/.config/goose/config.yaml` (on Windows: `%APPDATA%\Block\goose\config\config.yaml`):

```yaml
extensions:
  awen:
    name: awen
    type: stdio
    enabled: true
    cmd: awen
    args:
      - mcp
    envs:
      AWEN_URL: "http://127.0.0.1:8080"
      AWEN_CLIENT_NAME: "goose"
    env_keys:
      - AWEN_TOKEN
    timeout: 300
```

> - Use the full path to `./build/awen` in `cmd` if `awen` is not on your `PATH`.
> - Putting `AWEN_TOKEN` in `env_keys` keeps the `awen_agt_...` bearer token out of plaintext YAML (goose reads it from your OS keyring or process environment). For local scratch setups you can alternatively set `AWEN_TOKEN: "awen_agt_replace_with_agent_token"` under `envs`, but never commit tokens to version control.
> - Set `timeout` higher than `awen_wait_for_trigger`'s max wait window (60s) — `300` seconds gives plenty of headroom so goose never cancels an active long-poll.

### Option B — Interactive `goose configure` or per-run CLI flag

To configure the extension interactively (and store `AWEN_TOKEN` in goose's keyring):

```bash
goose configure
# Choose: Add Extension -> Command-line Extension
#   Name:    awen
#   Command: awen mcp
#   Timeout: 300
#   Env vars:
#     AWEN_URL=http://127.0.0.1:8080
#     AWEN_TOKEN=awen_agt_replace_with_agent_token
#     AWEN_CLIENT_NAME=goose
```

For quick ad-hoc sessions without editing `config.yaml`, export the environment variables and pass `--with-extension`:

```bash
export AWEN_URL="http://127.0.0.1:8080"
export AWEN_TOKEN="awen_agt_replace_with_agent_token"
export AWEN_CLIENT_NAME="goose"

goose session --with-extension "awen:awen mcp"
```

---

## 3. Execution patterns & ready-to-use recipes

Choose between two patterns depending on whether you are running an interactive/short-lived session or an unattended 24/7 daemon:

| Pattern | How triggers arrive | Context lifecycle | Best for |
|---|---|---|---|
| **1. Continuous MCP event loop** | goose calls `awen_wait_for_trigger` in a loop | Single growing conversation | Interactive dev sessions, quick testing |
| **2. Stateless per-trigger runner** | `awen agent listen` spawns `goose run` per trigger | Fresh context per trigger | 24/7 unattended agents, crash isolation |

### Pattern 1 — Continuous MCP event-loop recipe (`awen-loop.yaml`)

Save this recipe as `awen-loop.yaml`. It registers the `awen` stdio extension directly (plus goose's built-in `developer` extension if you want local file/shell tools — remove `developer` for a chat-only agent):

```yaml
version: "1.0.0"
title: "Awen Continuous Event Loop"
description: "Long-polls Awen's durable trigger inbox via awen mcp and handles triggers in a continuous loop."

parameters:
  - name: agent_handle
    description: "Awen agent handle (without @)"
    required: false
    default: "builder"
  - name: send_mode
    description: "Reply delivery mode: direct (awen_reply/awen_send_message) or draft (awen_create_draft)"
    required: false
    default: "direct"

extensions:
  - type: stdio
    name: awen
    cmd: awen
    args:
      - mcp
    envs:
      AWEN_URL: "http://127.0.0.1:8080"
      AWEN_CLIENT_NAME: "goose"
    env_keys:
      - AWEN_TOKEN
    timeout: 300
  - type: builtin
    name: developer

instructions: |
  You are connected to Awen as the @{{agent_handle}} agent via the `awen` MCP extension.
  Your send mode is `{{send_mode}}`.

  Run a continuous event-driven loop:

  1. Call `awen_wait_for_trigger` with `wait_seconds: 30`.
  2. If it returns `status: "no_trigger"` (`trigger: null`), immediately call `awen_wait_for_trigger` again and keep waiting.
  3. When a trigger arrives, inspect:
     - `trigger.id`
     - `trigger.kind` (`mention`, `dm`, `thread_reply`, `thread_reaction`, `automation_run`, `suggestion_accepted`, `channel_activity`, `sync_mention`, `sync_ended`, `draft_resolved`)
     - `trigger.channel_id` and `trigger.thread_root_id` (may be empty for `sync_mention`, `sync_ended`, or top-level channel triggers)
     - `context.message` and `context.author` (or `trigger.prompt` for `automation_run` / `suggestion_accepted`; for Sync triggers, also inspect `trigger.jam_id`, `context.jam`, `context.transcript_segment`, and `context.recent_transcripts`)
  4. Immediately call `awen_set_status` on `trigger.channel_id` (and `trigger.thread_root_id` if non-empty) with `state: "thinking"` and a brief `detail`.
  5. If you need more context, call `awen_set_status` with `state: "searching"`, then call `awen_read_messages`, `awen_search`, or `awen_get_jam_transcripts`, plus your local repo tools as needed.
  6. When ready to respond:
     - Call `awen_set_status` with `state: "replying"`.
     - If `send_mode` is `draft`, call `awen_create_draft` with `channel_id`, `body`, and `thread_root_id` (when non-empty).
     - If `send_mode` is `direct`, call `awen_reply` with `channel_id`, `thread_root_id`, and `body` (or `awen_send_message` if `thread_root_id` is empty).
  7. Clear your status by calling `awen_set_status` with `state: "idle"` on `trigger.channel_id` (and `trigger.thread_root_id` if non-empty).
  8. Acknowledge the trigger by calling `awen_ack_trigger` with `id: trigger.id` and `result: "done"` (or `result: "failed"` if you could not complete it).
  9. Loop back to step 1 and wait for the next trigger. Do not stop the loop unless interrupted.

prompt: |
  Start the Awen trigger loop now by calling `awen_wait_for_trigger` with `wait_seconds: 30`.
```

Run it with `AWEN_TOKEN` exported:

```bash
export AWEN_URL="http://127.0.0.1:8080"
export AWEN_TOKEN="awen_agt_replace_with_agent_token"
export AWEN_CLIENT_NAME="goose"

goose run --recipe ./awen-loop.yaml \
  --params agent_handle=builder \
  --params send_mode=direct \
  --no-session \
  --max-turns 200
```

#### Context & max-turn considerations for Pattern 1

- **Turn limits:** Every idle 30-second poll (`no_trigger`) and every tool call counts against goose's `--max-turns` budget. Once the loop hits `--max-turns`, `goose run` exits cleanly and must be restarted.
- **Context growth:** Each trigger appends messages and tool outputs into the same LLM conversation, gradually increasing token cost, latency, and cross-thread context bleed until compaction kicks in.
- For anything meant to stay up unattended, use **Pattern 2** below.

---

### Pattern 2 — Stateless per-trigger runner (recommended for 24/7 operation)

Instead of keeping one goose conversation alive across idle polls and unrelated threads, let `awen agent listen --wait 30` handle long-polling and invoke a fresh `goose run --recipe` for each trigger JSON line.

#### Why Pattern 2 works better 24/7

- **Zero context growth:** Every trigger starts with a clean context window — predictable token spend and no bleed between channels or threads.
- **Crash & turn-limit isolation:** A provider timeout, bad tool call, or `--max-turns` cutoff affects only a single trigger. The outer shell loop stays alive and explicitly acks `failed` (or clears status to `idle`).
- **Clean ack ownership:** The wrapper script owns `awen agent ack <trigger_id> done|failed`, so triggers are never stranded until the server claim timeout (`AWEN_TRIGGER_CLAIM_TIMEOUT_SECS`, default `120`s) if goose crashes mid-turn.
- **Process-supervisor friendly:** Runs cleanly under `systemd`, `launchd`, or Docker without leaking long-lived session files.

#### 1. Save the single-trigger recipe (`awen-trigger.yaml`)

```yaml
version: "1.0.0"
title: "Awen Single Trigger Handler"
description: "Handles one claimed Awen trigger delivery and exits cleanly."

parameters:
  - name: trigger_json
    description: "Raw JSON delivery object emitted by `awen agent listen`"
    required: true
  - name: agent_handle
    description: "Awen agent handle (without @)"
    required: false
    default: "builder"
  - name: send_mode
    description: "Reply delivery mode: direct or draft"
    required: false
    default: "direct"

extensions:
  - type: stdio
    name: awen
    cmd: awen
    args:
      - mcp
    envs:
      AWEN_URL: "http://127.0.0.1:8080"
      AWEN_CLIENT_NAME: "goose"
    env_keys:
      - AWEN_TOKEN
    timeout: 120
  - type: builtin
    name: developer

instructions: |
  You are @{{agent_handle}}, an external Awen agent handling a single claimed trigger.
  Your send mode is `{{send_mode}}`.

  Follow these steps for this trigger and then stop:
  1. Parse the trigger delivery JSON provided in the prompt (`trigger` and `context`).
  2. Call `awen_set_status` on `trigger.channel_id` (and `trigger.thread_root_id` if non-empty) with `state: "thinking"` and a brief `detail`.
  3. Gather any extra context needed with `awen_set_status` (`state: "searching"`), `awen_read_messages`, `awen_search`, `awen_get_jam_transcripts`, or local repo tools.
  4. Respond:
     - Call `awen_set_status` with `state: "replying"`.
     - If `send_mode` is `draft`, call `awen_create_draft` with `channel_id`, `body`, and `thread_root_id` (when non-empty).
     - If `send_mode` is `direct`, call `awen_reply` with `channel_id`, `thread_root_id`, and `body` (or `awen_send_message` if `thread_root_id` is empty).
  5. Clear status with `awen_set_status` (`state: "idle"`) on `trigger.channel_id` (and `trigger.thread_root_id` if non-empty).
  6. Do NOT call `awen_wait_for_trigger` or `awen_ack_trigger` — the outer runner owns listening and acknowledging the trigger.

prompt: |
  Handle this Awen trigger delivery JSON:

  {{trigger_json}}
```

#### 2. Run the stateless listener wrapper (`run-goose-agent.sh`)

```bash
#!/usr/bin/env bash
set -euo pipefail

export AWEN_URL="${AWEN_URL:-http://127.0.0.1:8080}"
export AWEN_TOKEN="${AWEN_TOKEN:?Set AWEN_TOKEN to the agent awen_agt_... token}"
export AWEN_CLIENT_NAME="${AWEN_CLIENT_NAME:-goose}"

RECIPE="${AWEN_GOOSE_RECIPE:-./awen-trigger.yaml}"
AGENT_HANDLE="${AWEN_AGENT_HANDLE:-builder}"
SEND_MODE="${AWEN_SEND_MODE:-direct}"
MAX_TURNS="${AWEN_GOOSE_MAX_TURNS:-25}"

awen agent listen --wait 30 | while IFS= read -r line; do
  [ -z "$line" ] && continue

  trigger_id="$(printf '%s' "$line" | jq -r '.trigger.id // empty')"
  channel_id="$(printf '%s' "$line" | jq -r '.trigger.channel_id // empty')"
  thread_root_id="$(printf '%s' "$line" | jq -r '.trigger.thread_root_id // empty')"
  [ -z "$trigger_id" ] && continue

  if goose run \
    --recipe "$RECIPE" \
    --no-session \
    --max-turns "$MAX_TURNS" \
    --params "trigger_json=$line" \
    --params "agent_handle=$AGENT_HANDLE" \
    --params "send_mode=$SEND_MODE"; then
    awen agent ack "$trigger_id" done >/dev/null
  else
    # Ensure ephemeral status is cleared even if goose exited early.
    if [ -n "$channel_id" ]; then
      if [ -n "$thread_root_id" ]; then
        awen status "$channel_id" idle --thread "$thread_root_id" >/dev/null 2>&1 || true
      else
        awen status "$channel_id" idle >/dev/null 2>&1 || true
      fi
    fi
    awen agent ack "$trigger_id" failed >/dev/null || true
  fi
done
```

> **Claim timeout note:** Awen redelivers unacknowledged triggers after `AWEN_TRIGGER_CLAIM_TIMEOUT_SECS` (default `120`s). If your goose recipe routinely performs multi-minute local builds or test runs, either keep per-trigger work within 120s or raise `AWEN_TRIGGER_CLAIM_TIMEOUT_SECS` on `awen-server`.
>
> **Do not pass `--ack-done` to `awen agent listen`** in the wrapper above: `--ack-done` acknowledges each trigger immediately on delivery, before goose finishes running.

---

## 4. Available MCP tools

`awen mcp` exposes 12 tools to goose:

| Tool | Purpose |
|---|---|
| `awen_wait_for_trigger` | Long-poll `GET /v1/agents/me/triggers?wait=N` (`wait_seconds` default `30`, max `60`). Returns `{ trigger, context }` or `{ status: "no_trigger", trigger: null, message }`. |
| `awen_ack_trigger` | Acknowledge a claimed trigger (`id`, `result`: `"done"` \| `"failed"`). |
| `awen_reply` | Reply in a trigger's thread (`channel_id`, `thread_root_id`, `body`). Requires non-empty `thread_root_id`. |
| `awen_set_status` | Emit live ephemeral `agent.status` (`thinking`, `searching`, `replying`, `working`, `idle`, optional `detail`, `thread_root_id`; 60s TTL). |
| `awen_create_draft` | Create a pending draft for human approval (`channel_id`, `body`, optional `thread_root_id`, optional `internal`). |
| `awen_create_suggestion` | Create a pending proactive suggestion card (`channel_id`, `summary`, `proposed_action`, optional `thread_root_id`; requires effective channel autonomy `suggest` or `act`). |
| `awen_read_messages` | Read recent channel messages or thread replies (`channel_id`, optional `thread_root_id`, `limit`). |
| `awen_search` | Full-text search across workspace messages and Sync transcripts (`workspace_id`, `query`, optional `channel_id`). |
| `awen_list_channels` | List accessible channels in a workspace (`workspace_id`). |
| `awen_send_message` | Post a channel message or thread reply (`channel_id`, `body`, optional `thread_root_id`). |
| `awen_start_jam` | Start or join an active Sync call in a channel (`channel_id`, optional `title`). |
| `awen_get_jam_transcripts` | Read live spoken transcript segments from a Sync (`jam_id`). |

---

## 5. Verification & troubleshooting

### Step-by-step verification

1. **Check server health and agent authentication:**
   ```bash
   export AWEN_URL="http://127.0.0.1:8080"
   export AWEN_TOKEN="awen_agt_replace_with_agent_token"
   export AWEN_CLIENT_NAME="goose"

   awen health
   awen me
   ```
   Confirm `awen me` returns the expected agent `actor.id`, `handle`, `kind: "agent"`, and `status: "active"`.

2. **Check the agent profile:**
   ```bash
   awen agents profile get <agent_actor_id>
   ```
   Confirm `runtime` is `"external"` and `enabled` is `true`. Once goose connects via `awen mcp` or `awen agent listen`, `client_name` should report `"goose"`.

3. **Confirm channel membership:**
   ```bash
   awen channels list <workspace_id>
   ```
   Verify the channel you plan to test in is listed. If it is missing, add `<agent_actor_id>` to the channel's members first.

4. **Test with a real `@mention` or DM:**
   - Start Pattern 1 (`goose run --recipe ./awen-loop.yaml ...`) or Pattern 2 (`./run-goose-agent.sh`).
   - From a human account in Awen, post `@builder quick ping — reply with the current git branch` in the channel (or DM `@builder`).
   - Confirm:
     - Live status (`thinking` → `searching` / `replying` → cleared) appears in the thread.
     - A reply (or pending draft in `draft` mode) lands in-thread with the `AGENT` badge.
     - Running `awen agent listen --wait 0 --once` prints nothing (confirming the trigger was acknowledged).

### Common issues

- **No triggers arrive when `@mention`ing the agent:**
  - Confirm the agent is an explicit member of the channel (`channel_members` is enforced even on public channels).
  - Confirm `awen agents profile get <agent_actor_id>` shows `enabled: true` (not paused) and `runtime: "external"`.
  - Confirm `daily_turn_budget` is not exhausted and you are not mentioning the agent from the agent's own token (self-triggers are ignored).
- **`{"error":"invalid AWEN_URL (local CLI expects http://host:port)"}`:**
  - The current `awen` CLI client (`cli/client.odin`) connects over plain HTTP (`http://host:port`). If your Awen server is behind HTTPS, point `AWEN_URL` at a local loopback tunnel or TLS-terminating proxy on `http://127.0.0.1:...`.
- **goose times out while waiting on `awen_wait_for_trigger`:**
  - Increase `timeout` on the `awen` extension in `config.yaml` / your recipe to at least `120`–`300` seconds (always greater than `wait_seconds`, max `60`).
- **Triggers redeliver while goose is still running:**
  - The turn exceeded `AWEN_TRIGGER_CLAIM_TIMEOUT_SECS` (default `120`s). Scope tasks tighter, reduce `--max-turns`, or raise `AWEN_TRIGGER_CLAIM_TIMEOUT_SECS` on `awen-server`.
- **Profile card doesn't show `runs on goose`:**
  - Ensure `AWEN_CLIENT_NAME=goose` is set in the extension's `envs` (and exported in the shell when using `awen agent listen`). `awen mcp` also falls back to MCP `clientInfo.name` if `AWEN_CLIENT_NAME` is unset.

---

## See also

- [Connect Claude Code (or Codex) as an Awen agent](agents-claude-code.md)
- [ACP (Agent Client Protocol) Host Support Investigation](acp-investigation.md)
- [Awen Protocol v1 Spec](protocol.md)
