"""Deepgram live streaming WebSocket STT provider (Nova-3, interim results, endpointing)."""

from __future__ import annotations

import asyncio
import json
import logging
import time
from collections.abc import AsyncIterator
from typing import Any
from urllib.parse import urlencode

from . import STTProviderError, TranscriptChunk

logger = logging.getLogger("awen.stt_bridge.deepgram")


def build_deepgram_ws_url(
    *,
    base_url: str = "wss://api.deepgram.com/v1/listen",
    model: str = "nova-3",
    language: str = "en",
    sample_rate: int = 16000,
    channels: int = 1,
    interim_results: bool = True,
    smart_format: bool = True,
    endpointing_ms: int = 300,
    utterance_end_ms: int = 1000,
) -> str:
    params: dict[str, str] = {
        "model": model,
        "encoding": "linear16",
        "sample_rate": str(sample_rate),
        "channels": str(channels),
        "interim_results": "true" if interim_results else "false",
        "smart_format": "true" if smart_format else "false",
    }
    if language:
        params["language"] = language
    if endpointing_ms > 0:
        params["endpointing"] = str(endpointing_ms)
    if interim_results and utterance_end_ms > 0:
        params["utterance_end_ms"] = str(utterance_end_ms)
    sep = "&" if "?" in base_url else "?"
    return f"{base_url}{sep}{urlencode(params)}"


def parse_deepgram_message(raw: str | bytes) -> TranscriptChunk | None:
    """Parses a Deepgram streaming JSON frame into a `TranscriptChunk`, or `None` if non-transcript."""
    if isinstance(raw, bytes):
        raw = raw.decode("utf-8", errors="replace")
    try:
        data: dict[str, Any] = json.loads(raw)
    except json.JSONDecodeError:
        return None

    if data.get("type") != "Results":
        return None

    channel = data.get("channel") or {}
    alternatives = channel.get("alternatives") or []
    if not alternatives:
        return None
    alt = alternatives[0] or {}
    text = str(alt.get("transcript") or "").strip()
    if not text:
        return None

    start_sec = float(data.get("start") or 0.0)
    duration_sec = float(data.get("duration") or 0.0)
    start_ms = max(0, int(round(start_sec * 1000.0)))
    end_ms = max(start_ms, int(round((start_sec + duration_sec) * 1000.0)))
    is_final = bool(data.get("is_final", False))
    speech_final = bool(data.get("speech_final", False))
    return TranscriptChunk(
        text=text,
        is_final=is_final,
        start_ms=start_ms,
        end_ms=end_ms,
        speech_final=speech_final,
    )


class DeepgramSTTStream:
    """Bidirectional WebSocket stream to Deepgram `/v1/listen` for a single speaker track."""

    def __init__(
        self,
        *,
        api_key: str,
        url: str,
        speaker_actor_id: str,
        keepalive_interval_secs: float = 8.0,
        ws_connect: Any = None,
    ) -> None:
        self._api_key = api_key
        self._url = url
        self._speaker_actor_id = speaker_actor_id
        self._keepalive_interval_secs = keepalive_interval_secs
        self._ws_connect = ws_connect
        self._ws: Any = None
        self._closed = False
        self._finished = False
        self._last_activity_at = time.monotonic()
        self._send_lock = asyncio.Lock()
        self._keepalive_task: asyncio.Task[None] | None = None

    async def start(self) -> None:
        if not self._api_key:
            raise STTProviderError("DEEPGRAM_API_KEY is required for the deepgram STT provider")

        connect_fn = self._ws_connect
        if connect_fn is None:
            try:
                import websockets  # type: ignore[import-untyped]
            except ImportError as exc:
                raise STTProviderError(
                    "websockets package is required for Deepgram streaming (pip install websockets)"
                ) from exc
            connect_fn = websockets.connect

        headers = {"Authorization": f"Token {self._api_key}"}
        try:
            # websockets >= 14 uses `additional_headers`, older uses `extra_headers`.
            try:
                self._ws = await connect_fn(
                    self._url,
                    additional_headers=headers,
                    ping_interval=10,
                    ping_timeout=10,
                )
            except TypeError:
                self._ws = await connect_fn(
                    self._url,
                    extra_headers=headers,
                    ping_interval=10,
                    ping_timeout=10,
                )
        except Exception as exc:
            raise STTProviderError(f"Failed to connect to Deepgram streaming API: {exc}") from exc

        self._last_activity_at = time.monotonic()
        if self._keepalive_interval_secs > 0:
            self._keepalive_task = asyncio.create_task(
                self._keepalive_loop(),
                name=f"deepgram-keepalive-{self._speaker_actor_id}",
            )

    async def _keepalive_loop(self) -> None:
        interval = self._keepalive_interval_secs
        while not self._closed and not self._finished and self._ws is not None:
            elapsed = time.monotonic() - self._last_activity_at
            wait_for = max(0.001, interval - elapsed)
            await asyncio.sleep(wait_for)
            if self._closed or self._finished or self._ws is None:
                return
            if (time.monotonic() - self._last_activity_at) < interval * 0.95:
                continue
            try:
                async with self._send_lock:
                    if self._closed or self._finished or self._ws is None:
                        return
                    await self._ws.send(json.dumps({"type": "KeepAlive"}))
                    self._last_activity_at = time.monotonic()
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                logger.debug("Deepgram KeepAlive failed for %s: %s", self._speaker_actor_id, exc)
                return

    async def _stop_keepalive(self) -> None:
        task = self._keepalive_task
        self._keepalive_task = None
        if task is not None and not task.done():
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

    async def send_audio(self, pcm_bytes: bytes) -> None:
        if self._closed or self._ws is None or not pcm_bytes:
            return
        try:
            async with self._send_lock:
                if self._closed or self._ws is None:
                    return
                await self._ws.send(pcm_bytes)
                self._last_activity_at = time.monotonic()
        except Exception as exc:
            raise STTProviderError(f"Deepgram send_audio failed: {exc}") from exc

    async def finish(self) -> None:
        if self._finished or self._closed or self._ws is None:
            return
        self._finished = True
        await self._stop_keepalive()
        try:
            async with self._send_lock:
                if self._ws is not None:
                    await self._ws.send(json.dumps({"type": "CloseStream"}))
        except Exception:
            pass

    async def results(self) -> AsyncIterator[TranscriptChunk]:
        if self._ws is None:
            return
        try:
            async for raw in self._ws:
                chunk = parse_deepgram_message(raw)
                if chunk is not None:
                    yield chunk
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            if not self._closed and not self._finished:
                raise STTProviderError(f"Deepgram receive error: {exc}") from exc

    async def aclose(self) -> None:
        if self._closed:
            return
        self._closed = True
        await self._stop_keepalive()
        ws = self._ws
        self._ws = None
        if ws is not None:
            try:
                await ws.close()
            except Exception:
                pass


class DeepgramStreamingProvider:
    name = "deepgram"

    def __init__(
        self,
        *,
        api_key: str,
        model: str = "nova-3",
        language: str = "en",
        interim_results: bool = True,
        smart_format: bool = True,
        endpointing_ms: int = 300,
        utterance_end_ms: int = 1000,
        keepalive_interval_secs: float = 8.0,
        ws_url: str = "wss://api.deepgram.com/v1/listen",
        ws_connect: Any = None,
    ) -> None:
        self.api_key = api_key
        self.model = model
        self.language = language
        self.interim_results = interim_results
        self.smart_format = smart_format
        self.endpointing_ms = endpointing_ms
        self.utterance_end_ms = utterance_end_ms
        self.keepalive_interval_secs = keepalive_interval_secs
        self.ws_url = ws_url
        self._ws_connect = ws_connect

    def open_stream(
        self,
        *,
        sample_rate: int,
        channels: int,
        speaker_actor_id: str,
        speaker_label: str,
    ) -> DeepgramSTTStream:
        _ = speaker_label
        url = build_deepgram_ws_url(
            base_url=self.ws_url,
            model=self.model,
            language=self.language,
            sample_rate=sample_rate,
            channels=channels,
            interim_results=self.interim_results,
            smart_format=self.smart_format,
            endpointing_ms=self.endpointing_ms,
            utterance_end_ms=self.utterance_end_ms,
        )
        return DeepgramSTTStream(
            api_key=self.api_key,
            url=url,
            speaker_actor_id=speaker_actor_id,
            keepalive_interval_secs=self.keepalive_interval_secs,
            ws_connect=self._ws_connect,
        )
