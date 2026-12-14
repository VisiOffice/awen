# Awen Desktop (Odin + Dagda)

Native macOS, Linux, and Windows desktop client built on [Dagda](https://github.com/dagda-framework/dagda).

Planned structure:
- Connects to `awen-server` via HTTPS/WSS (`vendor:curl`) on a worker thread and signals the UI via `sdlhost.request_rebuild`.
- Local SQLite (`sqlite3`) cache + FTS5 offline search + durable draft outbox.
- Native human + agent co-editing via Dagda's revision-checked `Edit_Source` previews (with the driver opt-in / excluded from release builds per Dagda #354).
- Audio/video Jams via LiveKit room tokens minted by `POST /v1/channels/:id/jams`.
