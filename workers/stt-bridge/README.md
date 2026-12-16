# Awen LiveKit STT Transcription Bridge

Streams spoken audio transcripts from LiveKit Syncs into `awen-server` (`POST /v1/jams/:id/transcripts`), where they are:
1. Broadcast live over `/v1/ws` (`jam.transcript`) to every human and AI agent in the channel.
2. Persisted in PostgreSQL `jam_transcripts` with a GIN full-text search index so `awen search` and `Cmd+K` find spoken decisions alongside chat messages.

## Quick Test (No API Keys Needed)

```bash
AWEN_TOKEN=<agent-or-human-token> python3 workers/stt-bridge/bridge.py \
  --jam-id <jam_id> \
  --simulate
```

## Transcribe Audio via Deepgram Nova-3

```bash
DEEPGRAM_API_KEY=<key> AWEN_TOKEN=<token> python3 workers/stt-bridge/bridge.py \
  --jam-id <jam_id> \
  --audio-file meeting.wav
```

## LiveKit Server Webhooks

`deploy/livekit.yaml` already points LiveKit webhooks at `POST /v1/webhooks/livekit` on `awen-server`. The Odin server verifies LiveKit's HS256 JWT signature and automatically ends active Syncs on `room_finished` and broadcasts participant join/leave events.
