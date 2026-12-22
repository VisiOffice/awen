# Investigation: ACP (Agent Client Protocol) Host Support for Awen

> **Status:** Investigation only — **no commitment to build**.
> **Related issues:** `#130` (goose guide + ACP investigation), `#125` (tool approvals / "Ask before"), `#126` (activity trail / "What I did").

## Executive Summary

Awen already supports external coding agents (Claude Code, Codex CLI, goose) via `awen mcp` (`cli/mcp.odin`) and `awen agent listen` (`cli/agent_listen.odin`) over the durable trigger inbox (`server/store_triggers.odin`). That integration works today with zero server changes, because Awen acts as an **MCP tool server** that an external agent calls.

**ACP (Agent Client Protocol)** flips that control plane: an **ACP host** spawns and drives an ACP-compatible agent subprocess (such as `goose acp`) over bidirectional JSON-RPC 2.0 stdio, receiving structured tool-call telemetry (`session/update`), intercepting permission gates (`session/request_permission`), and controlling turn execution and cancellation (`session/prompt`, `session/cancel`).

### Verdict

- **Do not build ACP host support right now.** Stay on `awen mcp` + `awen agent listen` while `#125` (tool approvals) and `#126` (activity trail) land and stabilize.
- **If we build ACP support later, build Option A1: a client/CLI-side ACP bridge (`awen agent bridge-acp --command "goose acp"`).** It preserves Awen's multi-tenant server boundary, runs where the developer's repository and credentials live, and maps cleanly onto Awen's external-agent auth (`runtime: "external"`, agent bearer token).
- **Do not build Option B (server-side ACP host inside `awen-server`).** Running general-purpose coding agents on a multi-tenant chat server creates severe isolation, secret-management, and deployment overhead that contradicts Awen's architecture.

---

## 1. What ACP Provides (vs. `awen mcp`)

ACP is an open JSON-RPC 2.0 protocol (originated by Zed and adopted by agents including Block's `goose acp`) that standardizes communication between a **host client** (editor, desktop app, or bridge) and a **coding agent subprocess** over `stdio`.

| Capability | Today (`awen mcp`) | With an ACP Host (`goose acp`, etc.) |
|---|---|---|
| **Control direction** | Agent drives loop and calls Awen as an MCP tool server | Host drives turns (`session/prompt`) and cancels them (`session/cancel`) |
| **Local tool visibility** | None — Awen only sees Awen MCP calls unless the agent self-reports | Structured `session/update` notifications (`tool_call`, `tool_call_update`, `plan`) for every local shell/file/MCP tool call |
| **Permission interception** | Local terminal/IDE prompts only; invisible to Awen teammates | Agent pauses on `session/request_permission` and awaits host decision (`allow_once`, `allow_always`, `reject_once`, `reject_always`, `cancelled`) |
| **Reply / `send_mode` enforcement** | Prompt-driven (agent instructed to call `awen_reply` vs `awen_create_draft`) | Host can deterministically route final output to message vs draft based on `profile.send_mode` |
| **Session management** | Managed manually via long-running prompt loop or wrapper script | First-class `session/new` (injecting `cwd` + `mcpServers`) and `session/load` / `session/resume` |
| **Cancellation** | `notifications/cancelled` cancels in-flight MCP calls, not the agent's local loop | Explicit `session/cancel` aborts the active turn cleanly |

### Core ACP JSON-RPC 2.0 Surface

- **Initialization & sessions (Client → Agent):**
  - `initialize` — negotiates protocol version and capabilities; returns agent identity (`agentInfo`).
  - `session/new` — creates a session with working directory (`cwd`) and attached `mcpServers` (meaning an Awen ACP bridge can pass `awen mcp` directly into the spawned ACP agent so it retains full Awen read/search/Sync tools).
  - `session/load` / `session/resume` — reattaches an existing session if the agent supports persistence.
- **Turn lifecycle (Client → Agent):**
  - `session/prompt` — starts a turn with prompt content blocks (text, context).
  - `session/cancel` — interrupts an in-progress turn.
- **Streaming & telemetry (Agent → Client notifications):**
  - `session/update` — carries typed payloads: `agent_message_chunk`, `agent_thought_chunk`, `plan`, `tool_call`, and `tool_call_update` (`pending` → `in_progress` → `completed` | `failed`, with tool title, kind, and optional diffs/locations/output).
- **Cooperative permission gate (Agent → Client reverse-RPC request):**
  - `session/request_permission` — pauses execution and asks the host to choose among presented option kinds (`allow_once`, `allow_always`, `reject_once`, `reject_always`) or respond `cancelled`.

---

## 2. Grounding in Awen's Current Architecture

Per [architecture.md](architecture.md) and the current codebase:

- **`server/` (`awen-server`, Odin):** Single multi-tenant HTTP/1.1 + RFC 6455 WebSocket binary backed by PostgreSQL 17 (`Memory_Store` for dev/tests, `Pg_Store` for prod). Enforces all agent guardrails in one place (`server/store_triggers.odin`): explicit channel membership, no self-triggers, hop limits (`AWEN_TRIGGER_MAX_HOPS = 3`), deduplication, daily turn budgets, and claim timeouts (`AWEN_TRIGGER_CLAIM_TIMEOUT_SECS = 120`s). Ephemeral status (`server/agent_status.odin`, 60s TTL, 200-char detail cap) and external client identity (`server/agent_client.odin`, 15-min TTL) live in memory.
- **`workers/agent-runtime/` (Python):** Separate hosted runtime service authenticating via `AWEN_RUNTIME_SECRET` + `X-Awen-Act-As` (`server/runtime_auth.odin`), restricted strictly to `profile.runtime == "hosted"` and `enabled == true`.
- **`cli/` (`awen`, Odin):** Lightweight agent-first JSON CLI with built-in concurrent stdio MCP server (`cli/mcp.odin`, `cli/mcp_triggers.odin`) and trigger stream listener (`cli/agent_listen.odin`). Currently uses raw TCP HTTP/1.1 (`cli/client.odin`, plain `http://` only — no TLS or WebSocket client yet).
- **`apps/desktop/` (`awen-desktop`, Odin + Dagda):** Native GPU-rendered desktop client with `libcurl` HTTP/WebSocket transport (`apps/desktop/worker.odin`), OS credential store, and agent management UI (`apps/desktop/agent_panels.odin`, `apps/desktop/agents_ui.odin`).

---

## 3. Architecture Comparison

### Option A: Client/CLI-Side ACP Bridge (Recommended if built)

The ACP host runs on the **user's workstation, devbox, or CI runner** — never on `awen-server`. It authenticates as a standard `runtime: "external"` agent with the agent's own `awen_agt_...` bearer token.

```text
  Developer Machine / Private Runner (trusted local boundary)
  +-------------------------------------------------------------------+
  |  awen agent bridge-acp --command "goose acp"  (or Desktop Host)   |
  |    |                                     ^                        |
  |    | JSON-RPC 2.0 stdio                  | session/update         |
  |    | (initialize, session/new,           | session/request_perm   |
  |    v  session/prompt, session/cancel)    |                        |
  |  [ ACP Agent Subprocess: goose acp ]     |                        |
  |    |-- Local repo / shell / git / LLM API keys                    |
  |    +-- Optional injected `awen mcp` for read/search/Sync context  |
  +--------------------------+----------------------------------------+
                             | HTTPS + WSS (Authorization: Bearer awen_agt_...)
                             v
  +-------------------------------------------------------------------+
  |  awen-server (multi-tenant, untrusted by local filesystems)       |
  |    - GET  /v1/agents/me/triggers?wait=30   (durable inbox)        |
  |    - POST /v1/agents/me/status             (live status)          |
  |    - POST /v1/channels/:id/messages | /v1/agents/me/drafts        |
  |    - #125 tool approval cards  |  #126 activity trail entries     |
  +-------------------------------------------------------------------+
```

There are two packaging shapes under Option A:

1. **Option A1 — CLI bridge (`awen agent bridge-acp --command "goose acp"`):**
   - Lives in `cli/` alongside `awen agent listen` and `awen mcp`.
   - Works identically on headless Linux devboxes, macOS/Windows terminals, `systemd` services, and Docker containers with zero GUI dependencies.
   - Clean, small Odin surface; easy to test with fake ACP stdio scripts.
2. **Option A2 — Desktop app (`apps/desktop/`) hosting local ACP stdio:**
   - Lets non-CLI users start/stop a local ACP agent from `apps/desktop/agent_panels.odin` and reuse existing `libcurl` HTTPS/WS plumbing and OS keyring tokens.
   - Significantly higher surface area: cross-platform subprocess supervision, orphan/zombie cleanup on crash or tray exit, working-directory pickers, and platform packaging/sandboxing (macOS notarization / Linux flatpak restrictions).
   - If ever desired, A2 should spawn and supervise A1 (`awen agent bridge-acp`) rather than reimplementing the ACP state machine inside the UI binary.

**Why Option A fits Awen cleanly:**
- `awen-server` never touches users' local filesystems, git SSH keys, or LLM provider keys.
- Multi-tenant isolation is preserved automatically: the bridge holds only one agent's bearer token, scoped to that agent's `channel_members` and owner revocation cascade.
- Existing `runtime: "external"` checks keep `X-Awen-Act-As` blocked.

### Option B: Server-Side ACP Host (Not Recommended)

`awen-server` (or `workers/agent-runtime/`) spawns `goose acp` or other ACP binaries directly on server infrastructure.

**Why Option B is a poor fit:**
- **Security & multi-tenant isolation:** Coding agents execute arbitrary shell commands, read files, and install packages. Hosting them safely for multiple workspaces requires per-tenant microVM/container isolation (Firecracker, gVisor, Kata), strict network egress filtering, disk quotas, and per-workspace secret vaults — a completely separate compute platform from `awen-server`.
- **Wrong locality:** Most users running `goose acp` want the agent operating on *their* local checkout, dev database, or private internal network — none of which exist on a hosted `awen-server`.
- **Operational & deployment bloat:** Awen's self-hosting story relies on a lean Odin server binary + Postgres 17. Bundling third-party agent binaries, Node/Python/Rust toolchains, and arbitrary provider credentials into server images breaks that simplicity.
- **No advantage over `workers/agent-runtime/` for cloud agents:** Hosted cloud agents that only call Awen/wiki/HTTP tools are already handled more safely, cheaply, and deterministically by `workers/agent-runtime/`'s provider-neutral tool loop without spawning per-turn subprocesses.

### Side-by-Side Comparison

| Dimension | Option A1: CLI Bridge (`bridge-acp`) | Option A2: Desktop ACP Host | Option B: Server-Side ACP Host |
|---|---|---|---|
| **Multi-tenant security** | Strong (local trust boundary, scoped bearer token) | Strong (same) | Poor without microVM/sandbox infra |
| **Access to local repo & tools** | Native | Native | None (requires repo sync / cloud workspaces) |
| **Secret custody (LLM/git keys)** | Stays on user's machine | Stays on user's machine | Must be stored & isolated server-side |
| **Headless / 24/7 operation** | Excellent (`systemd` / Docker / devbox) | Tied to logged-in desktop session | Always-on, but high ops burden |
| **Server deployment impact** | Minimal (API endpoints only) | Minimal (API endpoints only) | Major (container/VM runtime + image bloat) |
| **Implementation complexity** | Medium | High (A1 + cross-platform UI/process mgmt) | Very High (sandboxing + multi-tenant compute) |

---

## 4. Mapping ACP Primitives to Awen

### Overview Table

| ACP Primitive | Direction | Awen Primitive | Notes |
|---|---|---|---|
| `initialize` (`agentInfo.name`) | Agent → Host | `POST /v1/agents/me/client` + `X-Awen-Client` | Reports e.g. `goose (ACP)` on profile card & presence |
| `session/new` (`cwd`, `mcpServers`) | Host → Agent | Local repo path + optional `awen mcp` | Gives ACP agent Awen read/search/Sync tools automatically |
| `session/prompt` | Host → Agent | `GET /v1/agents/me/triggers?wait=30` | Trigger `kind` + `context` formatted into prompt turn |
| `session/update` (`tool_call`, `tool_call_update`) | Agent → Host | `POST /v1/agents/me/status` + **`#126` activity trail** | Throttled live status + persisted "What I did" log |
| `session/update` (`agent_message_chunk`) | Agent → Host | `POST /v1/channels/:id/messages` or `/v1/agents/me/drafts` | Deterministic `send_mode` (`direct` vs `draft`) routing |
| `session/request_permission` | Agent → Host | **`#125` "Ask before" approval cards** | Policy check (`allow`/`ask_before`/`deny`); async wait in bridge |
| `session/cancel` | Host → Agent | Pause / timeout / Stop signal → `triggers/:id/ack` (`failed`) | Aborts active turn cleanly and clears status to `idle` |

### 4.1 `session/update` → `#126` Activity Trail ("What I did") + `agent.status`

- **Live status (`server/agent_status.odin`):**
  - On `session/prompt` start: emit `state: "thinking"`.
  - On `tool_call` / `tool_call_update` (`in_progress`): map read/search tool kinds to `state: "searching"` and write/shell/execute kinds to `state: "working"`, placing the sanitized tool title in `detail` (clamped to `MAX_AGENT_STATUS_DETAIL_CHARS = 200`). Throttle updates (e.g., max 1 per 1–2 seconds) so rapid tool sequences don't spam WebSockets, and refresh before the 60s TTL expires.
  - On `agent_message_chunk` (final reply): emit `state: "replying"`, then `state: "idle"` once sent.
- **Persistent activity trail (`#126` "What I did"):**
  - Buffer completed/failed `tool_call` entries during the turn (tool name, concise summary, status `completed`/`failed`, duration — **never** raw file bodies or environment secrets).
  - Attach or submit the structured trail to `#126`'s server API when posting the reply/draft (or incrementally during the turn).
  - **Design prerequisite for `#126`:** Ensure `#126`'s activity-trail persistence exposes an authenticated `/v1/agents/me/...` endpoint (accessible to `runtime: "external"` agent tokens, not exclusively to `workers/agent-runtime/`), with strict size caps and redaction expectations.

### 4.2 `session/request_permission` → `#125` Tool Approvals ("Ask before" cards)

This is the highest-value — and trickiest — piece of the bridge because it bridges **two different timing models**:

- **ACP side (synchronous, held stdio RPC):** When `goose acp` sends `session/request_permission`, it blocks the turn until the bridge replies on stdout with a chosen `optionId` (matching `allow_once`, `allow_always`, `reject_once`, or `reject_always`) or `cancelled`.
- **Awen side (asynchronous, durable chat card):** Humans may take 5 seconds or 20 minutes to click Approve or Deny on a `#125` approval card from desktop, web, or mobile.

**How the local bridge resolves this cleanly:**

1. **Evaluate policy from `#125` (`allow` / `ask_before` / `deny`):**
   - `allow`: Bridge replies immediately to ACP with `allow_once` (or `allow_always` if scoped to a persistent rule) and records the tool call in `#126`. Zero human interruption.
   - `deny`: Bridge replies immediately with `reject_once` (or `reject_always`), records the denial in `#126`, and lets the agent recover or explain why it couldn't proceed.
   - `ask_before`:
     1. Bridge creates a durable pending `#125` approval card in the trigger's channel/thread describing the requested tool call (`title`, sanitized arguments/target).
     2. Bridge updates `agent.status` to `working` (e.g., `detail: "Waiting for approval: <tool>"`) and **holds the ACP `session/request_permission` request open** while awaiting the resolution event over Awen WebSocket (or polling fallback).
     3. When a human resolves the card:
        - **Approve** → bridge sends ACP `selected` with the matching `allow_once` (or `allow_always`) option ID.
        - **Deny** → bridge sends ACP `selected` with the matching `reject_once` (or `reject_always`) option ID.
        - **Approval expires / agent paused / bridge shutting down** → bridge replies `cancelled` to `session/request_permission`, sends `session/cancel` to abort the turn, clears status to `idle`, and acks the trigger as `failed`.

2. **Critical server interaction — Trigger Claim Timeout (`120`s):**
   - Today, `server/store_triggers.odin` releases any `claimed` trigger back to `pending` after `AWEN_TRIGGER_CLAIM_TIMEOUT_SECS` (default `120`s).
   - If a human takes 3 minutes to approve a `#125` card while the bridge is holding `session/request_permission`, the server would prematurely redeliver the trigger to another claim!
   - **Required server fix if building ACP:** Add either a lightweight trigger lease heartbeat (`POST /v1/agents/me/triggers/:id/heartbeat`) that the bridge refreshes while a turn or approval is live, or automatically suspend claim expiry while a `#125` approval referencing that `trigger_id` is `pending`.

### 4.3 `session/prompt` + `session/cancel` → Trigger Inbox (`GET /v1/agents/me/triggers`, `ack`)

- **Claim & dispatch:** Bridge long-polls `GET /v1/agents/me/triggers?wait=30` (same inbox as `awen agent listen`). When a trigger arrives, it renders `trigger` + `context` (message body, author, channel/thread metadata, `automation_run` prompt, `suggestion_accepted` action, or Sync transcript context) into an ACP `session/prompt` call.
- **Session scoping:**
  - *Stateless default:* One `session/new` per trigger (matches Pattern 2 in [agents-goose.md](agents-goose.md) — bounded context, clean isolation).
  - *Optional per-thread cache:* Map `(channel_id, thread_root_id)` → `session_id` in an LRU cache (with configurable max turns/idle TTL) so follow-up `thread_reply` triggers reuse warm ACP context via `session/load` / existing session.
- **Reply routing (`send_mode`):**
  - If the bridge posts the accumulated `agent_message_chunk` output itself, it enforces `profile.send_mode` (`direct` → `POST /v1/channels/:id/messages`, `draft` → `POST /v1/agents/me/drafts`) deterministically outside the LLM.
  - If `awen mcp` is also passed via `session/new.mcpServers` for reading extra messages/search/Sync transcripts, either restrict the injected MCP server to read-only tools (so the agent doesn't double-post) or disable bridge auto-posting when the agent already replied via MCP.
- **Cancellation & shutdown:**
  - On SIGINT/SIGTERM, max-turn timeout, or `agent.profile_updated` (`enabled: false`), the bridge sends `session/cancel`, cancels any held `session/request_permission`, sets `agent.status` to `idle`, and calls `POST /v1/agents/me/triggers/:id/ack` with `{"result": "failed"}`.
  - On normal completion, after posting reply/draft + `#126` trail + `idle`, it calls `ack` with `{"result": "done"}`.

---

## 5. Effort Estimate (Per Component)

Sizing legend: **S** = 1–2 days, **M** = 3–5 days, **L** = 1–2 weeks, **XL** = multi-week / new infrastructure tier.

| Component | Target Area | Size | Dependencies & Notes |
|---|---|---|---|
| **HTTPS/TLS + WebSocket support in `cli/`** | `cli/client.odin` (or shared `packages/client/`) | **M** | `cli/client.odin` is currently plain TCP `http://` only; production `bridge-acp` needs HTTPS and WS event subscription for `#125` approval resolutions and agent pause signals |
| **Trigger lease heartbeat / approval-aware claim expiry** | `server/store_triggers.odin`, `server/api.odin` | **S** | Prevents 120s claim redelivery during long local tool runs or human `#125` approval waits |
| **External-agent APIs for `#125` & `#126`** | `server/` (`#125` approvals, `#126` activity trail) | **S–M** | Ensure external agent tokens can create/await `#125` approval cards and attach `#126` activity trail entries |
| **ACP JSON-RPC 2.0 stdio client & subprocess supervisor** | `cli/` (new `acp_*.odin` + tests) | **M** | Spawn child process, non-blocking stdio reader/writer, `initialize`, `session/new`, `session/prompt`, `session/cancel`, `session/update`, `session/request_permission` |
| **`awen agent bridge-acp` command** | `cli/` | **M** | Trigger inbox loop, status throttling, deterministic `send_mode` posting, `#125` permission bridge, `#126` trail buffering, graceful shutdown |
| **End-to-end integration tests (fake ACP + `goose acp`)** | `cli/` + `server/` | **S** | Deterministic fake ACP script in CI + manual verification against real `goose acp` |
| *Optional Phase 2:* Desktop-managed local ACP host UI | `apps/desktop/` | **L** | Cross-platform process lifecycle, folder picker, UI controls in `agent_panels.odin` (better implemented as a supervisor around `awen agent bridge-acp`) |
| *Not recommended:* Server-side sandboxed ACP host (Option B) | New compute infra | **XL** | MicroVM/container orchestration, tenant egress/secret isolation, workspace storage |

**Total for Option A1 (CLI ACP bridge MVP):** roughly **3–4 engineering weeks** end-to-end (assuming `#125` and `#126` already exist on the server).

---

## 6. Trade-Offs vs. Staying on `awen mcp`

### Reasons to stay on `awen mcp` for now

- **Already ships and works across every major client:** Claude Code, Codex CLI, goose, and any MCP client work today via `awen mcp` + `awen agent listen` (see [agents-claude-code.md](agents-claude-code.md) and [agents-goose.md](agents-goose.md)).
- **Low protocol churn:** MCP stdio (`2024-11-05` in `cli/mcp.odin`) is already battle-tested in Awen. ACP and `goose acp` are younger and still evolving around session resumption, permission persistence, and extension metadata.
- **Zero extra runtime plumbing:** `awen mcp` does not need a WebSocket client or process supervisor in `cli/`.
- **Stateless per-trigger goose runs already solve reliability:** Pattern 2 (`awen agent listen` + `goose run --recipe`) already eliminates context bloat and isolates crashes without needing ACP.

### What only an ACP bridge unlocks

- **Real `#125` approval cards for local side effects:** Teammates in Awen can approve or deny a local agent's shell command or file edit directly in chat instead of someone babysitting a terminal window.
- **Automatic `#126` "What I did" trails for external agents:** Every local file read, grep, test run, and edit shows up in Awen's activity trail without trusting the LLM to summarize its own tool calls.
- **Deterministic guardrails & cancellation:** `send_mode` (`draft` vs `direct`) and mid-turn cancellation (`session/cancel`) are enforced by the bridge rather than hoped for in prompt instructions.

---

## 7. Open Questions (Before Any Implementation)

1. **CLI transport unification:** Should `cli/` adopt `packages/client/` + `libcurl` (already used by `apps/desktop/`) to gain HTTPS and RFC 6455 WebSocket support, or keep `cli/` dependency-free? (Note: HTTPS support in `cli/` is valuable independently of ACP.)
2. **Double-post prevention when injecting `awen mcp`:** If `bridge-acp` passes `awen mcp` in `session/new.mcpServers` so the ACP agent can call `awen_read_messages` / `awen_search` / `awen_get_jam_transcripts`, should `awen mcp` support a `--read-only` flag so only the bridge posts replies/drafts?
3. **Secret redaction in `#126` trails:** Local ACP `tool_call_update` payloads can include file contents, shell command arguments, or env output. What strict client-side redaction/truncation policy must the bridge enforce before publishing local tool metadata to a shared team channel?
4. **Approval ownership & multi-user channels:** When an external agent running on Alice's laptop requests `#125` permission in a shared channel, should *any* channel member be allowed to click Approve, or only the **agent owner** (since approving executes a command on Alice's machine)? For local ACP agents, restricting `#125` local-tool approval to the agent's owner by default is strongly advisable.
5. **Session lifetime policy:** Should `bridge-acp` default to stateless per-trigger sessions (safer, lower token usage) or per-thread session reuse with idle eviction?
6. **Target ACP ecosystem breadth:** Beyond `goose acp`, which ACP agents do Awen users actually run in practice, and do their `session/request_permission` option schemas behave consistently?

---

## 8. Recommendation & When to Revisit

**Recommendation: Do not build ACP host support yet.** Keep external agents centered on `awen mcp` and `awen agent listen`, and invest near-term engineering effort in shipping `#125` (tool approvals), `#126` (activity trail), and HTTPS support in `cli/client.odin`.

**Revisit and green-light Option A1 (`awen agent bridge-acp`) when all three conditions hold:**

1. `#125` ("Ask before" approval cards) and `#126` ("What I did" activity trails) are shipped and have stable external-agent APIs (including owner-only approval scoping for local execution).
2. `cli/` supports HTTPS (and ideally WebSockets) so `awen` works seamlessly against hosted `https://` Awen servers without a local proxy.
3. Teams actively running local external agents (`goose`, Claude Code, etc.) ask for in-chat approval of local tool calls or structured local-tool activity trails that `awen mcp` cannot observe.
