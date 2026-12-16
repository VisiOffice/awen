"""Configuration for the Awen live STT transcription bridge."""

from __future__ import annotations

import os
from dataclasses import dataclass, field


def _env_float(name: str, default: float) -> float:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        return float(raw)
    except ValueError:
        return default


def _env_int(name: str, default: int) -> int:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        return int(raw)
    except ValueError:
        return default


def _env_bool(name: str, default: bool) -> bool:
    raw = os.environ.get(name, "").strip().lower()
    if not raw:
        return default
    return raw in ("1", "true", "yes", "on")


@dataclass(slots=True)
class BridgeConfig:
    awen_url: str = "http://127.0.0.1:8080"
    runtime_secret: str = field(default="", repr=False)
    workspace_id: str = ""
    stt_provider: str = "deepgram"  # "deepgram" | "fake" | "faster-whisper"
    deepgram_api_key: str = field(default="", repr=False)
    deepgram_model: str = "nova-3"
    deepgram_language: str = "en"
    deepgram_endpointing_ms: int = 300
    deepgram_utterance_end_ms: int = 1000
    deepgram_keepalive_secs: float = 8.0
    deepgram_ws_url: str = "wss://api.deepgram.com/v1/listen"
    emit_interim: bool = True
    sample_rate: int = 16000
    channels: int = 1
    poll_interval_secs: float = 1.5
    max_concurrent_syncs: int = 16
    max_audio_queue_frames: int = 200
    max_completed_sessions: int = 200
    max_posted_segments: int = 200
    empty_room_grace_secs: float = 15.0
    empty_room_cooldown_secs: float = 30.0
    stream_drain_timeout_secs: float = 5.0
    teardown_timeout_secs: float = 10.0
    initial_backoff_secs: float = 0.5
    max_backoff_secs: float = 30.0
    whisper_model: str = "base.en"
    whisper_device: str = "cpu"
    whisper_chunk_secs: float = 3.0
    livekit_url_override: str = ""
    bridge_identity_prefix: str = "awen_stt"

    @classmethod
    def from_env(cls) -> BridgeConfig:
        return cls(
            awen_url=os.environ.get("AWEN_URL", "http://127.0.0.1:8080").rstrip("/"),
            runtime_secret=os.environ.get("AWEN_RUNTIME_SECRET", "").strip(),
            workspace_id=os.environ.get("AWEN_WORKSPACE_ID", "").strip(),
            stt_provider=os.environ.get("STT_PROVIDER", "deepgram").strip().lower(),
            deepgram_api_key=os.environ.get("DEEPGRAM_API_KEY", "").strip(),
            deepgram_model=os.environ.get("DEEPGRAM_MODEL", "nova-3").strip(),
            deepgram_language=os.environ.get("DEEPGRAM_LANGUAGE", "en").strip(),
            deepgram_endpointing_ms=_env_int("DEEPGRAM_ENDPOINTING_MS", 300),
            deepgram_utterance_end_ms=_env_int("DEEPGRAM_UTTERANCE_END_MS", 1000),
            deepgram_keepalive_secs=_env_float("DEEPGRAM_KEEPALIVE_SECS", 8.0),
            deepgram_ws_url=os.environ.get(
                "DEEPGRAM_WS_URL", "wss://api.deepgram.com/v1/listen"
            ).strip(),
            emit_interim=_env_bool("STT_EMIT_INTERIM", True),
            sample_rate=_env_int("STT_SAMPLE_RATE", 16000),
            channels=_env_int("STT_CHANNELS", 1),
            poll_interval_secs=_env_float("AWEN_POLL_INTERVAL_SECS", 1.5),
            max_concurrent_syncs=max(1, _env_int("STT_MAX_CONCURRENT_SYNCS", 16)),
            max_audio_queue_frames=max(10, _env_int("STT_MAX_AUDIO_QUEUE_FRAMES", 200)),
            max_completed_sessions=max(1, _env_int("STT_MAX_COMPLETED_SESSIONS", 200)),
            max_posted_segments=max(1, _env_int("STT_MAX_POSTED_SEGMENTS", 200)),
            empty_room_grace_secs=_env_float("STT_EMPTY_ROOM_GRACE_SECS", 15.0),
            empty_room_cooldown_secs=_env_float("STT_EMPTY_ROOM_COOLDOWN_SECS", 30.0),
            stream_drain_timeout_secs=_env_float("STT_STREAM_DRAIN_TIMEOUT_SECS", 5.0),
            teardown_timeout_secs=_env_float("STT_TEARDOWN_TIMEOUT_SECS", 10.0),
            initial_backoff_secs=_env_float("STT_INITIAL_BACKOFF_SECS", 0.5),
            max_backoff_secs=_env_float("STT_MAX_BACKOFF_SECS", 30.0),
            whisper_model=os.environ.get("WHISPER_MODEL", "base.en").strip(),
            whisper_device=os.environ.get("WHISPER_DEVICE", "cpu").strip(),
            whisper_chunk_secs=_env_float("WHISPER_CHUNK_SECS", 3.0),
            livekit_url_override=os.environ.get("LIVEKIT_URL", "").strip(),
            bridge_identity_prefix=os.environ.get("STT_IDENTITY_PREFIX", "awen_stt").strip(),
        )
