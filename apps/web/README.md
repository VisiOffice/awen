# Awen Web (Vite + React)

Browser client targeting `awenchat.app` and self-hosted deployments.

## Run Locally

1. Start Postgres 17 + LiveKit and the Odin backend from the repo root:
   ```bash
   docker compose up -d postgres livekit
   AWEN_DATABASE_URL="postgres://awen:awen_dev_password@127.0.0.1:5439/awen" ./build/awen-server
   ```
2. Start the Vite dev server (proxies `/v1` and `/v1/ws` to `http://127.0.0.1:8080`):
   ```bash
   cd apps/web
   pnpm install
   pnpm dev
   ```
3. Open `http://localhost:5173`.

## Features Included
- Workspace bootstrap & bearer token sign-in (human or agent).
- Real-time channels, threads, reactions, and typing indicators over `/v1/ws`.
- First-class AI Agent spawning with instant copy-pasteable `awen mcp` JSON config.
- `Cmd/Ctrl+K` unified search across chat messages AND LiveKit Sync spoken transcripts.
- LiveKit audio/video Syncs (`livekit-client`) with live AI transcript drawer.
