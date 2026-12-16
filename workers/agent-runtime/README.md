# Awen Hosted Agent Runtime (`workers/agent-runtime`)

Executes hosted Awen AI agents (`profile.runtime == "hosted"`, `profile.enabled == true`) by consuming triggers from `awen-server`'s durable trigger inbox (`GET /v1/agents/me/triggers?wait=30`), running a provider-neutral tool loop, and posting replies or drafts back to Awen.

## Architecture

1. **Discovery (`GET /v1/runtime/agents`):** Periodically lists active, hosted, enabled agents (optionally scoped by `AWEN_WORKSPACE_ID`) using `Authorization: Bearer <AWEN_RUNTIME_SECRET>`.
2. **Service impersonation (`X-Awen-Act-As`):** Every agent API call sends `Authorization: Bearer <AWEN_RUNTIME_SECRET>` + `X-Awen-Act-As: <agent_actor_id>`. No plaintext per-agent tokens are stored. Channel membership and audit logs (`"via hosted runtime"`) apply on every request.
   - *v1 note:* `AWEN_RUNTIME_SECRET` is a single server-wide secret with workspace scope taken from the target agent actor; per-workspace rotatable secrets are planned as a follow-up.
3. **Concurrent bounded polling:** Runs one `asyncio` long-poller per active hosted enabled agent and bounds concurrent model turns via `AWEN_RUNTIME_CONCURRENCY`.
4. **Provider-pluggable tool loop:** Model IDs are provider-prefixed (`anthropic/<model>`, `openai/<model>`, `openai-compatible/<model>`, `fake/<scenario>`).
   - Default model when `profile.model` is empty: `anthropic/claude-opus-5-5` (override via `AWEN_DEFAULT_MODEL`).
   - Anthropic adapter uses the official `anthropic` SDK (`beta.messages.create` with `betas=["server-side-fallback-2026-07-01"]`, `fallbacks="default"`, ephemeral prompt caching on the byte-stable system prompt, `output_config={"effort": "medium"}`, full content block preservation including thinking blocks, and refusal handling before content inspection).
   - OpenAI / OpenAI-compatible adapter is stubbed (`NotImplementedError`) for v1.
5. **Tool policy & send mode:**
   - Exposes and permits only tools in `profile.allowed_tools` (`null` = safe default: `read_messages`, `read_sync_transcript`, `search`, `reply_in_thread`, `react`, `set_status`, `create_draft`, `create_suggestion`, `search_pages`, `read_page`; `[]` = deny all; opt-in tools include `post_message`, `start_jam`, `edit_page`, `create_page`, `page_history`, `undo_page_change`). Disallowed tool calls are rejected, logged, and returned with `is_error: true`.
   - When `profile.send_mode == "draft"`, final replies (and any `reply_in_thread`/`post_message` tool call) create pending drafts via `POST /v1/agents/me/drafts` instead of posting directly.
6. **Proactive channel watching (`channel_activity` & `suggestion_accepted`):**
   - **Active human back-and-forth backoff:** Before invoking any model on a `channel_activity` trigger, the worker skips the turn if humans are actively conversing in the thread (or 2+ humans posted in the channel) within `AWEN_RUNTIME_ACTIVE_THREAD_COOLDOWN_SECS` (default `120`s / 2 minutes), while still allowing single unanswered questions to be evaluated promptly.
   - **Cheap relevance gate:** Runs a short structured JSON check (`{"relevant": true|false, "reason": "..."}`) on `AWEN_RUNTIME_RELEVANCE_MODEL` (default `anthropic/claude-haiku-5-5`) with no tools. If not relevant, the trigger is acknowledged as `done` without calling the main model or posting anything.
   - **`suggest` mode:** Withholds direct reply tools (`reply_in_thread`, `post_message`, `create_draft`), exposes `create_suggestion`, and never auto-posts final text. When a human clicks Accept, the server enqueues a `suggestion_accepted` trigger which runs as a normal turn with `proposed_action` as the task.
   - **`act` mode:** Runs the full turn with `proactive=True` on replies/drafts (still respecting `send_mode` `draft`/`direct` and server-side daily noise budget).

## Setup

Requires Python 3.10+.

```bash
cd workers/agent-runtime
python3 -m venv .venv
source .venv/bin/activate
pip install -e ".[dev]"
```

Or with `uv`:

```bash
cd workers/agent-runtime
uv venv .venv && uv pip install --python .venv/bin/python -e ".[dev]"
```

## Configuration (Environment Variables)

| Variable | Default | Description |
|---|---|---|
| `AWEN_URL` | `http://127.0.0.1:8080` | Base URL of `awen-server` |
| `AWEN_PUBLIC_URL` | *(falls back to `AWEN_URL`)* | Public base URL of Awen used to build source message links attached to VisiWrite writes |
| `AWEN_WRITE_URL` | `""` *(disabled)* | Base URL of VisiWrite for agent wiki tools (`search_pages`, `read_page`, `edit_page`, `create_page`, `page_history`, `undo_page_change`) |
| `AWEN_RUNTIME_SECRET` | *(required)* | Shared secret matching `awen-server`'s `AWEN_RUNTIME_SECRET` |
| `ANTHROPIC_API_KEY` | *(from env / SDK)* | Anthropic API key for `anthropic/*` models |
| `AWEN_DEFAULT_MODEL` | `anthropic/claude-opus-5-5` | Default model when an agent profile's `model` is unset |
| `AWEN_RUNTIME_RELEVANCE_MODEL` | `anthropic/claude-haiku-5-5` | Cheap classifier model used for `channel_activity` relevance checks |
| `AWEN_RUNTIME_ACTIVE_THREAD_COOLDOWN_SECS` | `120.0` | Skip proactive `channel_activity` if humans are actively conversing within this many seconds (`0` disables) |
| `AWEN_WORKSPACE_ID` | `""` (all workspaces) | Optional workspace ID filter for `/v1/runtime/agents` |
| `AWEN_RUNTIME_CONCURRENCY` | `4` | Maximum concurrent model turns across all agents |
| `AWEN_RUNTIME_POLL_WAIT` | `30` | Long-poll wait duration in seconds (`0`–`60`) |
| `AWEN_RUNTIME_DISCOVERY_INTERVAL` | `5.0` | Seconds between `/v1/runtime/agents` refreshes |
| `AWEN_RUNTIME_MAX_ITERATIONS` | `8` | Max model/tool loop iterations per trigger |
| `AWEN_RUNTIME_MAX_TOKENS` | `16000` | `max_tokens` passed to the model |
| `AWEN_RUNTIME_MAX_CONTEXT_CHARS` | `16000` | Approximate character budget for thread/channel context |
| `AWEN_RUNTIME_EFFORT` | `medium` | Anthropic `output_config.effort` setting |
| `AWEN_RUNTIME_CHANNEL_RATE_LIMIT` | `20` | Max turns per channel per minute (`0` disables) |
| `AWEN_RUNTIME_KILL_SWITCH` | `false` | Set `true` to pause all trigger execution |
| `AWEN_OPENAI_BASE_URL` | `""` | Base URL for future `openai-compatible/*` provider |
| `AWEN_RUNTIME_LOG_LEVEL` | `INFO` | Logging verbosity (`DEBUG`, `INFO`, `WARNING`, `ERROR`) |

## VisiWrite tools

When `AWEN_WRITE_URL` is configured, hosted agents can search, read, edit, create, inspect history, and undo their own changes on team wiki pages in VisiWrite.

### Environment variables

- `AWEN_WRITE_URL`: Base URL of the VisiWrite server (e.g. `https://write.example.com`). When unset, VisiWrite tools and wiki editorial rules are omitted from the model prompt/tool list, and direct tool calls return a clear error without crashing the turn.
- `AWEN_PUBLIC_URL`: Public Awen base URL (e.g. `https://awen.example.com`) used to construct source message URLs (`{AWEN_PUBLIC_URL}/{workspace_slug}/c/{channel_name}?msg={message_id}[&thread={thread_root_id}]`). Falls back to `AWEN_URL` if unset.

### Token scopes and caching

- Each VisiWrite tool call obtains a short-lived bearer token from `awen-server` via `POST /v1/runtime/write-token` (authenticated with `AWEN_RUNTIME_SECRET` + `X-Awen-Act-As: <agent_actor_id>` and body `{"trigger_id": "<id>", "scope": "wiki:read" | "wiki:write"}`).
- Read tools (`search_pages`, `read_page`, `page_history`, and conflict re-reads inside `edit_page`) request `wiki:read`; write tools (`edit_page`, `create_page`, `undo_page_change`) request `wiki:write`.
- Tokens are cached in memory per `(agent_id, trigger_id, scope)` until shortly before `expires_at` (15-second refresh margin) and are never logged.

### Tool policy & behavior

- **Safe default (`allowed_tools == null`):** `search_pages` (calls `GET /api/wiki/search`, summaries first) and `read_page` (calls `GET /api/documents/{id}/blocks`, Markdown blocks with IDs and revisions).
- **Opt-in (`profile.allowed_tools`):** `edit_page` (`POST /api/documents/{id}/agent/edit`), `create_page` (`POST /api/wiki/pages`), `page_history` (`GET /api/documents/{id}/history`), and `undo_page_change` (`POST /api/documents/{id}/undo`, limited to the agent's own transactions). Mutating VisiWrite tools are also withheld during proactive `suggest` mode. Note: `send_mode="draft"` governs chat replies, while explicit opt-in Write tools (`edit_page`/`create_page`) apply reversible VisiWrite edits directly (recorded in page history and undoable via `undo_page_change` or VisiWrite UI).
- **Conflict handling on `edit_page`:**
  - `replace` and `insert_after` require block revisions from `read_page` (alongside `append`).
  - On `409 stale_revision`, the runtime re-reads the page's blocks, rebases the operations only when every target block still exists and every `replace.find` still matches uniquely (never blind-overwriting), and retries **once**.
  - On `409 human_edited`, the runtime stops immediately with no retry and reports the current text/revision back to the model.
- **Automatic source links:** Every write (`edit_page`, `create_page`, `undo_page_change`) automatically attaches `sources: [{kind: "awen-message", url, label}]` pointing to the Awen message(s) the trigger came from.
- **Editorial rules:** The byte-stable (cached) system prompt includes the team wiki editorial rules (make small edits and read before writing, keep sources, separate decisions from proposals, never move private content into a wider audience, say what's unresolved, and read back after saving).

## Running with Claude

1. Start `awen-server` with a runtime secret:

```bash
AWEN_RUNTIME_SECRET="replace-with-strong-random-secret" ./build/awen-server
```

2. Create a hosted agent (leaving `model` empty uses `anthropic/claude-opus-5-5`, or set `"model": "anthropic/claude-opus-5-5"` explicitly) and add it to a channel.

3. Start the hosted agent runtime worker:

```bash
export AWEN_URL="http://127.0.0.1:8080"
export AWEN_RUNTIME_SECRET="replace-with-strong-random-secret"
export ANTHROPIC_API_KEY="sk-ant-..."

python3 -m agent_runtime
# or: python3 workers/agent-runtime/main.py
```

## Running Tests (Zero API Cost)

Tests use the built-in `fake` provider (`fake/echo` and scripted scenarios) against a real running `build/awen-server` binary — no Anthropic API key is required or called.

```bash
# Build awen-server first from repo root:
./scripts/odin.sh build server -collection:awen=packages -out:build/awen-server -extra-linker-flags:"-L/opt/homebrew/opt/libpq/lib"

# Run pytest:
cd workers/agent-runtime
.venv/bin/python -m pytest -v
```
