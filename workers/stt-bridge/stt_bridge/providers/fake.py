"""Deterministic fake streaming STT provider for offline unit and integration tests."""

from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator, Sequence

from . import STTProviderError, TranscriptChunk

DEFAULT_SCRIPT: tuple[TranscriptChunk, ...] = (
    TranscriptChunk(text="Testing live transcription", is_final=False, start_ms=0, end_ms=450),
    TranscriptChunk(
        text="Testing live transcription for this Sync.",
        is_final=True,
        start_ms=0,
        end_ms=1200,
        speech_final=True,
    ),
)


class FakeSTTStream:
    """Emits scripted `TranscriptChunk` items as audio frames arrive."""

    def __init__(
        self,
        chunks: Sequence[TranscriptChunk],
        *,
        fail_on_start: bool = False,
        fail_after_frames: int | None = None,
        emit_delay_secs: float = 0.0,
    ) -> None:
        self._script = list(chunks)
        self._fail_on_start = fail_on_start
        self._fail_after_frames = fail_after_frames
        self._emit_delay_secs = emit_delay_secs
        self._queue: asyncio.Queue[TranscriptChunk | Exception | None] = asyncio.Queue()
        self._cursor = 0
        self._frames_received = 0
        self.total_bytes_received = 0
        self._closed = False
        self._finished = False

    async def start(self) -> None:
        if self._fail_on_start:
            raise STTProviderError("Simulated transient STT start failure")

    async def send_audio(self, pcm_bytes: bytes) -> None:
        if self._closed or not pcm_bytes:
            return
        self._frames_received += 1
        self.total_bytes_received += len(pcm_bytes)
        if self._fail_after_frames is not None and self._frames_received >= self._fail_after_frames:
            err = STTProviderError("Simulated transient STT stream drop")
            await self._queue.put(err)
            raise err
        if self._cursor < len(self._script):
            chunk = self._script[self._cursor]
            self._cursor += 1
            if self._emit_delay_secs > 0:
                await asyncio.sleep(self._emit_delay_secs)
            await self._queue.put(chunk)

    async def finish(self) -> None:
        if self._finished or self._closed:
            return
        self._finished = True
        while self._cursor < len(self._script):
            chunk = self._script[self._cursor]
            self._cursor += 1
            await self._queue.put(chunk)
        await self._queue.put(None)

    async def results(self) -> AsyncIterator[TranscriptChunk]:
        while True:
            item = await self._queue.get()
            if item is None:
                return
            if isinstance(item, Exception):
                raise item
            yield item

    async def aclose(self) -> None:
        if not self._closed:
            self._closed = True
            await self._queue.put(None)


class FakeSTTProvider:
    """Scriptable zero-cost streaming STT provider keyed by `speaker_actor_id`."""

    name = "fake"

    def __init__(
        self,
        scripts_by_speaker: dict[str, Sequence[TranscriptChunk]] | None = None,
        *,
        default_script: Sequence[TranscriptChunk] = DEFAULT_SCRIPT,
        fail_first_n_starts: int = 0,
        emit_delay_secs: float = 0.0,
    ) -> None:
        self.scripts_by_speaker = dict(scripts_by_speaker or {})
        self.default_script = list(default_script)
        self._fail_first_n_starts = fail_first_n_starts
        self._emit_delay_secs = emit_delay_secs
        self.open_count = 0
        self.opened_speakers: list[str] = []
        self.streams: list[FakeSTTStream] = []

    def open_stream(
        self,
        *,
        sample_rate: int,
        channels: int,
        speaker_actor_id: str,
        speaker_label: str,
    ) -> FakeSTTStream:
        _ = (sample_rate, channels, speaker_label)
        self.open_count += 1
        self.opened_speakers.append(speaker_actor_id)
        should_fail = self.open_count <= self._fail_first_n_starts
        script = self.scripts_by_speaker.get(speaker_actor_id, self.default_script)
        stream = FakeSTTStream(
            script,
            fail_on_start=should_fail,
            emit_delay_secs=self._emit_delay_secs,
        )
        self.streams.append(stream)
        return stream
