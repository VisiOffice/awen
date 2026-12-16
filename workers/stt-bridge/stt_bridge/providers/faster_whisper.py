"""Optional local faster-whisper STT provider (buffered chunk transcription stub/adapter).

Install the optional extra to enable:
    pip install -e ".[whisper]"
"""

from __future__ import annotations

import asyncio
import importlib.util
import io
import sys
import threading
import wave
from collections.abc import AsyncIterator, Callable
from typing import Any

from . import STTProviderError, TranscriptChunk


class FasterWhisperStream:
    """Buffers 16-bit PCM frames into fixed windows and transcribes locally via faster-whisper."""

    def __init__(
        self,
        model: Any,
        *,
        sample_rate: int,
        channels: int,
        chunk_secs: float = 3.0,
        model_loader: Callable[[], Any] | None = None,
    ) -> None:
        self._model = model
        self._model_loader = model_loader
        self._sample_rate = sample_rate
        self._channels = channels
        self._window_bytes = max(
            sample_rate * channels * 2,
            int(sample_rate * channels * 2 * chunk_secs),
        )
        self._buf = bytearray()
        self._elapsed_ms = 0
        self._queue: asyncio.Queue[TranscriptChunk | None] = asyncio.Queue()
        self._closed = False
        self._finished = False

    async def start(self) -> None:
        if self._model is None and self._model_loader is not None:
            self._model = await asyncio.to_thread(self._model_loader)

    async def send_audio(self, pcm_bytes: bytes) -> None:
        if self._closed or not pcm_bytes:
            return
        self._buf.extend(pcm_bytes)
        if len(self._buf) >= self._window_bytes:
            await self._flush_buffer()

    async def finish(self) -> None:
        if self._finished or self._closed:
            return
        self._finished = True
        if self._buf:
            await self._flush_buffer()
        await self._queue.put(None)

    async def _flush_buffer(self) -> None:
        pcm = bytes(self._buf)
        self._buf.clear()
        bytes_per_ms = (self._sample_rate * self._channels * 2) / 1000.0
        dur_ms = int(len(pcm) / bytes_per_ms) if bytes_per_ms > 0 else 0
        start_ms = self._elapsed_ms
        self._elapsed_ms += dur_ms

        text = await asyncio.to_thread(self._transcribe_pcm, pcm)
        if text:
            await self._queue.put(
                TranscriptChunk(
                    text=text,
                    is_final=True,
                    start_ms=start_ms,
                    end_ms=start_ms + dur_ms,
                    speech_final=True,
                )
            )

    def _transcribe_pcm(self, pcm: bytes) -> str:
        wav_io = io.BytesIO()
        with wave.open(wav_io, "wb") as wf:
            wf.setnchannels(self._channels)
            wf.setsampwidth(2)
            wf.setframerate(self._sample_rate)
            wf.writeframes(pcm)
        wav_io.seek(0)
        segments, _ = self._model.transcribe(wav_io, vad_filter=True)
        return " ".join(s.text.strip() for s in segments if getattr(s, "text", "").strip()).strip()

    async def results(self) -> AsyncIterator[TranscriptChunk]:
        while True:
            item = await self._queue.get()
            if item is None:
                return
            yield item

    async def aclose(self) -> None:
        if not self._closed:
            self._closed = True
            await self._queue.put(None)


class FasterWhisperProvider:
    name = "faster-whisper"

    def __init__(
        self,
        *,
        model_size: str = "base.en",
        device: str = "cpu",
        chunk_secs: float = 3.0,
    ) -> None:
        self.model_size = model_size
        self.device = device
        self.chunk_secs = chunk_secs
        self._model: Any = None
        self._model_lock = threading.Lock()

    def _ensure_model(self) -> Any:
        if self._model is not None:
            return self._model
        with self._model_lock:
            if self._model is not None:
                return self._model
            try:
                from faster_whisper import WhisperModel  # type: ignore[import-not-found]
            except ImportError as exc:
                raise STTProviderError(
                    'faster-whisper is not installed. Install with: pip install -e ".[whisper]"'
                ) from exc
            self._model = WhisperModel(self.model_size, device=self.device)
            return self._model

    def open_stream(
        self,
        *,
        sample_rate: int,
        channels: int,
        speaker_actor_id: str,
        speaker_label: str,
    ) -> FasterWhisperStream:
        _ = (speaker_actor_id, speaker_label)
        if (
            self._model is None
            and "faster_whisper" not in sys.modules
            and importlib.util.find_spec("faster_whisper") is None
        ):
            raise STTProviderError(
                'faster-whisper is not installed. Install with: pip install -e ".[whisper]"'
            )
        return FasterWhisperStream(
            self._model,
            sample_rate=sample_rate,
            channels=channels,
            chunk_secs=self.chunk_secs,
            model_loader=self._ensure_model,
        )
