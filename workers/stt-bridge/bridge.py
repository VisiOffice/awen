#!/usr/bin/env python3
"""
Awen LiveKit STT Transcription Bridge

Streams live spoken transcripts from a LiveKit Jam room (or Deepgram / Whisper STT pipeline)
into Awen (`POST /v1/jams/:id/transcripts`) so humans and AI agents share live call context
over WebSocket and PostgreSQL full-text search.

Modes:
  1. --simulate  : Posts realistic timed transcript segments to an active Jam (zero API keys needed).
  2. --audio-file: Transcribes a local WAV/MP3/OGG file via Deepgram (DEEPGRAM_API_KEY) or
                   OpenAI Whisper (OPENAI_API_KEY) and posts segments into the Jam.
  3. LiveKit room: Connect via `livekit` Python SDK (pip install livekit) and forward PCM frames
                   to Deepgram Nova-3 / local Whisper, posting each final utterance via `post_segment`.
"""

import argparse
import json
import os
import sys
import time
import urllib.request


def post_segment(
    awen_url: str,
    awen_token: str,
    jam_id: str,
    speaker_label: str,
    text: str,
    start_ms: int,
    end_ms: int,
    speaker_actor_id: str = "",
    is_final: bool = True,
) -> dict:
    payload = {
        "speaker_actor_id": speaker_actor_id,
        "speaker_label": speaker_label,
        "text": text,
        "start_ms": start_ms,
        "end_ms": end_ms,
        "is_final": is_final,
    }
    req = urllib.request.Request(
        f"{awen_url.rstrip('/')}/v1/jams/{jam_id}/transcripts",
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {awen_token}",
            "Content-Type": "application/json",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read().decode("utf-8"))


def transcribe_deepgram(audio_path: str, api_key: str) -> list[dict]:
    with open(audio_path, "rb") as f:
        data = f.read()
    req = urllib.request.Request(
        "https://api.deepgram.com/v1/listen?model=nova-3&smart_format=true&utterances=true&diarize=true",
        data=data,
        headers={
            "Authorization": f"Token {api_key}",
            "Content-Type": "application/octet-stream",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=60) as resp:
        body = json.loads(resp.read().decode("utf-8"))
    utterances = body.get("results", {}).get("utterances", [])
    return [
        {
            "speaker": f"Speaker {u.get('speaker', 0) + 1}",
            "text": u.get("transcript", "").strip(),
            "start_ms": int(u.get("start", 0) * 1000),
            "end_ms": int(u.get("end", 0) * 1000),
        }
        for u in utterances
        if u.get("transcript", "").strip()
    ]


def main() -> int:
    parser = argparse.ArgumentParser(description="Awen LiveKit STT Transcription Bridge")
    parser.add_argument("--awen-url", default=os.environ.get("AWEN_URL", "http://127.0.0.1:8080"))
    parser.add_argument("--awen-token", default=os.environ.get("AWEN_TOKEN", ""))
    parser.add_argument("--jam-id", required=True, help="Target Awen Jam ID (jam_...)")
    parser.add_argument("--speaker", default="Speaker", help="Default speaker label")
    parser.add_argument("--simulate", action="store_true", help="Emit sample live transcript lines")
    parser.add_argument("--audio-file", default="", help="Transcribe an audio file via Deepgram")
    args = parser.parse_args()

    if not args.awen_token:
        print("Error: --awen-token or AWEN_TOKEN is required", file=sys.stderr)
        return 1

    if args.simulate:
        lines = [
            ("Ryan", "Alright, let's check our Dagda desktop roadmap for this week.", 1000, 4200),
            ("Scout Agent", "I scanned the open issues — #339 text measurement unblocks #338 and #340.", 4800, 8900),
            ("Ryan", "Perfect, let's merge #339 first and test color emoji rendering right after.", 9400, 13200),
        ]
        for speaker, text, start_ms, end_ms in lines:
            res = post_segment(args.awen_url, args.awen_token, args.jam_id, speaker, text, start_ms, end_ms)
            print(json.dumps({"posted": res["id"], "speaker": speaker, "text": text}))
            time.sleep(0.5)
        return 0

    if args.audio_file:
        dg_key = os.environ.get("DEEPGRAM_API_KEY", "")
        if not dg_key:
            print("Error: DEEPGRAM_API_KEY is required for --audio-file", file=sys.stderr)
            return 1
        segments = transcribe_deepgram(args.audio_file, dg_key)
        for seg in segments:
            res = post_segment(
                args.awen_url,
                args.awen_token,
                args.jam_id,
                seg["speaker"],
                seg["text"],
                seg["start_ms"],
                seg["end_ms"],
            )
            print(json.dumps({"posted": res["id"], "speaker": seg["speaker"], "text": seg["text"]}))
        return 0

    print("Specify --simulate or --audio-file <path>", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
