"""Pluggable streaming speech-to-text (STT) provider interfaces and factory."""

from __future__ import annotations

from collections.abc import AsyncIterator
from dataclasses import dataclass
from typing import Protocol

from ..config import BridgeConfig


class STTProviderError(RuntimeError):
    """Raised when an STT provider fails to connect or stream."""


@dataclass(slots=True)
class TranscriptChunk:
    text: str
    is_final: bool
    start_ms: int
    end_ms: int
    speech_final: bool = False


class STTStream(Protocol):
    """Per-speaker bidirectional streaming STT session."""

    async def start(self) -> None: ...

    async def send_audio(self, pcm_bytes: bytes) -> None: ...

    async def finish(self) -> None: ...

    def results(self) -> AsyncIterator[TranscriptChunk]: ...

    async def aclose(self) -> None: ...


class StreamingSTTProvider(Protocol):
    """Factory for opening per-speaker streaming STT sessions."""

    name: str

    def open_stream(
        self,
        *,
        sample_rate: int,
        channels: int,
        speaker_actor_id: str,
        speaker_label: str,
    ) -> STTStream: ...


def create_provider(config: BridgeConfig) -> StreamingSTTProvider:
    name = (config.stt_provider or "deepgram").strip().lower()
    if name == "deepgram":
        from .deepgram import DeepgramStreamingProvider

        return DeepgramStreamingProvider(
            api_key=config.deepgram_api_key,
            model=config.deepgram_model,
            language=config.deepgram_language,
            interim_results=config.emit_interim,
            endpointing_ms=config.deepgram_endpointing_ms,
            utterance_end_ms=config.deepgram_utterance_end_ms,
            keepalive_interval_secs=config.deepgram_keepalive_secs,
            ws_url=config.deepgram_ws_url,
        )
    if name == "fake":
        from .fake import FakeSTTProvider

        return FakeSTTProvider()
    if name in ("faster-whisper", "faster_whisper", "whisper"):
        from .faster_whisper import FasterWhisperProvider

        return FasterWhisperProvider(
            model_size=config.whisper_model,
            device=config.whisper_device,
            chunk_secs=config.whisper_chunk_secs,
        )
    raise STTProviderError(
        f"Unknown STT provider {config.stt_provider!r}; expected 'deepgram', 'fake', or 'faster-whisper'"
    )


__all__ = [
    "STTProviderError",
    "STTStream",
    "StreamingSTTProvider",
    "TranscriptChunk",
    "create_provider",
]
