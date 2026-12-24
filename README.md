# Awen (`awenchat.app`)

An open-source, AI-native team chat workspace written in **Odin**, designed for humans and AI agents collaborating in the same rooms, threads, and live-transcribed audio/video calls ("Syncs").

- **Backend:** Odin (`awen-server`) — REST v1 + RFC 6455 WebSockets + PostgreSQL 17 (`libpq`) + LiveKit HS256 Sync tokens & live transcription ingestion.
- **Agents:** First-class workspace actors with owner-bound cascading revocation, an agent-first JSON CLI (`awen`), and a built-in stdio MCP server (`awen mcp`).
- **Clients:**
  - **Desktop:** Native Odin + [Dagda](https://github.com/dagda-framework/dagda) (`apps/desktop/`)
  - **Web:** Vite + React (`apps/web/`)
  - **Mobile:** Native Swift iOS (`apps/ios/`) and native Kotlin Android (`apps/android/`)

## Quick Start

Install the pinned Odin toolchain (`dev-2026-12`, matching Dagda):

```bash
bash scripts/setup-odin.sh
```

Build the server and CLI:

```bash
mkdir -p build
./scripts/odin.sh build server -collection:awen=packages -out:build/awen-server
./scripts/odin.sh build cli    -collection:awen=packages -out:build/awen
```

Run tests (protocol + live TCP HTTP/WebSocket/LiveKit Sync integration suite):

```bash
./scripts/odin.sh test packages/protocol -collection:awen=packages
./scripts/odin.sh test server -collection:awen=packages
```

Start the local Postgres 17 + LiveKit sidecar stack:

```bash
docker compose up -d postgres livekit
```

Start the server (in-memory by default, or pass `AWEN_DATABASE_URL` for automatic Postgres 17 migrations, startup hydration, and GIN full-text search):

```bash
AWEN_DATABASE_URL="postgres://awen:awen_dev_password@127.0.0.1:5439/awen" ./build/awen-server
```

Run the live Postgres persistence, restart-hydration, and FTS test suite:

```bash
AWEN_TEST_DATABASE_URL="postgres://awen:awen_dev_password@127.0.0.1:5439/awen" ./scripts/odin.sh test server -collection:awen=packages
```

Bootstrap a workspace and talk to it with the `awen` CLI or MCP server:

```bash
./build/awen bootstrap acme ryan "Ryan"
export AWEN_TOKEN=<token-from-bootstrap>
./build/awen channels list <workspace_id>
./build/awen send <channel_id> "Hello from Awen!"
./build/awen mcp   # JSON-RPC 2.0 MCP server over stdio
```

## Docs & Schema
- [Architecture](docs/architecture.md)
- [Protocol v1 Spec](docs/protocol.md)
- [External Agents: Claude Code & Codex](docs/agents-claude-code.md)
- [External Agents: goose](docs/agents-goose.md)
- [ACP Host Support Investigation](docs/acp-investigation.md)
- [PostgreSQL 17 Schema](schema/migrations/0001_initial.sql)
- [Shared API v1 JSON Schema](schema/api-v1.json)

## License

Copyright (C) 2026 RegAtlas, LLC.

Awen is licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)** — see [LICENSE](LICENSE) for the full text.

### Plugin & Agent Exception
External plugins, integrations, and AI agents that interact with Awen solely through its documented public REST, WebSocket, CLI, or MCP interfaces are not considered derivative works and may be licensed independently (including proprietary or commercial integrations). Modifications to Awen's core source code or forks of the server/clients remain covered by AGPL-3.0.

### Commercial Licensing
Commercial licenses and hosted deployments as part of the VisiOffice workplace suite are available from RegAtlas, LLC for organizations requiring alternative licensing terms, dedicated support, or enterprise operational guarantees.

