"""Per-Sync live transcription session: LiveKit subscriber -> per-speaker STT -> Awen REST."""

from __future__ import annotations

import asyncio
from collections import deque
import logging
from typing import Any

from .audio import (
    AudioSourceError,
    AudioSourceFactory,
    LiveKitRoomAudioSource,
    RoomAudioSource,
    RoomDisconnected,
    RoomEmpty,
    SpeakerTrack,
    TrackEnded,
    TrackStarted,
)
from .awen_client import AwenAPIError, AwenRuntimeClient, SyncInfo
from .config import BridgeConfig
from .providers import STTProviderError, StreamingSTTProvider

logger = logging.getLogger("awen.stt_bridge.session")


class SyncTranscriptionSession:
    """Manages audio subscription, per-speaker STT streaming, and transcribing flag for one Sync."""

    def __init__(
        self,
        sync: SyncInfo,
        *,
        config: BridgeConfig,
        client: AwenRuntimeClient,
        provider: StreamingSTTProvider,
        audio_source_factory: AudioSourceFactory | None = None,
    ) -> None:
        self.sync = sync
        self.config = config
        self.client = client
        self.provider = provider
        self._audio_source_factory = audio_source_factory or (
            lambda _jam_id, _room: LiveKitRoomAudioSource(
                bridge_identity_prefix=config.bridge_identity_prefix
            )
        )
        self._stop_event = asyncio.Event()
        self._track_tasks: dict[str, asyncio.Task[None]] = {}
        self._empty_timer_task: asyncio.Task[None] | None = None
        self._transcribing_active = False
        self._connected = False
        self.ended_due_to_empty_room = False
        self.posted_segments: deque[dict[str, Any]] = deque(
            maxlen=max(1, config.max_posted_segments)
        )

    @property
    def is_connected(self) -> bool:
        return self._connected and not self._stop_event.is_set()

    def request_stop(self) -> None:
        self._stop_event.set()

    async def ensure_transcribing_asserted(self) -> None:
        """Re-asserts `transcribing: true` on awen-server (e.g., after server restart)."""
        if not self.is_connected:
            return
        self._transcribing_active = False
        await self._set_transcribing_safe(True)

    async def run(self) -> None:
        """Runs the session with reconnect backoff until stopped, Sync ends, or room empties."""
        backoff = self.config.initial_backoff_secs
        source: RoomAudioSource | None = None

        try:
            while not self._stop_event.is_set():
                try:
                    token_info = await self.client.mint_subscriber_token(
                        self.sync.id,
                        workspace_id=self.sync.workspace_id,
                        identity=f"{self.config.bridge_identity_prefix}_{self.sync.id}",
                    )
                except AwenAPIError as exc:
                    if exc.status_code in (401, 403, 404, 409):
                        logger.info(
                            "Sync %s no longer eligible for transcription (HTTP %d: %s)",
                            self.sync.id,
                            exc.status_code,
                            exc.message,
                        )
                        return
                    logger.warning("Token mint failed for Sync %s: %s", self.sync.id, exc)
                    await self._sleep_or_stop(backoff)
                    backoff = min(backoff * 2.0, self.config.max_backoff_secs)
                    continue
                except Exception as exc:
                    logger.warning("Unexpected token mint error for Sync %s: %s", self.sync.id, exc)
                    await self._sleep_or_stop(backoff)
                    backoff = min(backoff * 2.0, self.config.max_backoff_secs)
                    continue

                livekit_url = self.config.livekit_url_override or token_info.livekit_url
                source = self._audio_source_factory(self.sync.id, self.sync.livekit_room)

                try:
                    await source.connect(
                        livekit_url=livekit_url,
                        token=token_info.token,
                        sample_rate=self.config.sample_rate,
                        channels=self.config.channels,
                    )
                    backoff = self.config.initial_backoff_secs
                except asyncio.CancelledError:
                    raise
                except (AudioSourceError, Exception) as exc:
                    logger.warning(
                        "Audio source connect failed for Sync %s (%s); retrying in %.2fs",
                        self.sync.id,
                        exc,
                        backoff,
                    )
                    await source.aclose()
                    source = None
                    await self._sleep_or_stop(backoff)
                    backoff = min(backoff * 2.0, self.config.max_backoff_secs)
                    continue

                self._connected = True
                await self._set_transcribing_safe(True)
                if source.participant_count() == 0:
                    self._arm_empty_timer(source)
                should_reconnect = await self._consume_room_events(source)
                self._connected = False
                await self._cancel_all_tracks()
                src_to_close = source
                source = None
                await src_to_close.aclose()

                if not should_reconnect or self._stop_event.is_set():
                    return

                await self._set_transcribing_safe(False)
                logger.info(
                    "Disconnected from Sync %s room; reconnecting in %.2fs",
                    self.sync.id,
                    backoff,
                )
                await self._sleep_or_stop(backoff)
                backoff = min(backoff * 2.0, self.config.max_backoff_secs)
        finally:
            self._connected = False
            self._cancel_empty_timer()
            await self._cancel_all_tracks()
            if source is not None:
                src_to_close = source
                source = None
                await src_to_close.aclose()
            await self._set_transcribing_safe(False)

    async def _consume_room_events(self, source: RoomAudioSource) -> bool:
        """Consumes room events. Returns True if caller should reconnect, False on clean exit."""
        stop_waiter = asyncio.create_task(self._stop_event.wait())
        event_iter = source.events().__aiter__()
        try:
            while not self._stop_event.is_set():
                next_ev_task = asyncio.create_task(event_iter.__anext__())
                done, _ = await asyncio.wait(
                    {next_ev_task, stop_waiter},
                    return_when=asyncio.FIRST_COMPLETED,
                )
                if stop_waiter in done:
                    next_ev_task.cancel()
                    await asyncio.gather(next_ev_task, return_exceptions=True)
                    return False

                try:
                    ev = next_ev_task.result()
                except StopAsyncIteration:
                    return False

                if isinstance(ev, TrackStarted):
                    self._cancel_empty_timer()
                    self._start_track_task(ev.track)
                elif isinstance(ev, TrackEnded):
                    await self._stop_track_task(ev.track_id)
                elif isinstance(ev, RoomEmpty):
                    self._arm_empty_timer(source)
                elif isinstance(ev, RoomDisconnected):
                    logger.info("Room disconnected for Sync %s: %s", self.sync.id, ev.reason)
                    return not self._stop_event.is_set()
        finally:
            stop_waiter.cancel()
            await asyncio.gather(stop_waiter, return_exceptions=True)
        return False

    def _start_track_task(self, track: SpeakerTrack) -> None:
        existing = self._track_tasks.get(track.track_id)
        if existing is not None and not existing.done():
            return
        task = asyncio.create_task(
            self._run_speaker_track(track),
            name=f"stt-{self.sync.id}-{track.speaker_actor_id}-{track.track_id}",
        )
        self._track_tasks[track.track_id] = task

    async def _stop_track_task(self, track_id: str) -> None:
        task = self._track_tasks.pop(track_id, None)
        if task is not None and not task.done():
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

    async def _cancel_all_tracks(self) -> None:
        tasks = list(self._track_tasks.values())
        self._track_tasks.clear()
        for t in tasks:
            if not t.done():
                t.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)

    def _arm_empty_timer(self, source: RoomAudioSource) -> None:
        self._cancel_empty_timer()

        async def _wait_and_stop() -> None:
            await asyncio.sleep(max(0.0, self.config.empty_room_grace_secs))
            if source.participant_count() == 0:
                logger.info(
                    "Sync %s room stayed empty for %.2fs; tearing down transcription session",
                    self.sync.id,
                    self.config.empty_room_grace_secs,
                )
                self.ended_due_to_empty_room = True
                self._stop_event.set()

        self._empty_timer_task = asyncio.create_task(_wait_and_stop())

    def _cancel_empty_timer(self) -> None:
        if self._empty_timer_task is not None and not self._empty_timer_task.done():
            self._empty_timer_task.cancel()
        self._empty_timer_task = None

    async def _run_speaker_track(self, track: SpeakerTrack) -> None:
        """Streams PCM frames from one participant track into a bounded queue and STT provider."""
        queue: asyncio.Queue[bytes | None] = asyncio.Queue(
            maxsize=self.config.max_audio_queue_frames
        )

        async def _pump_audio() -> None:
            try:
                async for pcm in track.frames():
                    if self._stop_event.is_set():
                        break
                    if queue.full():
                        try:
                            queue.get_nowait()
                        except asyncio.QueueEmpty:
                            pass
                    await queue.put(pcm)
            finally:
                # Guarantee EOF marker fits in bounded queue.
                while queue.full():
                    try:
                        queue.get_nowait()
                    except asyncio.QueueEmpty:
                        break
                await queue.put(None)

        pump_task = asyncio.create_task(_pump_audio())
        backoff = self.config.initial_backoff_secs

        try:
            track_done = False
            while not track_done and not self._stop_event.is_set():
                stream = self.provider.open_stream(
                    sample_rate=track.sample_rate,
                    channels=track.channels,
                    speaker_actor_id=track.speaker_actor_id,
                    speaker_label=track.speaker_label,
                )
                try:
                    await stream.start()
                    backoff = self.config.initial_backoff_secs
                except asyncio.CancelledError:
                    await stream.aclose()
                    raise
                except (STTProviderError, Exception) as exc:
                    logger.warning(
                        "STT stream start failed for Sync %s speaker %s (%s); retrying in %.2fs",
                        self.sync.id,
                        track.speaker_actor_id,
                        exc,
                        backoff,
                    )
                    await stream.aclose()
                    await self._sleep_or_stop(backoff)
                    backoff = min(backoff * 2.0, self.config.max_backoff_secs)
                    continue

                async def _send_loop() -> bool:
                    while True:
                        chunk = await queue.get()
                        if chunk is None:
                            await stream.finish()
                            return True
                        await stream.send_audio(chunk)

                async def _recv_loop() -> None:
                    async for seg in stream.results():
                        if not seg.text.strip():
                            continue
                        if not seg.is_final and not self.config.emit_interim:
                            continue
                        try:
                            res = await self.client.post_transcript(
                                self.sync.id,
                                speaker_actor_id=track.speaker_actor_id,
                                speaker_label=track.speaker_label,
                                text=seg.text,
                                start_ms=seg.start_ms,
                                end_ms=seg.end_ms,
                                is_final=seg.is_final,
                                workspace_id=self.sync.workspace_id,
                            )
                            self.posted_segments.append(res)
                        except AwenAPIError as exc:
                            if exc.status_code in (404, 409):
                                logger.info(
                                    "Sync %s ended or disappeared during transcript post (HTTP %d); stopping session",
                                    self.sync.id,
                                    exc.status_code,
                                )
                                self.request_stop()
                                return
                            logger.warning(
                                "Failed to post transcript for Sync %s speaker %s (HTTP %d): %s",
                                self.sync.id,
                                track.speaker_actor_id,
                                exc.status_code,
                                exc.message,
                            )
                        except Exception as exc:
                            logger.warning(
                                "Unexpected error posting transcript for Sync %s: %s",
                                self.sync.id,
                                exc,
                            )

                should_retry = False
                send_task = asyncio.create_task(_send_loop())
                recv_task = asyncio.create_task(_recv_loop())
                try:
                    done, pending = await asyncio.wait(
                        {send_task, recv_task},
                        return_when=asyncio.FIRST_COMPLETED,
                    )
                    if send_task in done:
                        if send_task.cancelled():
                            raise asyncio.CancelledError
                        send_exc = send_task.exception()
                        if send_exc is not None:
                            for p in pending:
                                p.cancel()
                            logger.warning(
                                "STT send loop interrupted for Sync %s speaker %s (%s); retrying in %.2fs",
                                self.sync.id,
                                track.speaker_actor_id,
                                send_exc,
                                backoff,
                            )
                            should_retry = True
                        else:
                            if recv_task in pending:
                                _, still_pending = await asyncio.wait(
                                    {recv_task},
                                    timeout=max(0.0, self.config.stream_drain_timeout_secs),
                                )
                                if still_pending:
                                    logger.warning(
                                        "Timed out after %.1fs draining STT results for Sync %s speaker %s",
                                        self.config.stream_drain_timeout_secs,
                                        self.sync.id,
                                        track.speaker_actor_id,
                                    )
                                    recv_task.cancel()
                            if recv_task.done() and not recv_task.cancelled():
                                recv_exc = recv_task.exception()
                                if recv_exc is not None:
                                    logger.warning(
                                        "STT receive error while draining Sync %s speaker %s: %s",
                                        self.sync.id,
                                        track.speaker_actor_id,
                                        recv_exc,
                                    )
                            track_done = bool(send_task.result())
                    else:
                        send_task.cancel()
                        if recv_task.cancelled():
                            raise asyncio.CancelledError
                        recv_exc = recv_task.exception()
                        if self._stop_event.is_set():
                            return
                        reason: Any = recv_exc if recv_exc is not None else "stream closed unexpectedly"
                        logger.warning(
                            "STT stream interrupted for Sync %s speaker %s (%s); retrying in %.2fs",
                            self.sync.id,
                            track.speaker_actor_id,
                            reason,
                            backoff,
                        )
                        should_retry = True
                finally:
                    for t in (send_task, recv_task):
                        if not t.done():
                            t.cancel()
                    await asyncio.gather(send_task, recv_task, return_exceptions=True)
                    await stream.aclose()

                if should_retry and not self._stop_event.is_set():
                    await self._sleep_or_stop(backoff)
                    backoff = min(backoff * 2.0, self.config.max_backoff_secs)
        finally:
            if not pump_task.done():
                pump_task.cancel()
            await asyncio.gather(pump_task, return_exceptions=True)
            await track.aclose()

    async def _set_transcribing_safe(self, flag: bool) -> None:
        if flag == self._transcribing_active:
            return
        try:
            await self.client.set_transcribing(
                self.sync.id,
                flag,
                workspace_id=self.sync.workspace_id,
            )
            self._transcribing_active = flag
        except AwenAPIError as exc:
            if not flag and exc.status_code in (404, 409):
                self._transcribing_active = False
                return
            logger.warning(
                "Failed to set transcribing=%s on Sync %s (HTTP %d): %s",
                flag,
                self.sync.id,
                exc.status_code,
                exc.message,
            )
        except Exception as exc:
            logger.warning(
                "Unexpected error setting transcribing=%s on Sync %s: %s",
                flag,
                self.sync.id,
                exc,
            )

    async def _sleep_or_stop(self, seconds: float) -> None:
        if seconds <= 0:
            return
        try:
            await asyncio.wait_for(self._stop_event.wait(), timeout=seconds)
        except asyncio.TimeoutError:
            pass
