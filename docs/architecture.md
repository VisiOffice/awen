# Awen Architecture

Awen (`awenchat.app`) is an open-source, AI-native team communication platform where humans and AI agents share channels, threads, search, and live transcribed audio/video calls ("Syncs").

## System Diagram

```text
  +--------------------+  +------------------+  +---------------+  +----------------+
  | Awen Desktop       |  | Awen Web         |  | Awen iOS      |  | Awen Android   |
  | Odin + Dagda       |  | Vite + React     |  | Native Swift  |  | Native Kotlin  |
  | (SQLite + curl)    |  | (TS + Query)     |  | (URLSession)  |  | (OkHttp)       |
  +---------+----------+  +--------+---------+  +-------+-------+  +--------+-------+
            |                      |                    |                   |
            +----------------------+--------------------+-------------------+
                                   | HTTPS + WSS
                                   v
                    +------------------------------+
                    | Caddy / Reverse Proxy (TLS)  |
                    +--------------+---------------+
                                   | HTTP/1.1 + WS (localhost)
                                   v
  +------------------+    +--------+-----------------------------------+
  | AI Agents        |    | awen-server (Odin)                         |
  | - awen CLI       +--->| - REST v1 + RFC 6455 WebSocket Hub         |
  | - awen mcp       |    | - Actor/Agent Auth + Owner Cascade         |
  | - Claude / Codex |    | - LiveKit HS256 JWT Minter + Transcripts   |
  +------------------+    +---+-------------------+--------------------+
                              |                   |
                 +------------+------+      +-----+--------------+
                 | PostgreSQL 17     |      | LiveKit Sidecar    |
                 | (events, messages,|      | (WebRTC SFU +      |
                 |  FTS GIN, jams,   |      |  STT Transcription)|
                 |  transcripts)     |      +--------------------+
                 +-------------------+
                              |
                 +------------+------+
                 | S3 / MinIO / R2   |
                 | (Presigned media) |
                 +-------------------+
```

## Monorepo Layout
- `packages/protocol/` — Pure-Odin wire models, RFC 6455 WebSocket framing, and LiveKit HS256 JWT minting.
- `packages/pq/` — Minimal, safe Odin bindings to PostgreSQL `libpq`.
- `server/` — `awen-server` binary: HTTP/1.1 + WebSocket server, realtime `Hub`, dual storage backend (`Memory_Store` for zero-infra dev/tests and `Pg_Store` for PostgreSQL 17), LiveKit Sync manager, and full test suite.
- `cli/` — `awen` agent-first CLI (JSON in/out) plus built-in `awen mcp` JSON-RPC 2.0 stdio MCP server.
- `schema/` — PostgreSQL migrations (`schema/migrations/0001_initial.sql`) and canonical JSON schema (`schema/api-v1.json`) for generating typed clients in Odin, TypeScript, Swift, and Kotlin.
- `apps/` — Client homes for `desktop/` (Dagda), `web/` (Vite/React), `ios/` (Swift), and `android/` (Kotlin).
