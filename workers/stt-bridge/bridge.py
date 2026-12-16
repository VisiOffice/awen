#!/usr/bin/env python3
"""
Awen LiveKit STT Transcription Bridge

Streams live spoken transcripts from LiveKit Sync rooms into Awen (`POST /v1/jams/:id/transcripts`)
so humans and AI agents share live call context over WebSocket and PostgreSQL full-text search.

Modes:
  1. --live      : Watch active Syncs via AWEN_RUNTIME_SECRET, join LiveKit rooms as a hidden
                   subscribe-only listener, stream per-participant audio to a pluggable STT
                   provider (Deepgram Nova-3 / faster-whisper / fake), emit interim+final
                   transcripts, and toggle each Sync's `transcribing` flag.
  2. --simulate  : Posts realistic timed transcript segments to a specific Sync (zero API keys).
  3. --audio-file: Transcribes a local WAV/MP3/OGG file via Deepgram (DEEPGRAM_API_KEY) and posts
                   segments into a specific Sync.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import logging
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


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Awen LiveKit STT Transcription Bridge")
    parser.add_argument("--awen-url", default=os.environ.get("AWEN_URL", "http://127.0.0.1:8080"))
    parser.add_argument("--awen-token", default=os.environ.get("AWEN_TOKEN", ""))
    parser.add_argument("--runtime-secret", default=os.environ.get("AWEN_RUNTIME_SECRET", ""))
    parser.add_argument("--workspace-id", default=os.environ.get("AWEN_WORKSPACE_ID", ""))
    parser.add_argument("--jam-id", default="", help="Target Awen Sync ID (jam_...) for --simulate / --audio-file")
    parser.add_argument("--speaker", default="Speaker", help="Default speaker label")
    parser.add_argument("--speaker-actor-id", default="", help="Optional speaker actor ID")
    parser.add_argument("--simulate", action="store_true", help="Emit sample live transcript lines")
    parser.add_argument("--audio-file", default="", help="Transcribe an audio file via Deepgram")
    parser.add_argument("--live", action="store_true", help="Run live Sync discovery + LiveKit STT worker")
    parser.add_argument(
        "--provider",
        default=os.environ.get("STT_PROVIDER", "deepgram"),
        choices=["deepgram", "fake", "faster-whisper"],
        help="Streaming STT provider for --live mode",
    )
    parser.add_argument("--poll-interval", type=float, default=float(os.environ.get("AWEN_POLL_INTERVAL_SECS", "1.5")))
    parser.add_argument("--max-concurrent-syncs", type=int, default=int(os.environ.get("STT_MAX_CONCURRENT_SYNCS", "16")))
    parser.add_argument("--no-interim", action="store_true", help="Disable ephemeral interim segments in --live mode")
    parser.add_argument("--log-level", default="INFO")
    args = parser.parse_args(argv)

    if args.live:
        from stt_bridge.config import BridgeConfig
        from stt_bridge.worker import run_live_worker

        logging.basicConfig(
            level=getattr(logging, str(args.log_level).upper(), logging.INFO),
            format="%(asctime)s %(levelname)s %(name)s: %(message)s",
        )
        cfg = BridgeConfig.from_env()
        cfg.awen_url = args.awen_url.rstrip("/")
        cfg.runtime_secret = args.runtime_secret
        cfg.workspace_id = args.workspace_id
        cfg.stt_provider = args.provider
        cfg.poll_interval_secs = args.poll_interval
        cfg.max_concurrent_syncs = max(1, args.max_concurrent_syncs)
        if args.no_interim:
            cfg.emit_interim = False
        return asyncio.run(run_live_worker(cfg))

    if not args.jam_id:
        print("Error: --jam-id is required for --simulate and --audio-file (or use --live)", file=sys.stderr)
        return 1

    token = args.awen_token or args.runtime_secret
    if not token:
        print("Error: --awen-token / AWEN_TOKEN (or --runtime-secret / AWEN_RUNTIME_SECRET) is required", file=sys.stderr)
        return 1

    if args.simulate:
        lines = [
            ("Ryan", "Alright, let's check our Dagda desktop roadmap for this week.", 1000, 4200),
            ("Scout Agent", "I scanned the open issues — #339 text measurement unblocks #338 and #340.", 4800, 8900),
            ("Ryan", "Perfect, let's merge #339 first and test color emoji rendering right after.", 9400, 13200),
        ]
        for speaker, text, start_ms, end_ms in lines:
            res = post_segment(
                args.awen_url,
                token,
                args.jam_id,
                speaker,
                text,
                start_ms,
                end_ms,
                speaker_actor_id=args.speaker_actor_id,
            )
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
                token,
                args.jam_id,
                seg["speaker"],
                seg["text"],
                seg["start_ms"],
                seg["end_ms"],
                speaker_actor_id=args.speaker_actor_id,
            )
            print(json.dumps({"posted": res["id"], "speaker": seg["speaker"], "text": seg["text"]}))
        return 0

    print("Specify --live, --simulate, or --audio-file <path>", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
