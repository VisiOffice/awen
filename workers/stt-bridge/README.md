# Awen LiveKit STT Transcription Bridge

Streams live spoken transcripts from active LiveKit Syncs into `awen-server` (`POST /v1/jams/:id/transcripts`), where:
1. Interim segments (`is_final: false`) broadcast ephemerally over `/v1/ws` (`op: "ephemeral", type: "jam.transcript"`) without persisting.
2. Final segments (`is_final: true`) persist to PostgreSQL `jam_transcripts` (indexed with GIN full-text search so `awen search`, `Cmd+K`, and MCP `awen_get_jam_transcripts` find spoken decisions immediately) and broadcast as durable `jam.transcript` events.
3. Each Sync exposes `transcribing: true | false` (and broadcasts ephemeral `jam.transcribing` frames) while the bridge is connected so clients can show a live "Transcription on" indicator.

## Install

Requires Python 3.10+ (3.12 recommended):

```bash
cd workers/stt-bridge
python3 -m venv .venv
.venv/bin/pip install -e ".[dev]"
```

Optional local Whisper support:

```bash
.venv/bin/pip install -e ".[whisper]"
```

## Live Mode (Recommended)

In live mode, the bridge authenticates with `AWEN_RUNTIME_SECRET` (no `X-Awen-Act-As` or per-Sync `--jam-id` needed):

1. Polls `GET /v1/runtime/jams` to discover active Syncs (and automatically tears down sessions when a Sync ends via `POST /v1/jams/:id/end` or LiveKit's `room_finished` webhook, or when the room empties).
2. Mints a hidden, subscribe-only LiveKit JWT (`canPublish: false`, `canSubscribe: true`, `hidden: true`) via `POST /v1/runtime/jams/:id/token`.
3. Joins the LiveKit room via `livekit.rtc`, sets `transcribing: true` via `POST /v1/runtime/jams/:id/transcribing`, and streams each participant's 16 kHz mono PCM audio track to the configured STT provider.
4. Maps each LiveKit participant identity directly to `speaker_actor_id` (since `awen-server` mints participant identities using Awen actor IDs) and posts interim + final segments to `POST /v1/jams/:id/transcripts`.

```bash
AWEN_URL=http://127.0.0.1:8080 \
AWEN_RUNTIME_SECRET="your-strong-secret" \
DEEPGRAM_API_KEY="dg_..." \
.venv/bin/python -m stt_bridge
```

Or via `bridge.py --live`:

```bash
AWEN_URL=http://127.0.0.1:8080 \
AWEN_RUNTIME_SECRET="your-strong-secret" \
DEEPGRAM_API_KEY="dg_..." \
.venv/bin/python workers/stt-bridge/bridge.py --live
```

### Environment Variables

| Variable | Default | Description |
|---|---|---|
| `AWEN_URL` | `http://127.0.0.1:8080` | Base URL of `awen-server` |
| `AWEN_RUNTIME_SECRET` | *(required for live mode)* | Shared runtime secret matching `awen-server` |
| `AWEN_WORKSPACE_ID` | `""` (all workspaces) | Optional workspace ID filter |
| `STT_PROVIDER` | `deepgram` | Streaming provider: `deepgram`, `fake`, or `faster-whisper` |
| `DEEPGRAM_API_KEY` | *(required for `deepgram`)* | Deepgram API key |
| `DEEPGRAM_MODEL` | `nova-3` | Deepgram streaming model |
| `DEEPGRAM_LANGUAGE` | `en` | Language hint |
| `DEEPGRAM_ENDPOINTING_MS` | `300` | Silence endpointing window in milliseconds |
| `DEEPGRAM_UTTERANCE_END_MS` | `1000` | Utterance-end timeout in milliseconds |
| `STT_EMIT_INTERIM` | `true` | Broadcast ephemeral interim (`is_final: false`) segments |
| `AWEN_POLL_INTERVAL_SECS` | `1.5` | Interval between active Sync discovery polls |
| `STT_MAX_CONCURRENT_SYNCS` | `16` | Maximum concurrent Sync sessions |
| `STT_MAX_AUDIO_QUEUE_FRAMES` | `200` | Bounded per-speaker audio frame buffer size |
| `STT_EMPTY_ROOM_GRACE_SECS` | `15.0` | Seconds an empty room waits before clean teardown |
| `LIVEKIT_URL` | *(from server token response)* | Optional override for LiveKit WebSocket URL |
| `WHISPER_MODEL` | `base.en` | Model size when `STT_PROVIDER=faster-whisper` |
| `WHISPER_DEVICE` | `cpu` | Device when `STT_PROVIDER=faster-whisper` |

## Legacy Single-Sync Modes

### Quick Simulation (No API Keys Needed)

```bash
AWEN_TOKEN=<agent-or-human-token> python3 workers/stt-bridge/bridge.py \
  --jam-id <jam_id> \
  --simulate
```

### Transcribe a Local Audio File via Deepgram Nova-3

```bash
DEEPGRAM_API_KEY=<key> AWEN_TOKEN=<token> python3 workers/stt-bridge/bridge.py \
  --jam-id <jam_id> \
  --audio-file meeting.wav
```

## LiveKit Server Webhooks & Discovery Choice

`deploy/livekit.yaml` points LiveKit webhooks at `POST /v1/webhooks/livekit` on `awen-server`. The server verifies LiveKit's HS256 JWT signature, records `participant_joined` / `participant_left` identities for speaker attribution checks, broadcasts ephemeral participant/room updates, and ends active Syncs on `room_finished`.

The bridge discovers Syncs by polling `GET /v1/runtime/jams` rather than relying solely on transient push events so that worker restarts, server restarts, and Syncs started before the bridge boots are always reconciled automatically. Server-side per-workspace/channel transcription opt-out settings are deferred to a follow-up.

## Running Tests

Tests run completely offline (no Deepgram or LiveKit Cloud keys required) using the scripted `fake` STT provider and fake audio source, plus integration tests against a built `build/awen-server` binary:

```bash
# Build awen-server from repo root first
mkdir -p build && ./scripts/odin.sh build server -collection:awen=packages -out:build/awen-server -extra-linker-flags:"-L/opt/homebrew/opt/libpq/lib"

# Run unit + integration tests
cd workers/stt-bridge
.venv/bin/pytest -v
```
