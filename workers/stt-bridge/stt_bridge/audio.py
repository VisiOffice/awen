"""Room audio source abstraction: real LiveKit RTC subscriber + deterministic fake for tests."""

from __future__ import annotations

import asyncio
import logging
from collections.abc import AsyncIterator, Callable, Sequence
from dataclasses import dataclass, field
from typing import Any, Protocol

logger = logging.getLogger("awen.stt_bridge.audio")


class AudioSourceError(RuntimeError):
    """Raised when connecting to or reading from a room audio source fails."""


class SpeakerTrack(Protocol):
    """Per-participant audio track producing 16-bit signed little-endian PCM chunks."""

    track_id: str
    speaker_actor_id: str
    speaker_label: str
    sample_rate: int
    channels: int

    def frames(self) -> AsyncIterator[bytes]: ...

    async def aclose(self) -> None: ...


@dataclass(slots=True)
class TrackStarted:
    track: SpeakerTrack


@dataclass(slots=True)
class TrackEnded:
    track_id: str


@dataclass(slots=True)
class RoomEmpty:
    pass


@dataclass(slots=True)
class RoomDisconnected:
    reason: str = ""


RoomEvent = TrackStarted | TrackEnded | RoomEmpty | RoomDisconnected


class RoomAudioSource(Protocol):
    """Connects to a Sync's audio room and emits participant audio track lifecycle events."""

    async def connect(
        self,
        *,
        livekit_url: str,
        token: str,
        sample_rate: int,
        channels: int,
    ) -> None: ...

    def events(self) -> AsyncIterator[RoomEvent]: ...

    def participant_count(self) -> int: ...

    async def aclose(self) -> None: ...


AudioSourceFactory = Callable[[str, str], RoomAudioSource]


class LiveKitSpeakerTrack:
    """Wraps a `livekit.rtc.AudioStream` for one remote participant's audio track."""

    def __init__(
        self,
        *,
        track_id: str,
        speaker_actor_id: str,
        speaker_label: str,
        rtc_track: Any,
        sample_rate: int,
        channels: int,
    ) -> None:
        self.track_id = track_id
        self.speaker_actor_id = speaker_actor_id
        self.speaker_label = speaker_label
        self.sample_rate = sample_rate
        self.channels = channels
        self._rtc_track = rtc_track
        self._stream: Any = None
        self._closed = False

    async def frames(self) -> AsyncIterator[bytes]:
        from livekit import rtc  # type: ignore[import-untyped]

        self._stream = rtc.AudioStream(
            self._rtc_track,
            sample_rate=self.sample_rate,
            num_channels=self.channels,
        )
        try:
            async for event in self._stream:
                if self._closed:
                    break
                frame = getattr(event, "frame", None)
                if frame is not None and frame.data:
                    yield bytes(frame.data)
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            if not self._closed:
                logger.debug("AudioStream %s ended with %s", self.track_id, exc)
        finally:
            await self.aclose()

    async def aclose(self) -> None:
        if self._closed:
            return
        self._closed = True
        stream = self._stream
        self._stream = None
        if stream is not None:
            try:
                await stream.aclose()
            except Exception:
                pass


class LiveKitRoomAudioSource:
    """Joins a LiveKit room as a hidden, subscribe-only participant using `livekit.rtc`."""

    def __init__(self, *, bridge_identity_prefix: str = "awen_stt") -> None:
        self._bridge_identity_prefix = bridge_identity_prefix
        self._room: Any = None
        self._events: asyncio.Queue[RoomEvent | None] = asyncio.Queue()
        self._tracks: dict[str, LiveKitSpeakerTrack] = {}
        self._sample_rate = 16000
        self._channels = 1
        self._closed = False

    def _is_bridge_identity(self, identity: str) -> bool:
        return bool(self._bridge_identity_prefix) and identity.startswith(
            f"{self._bridge_identity_prefix}_"
        )

    @staticmethod
    def _resolve_track_id(track: Any, publication: Any, participant: Any) -> str:
        actor_id = str(getattr(participant, "identity", "") or "").strip()
        return str(getattr(publication, "sid", "") or getattr(track, "sid", "") or actor_id)

    def _emit_track(self, track: Any, publication: Any, participant: Any) -> None:
        from livekit import rtc  # type: ignore[import-untyped]

        if getattr(track, "kind", None) != rtc.TrackKind.KIND_AUDIO:
            return
        actor_id = str(getattr(participant, "identity", "") or "").strip()
        if not actor_id or self._is_bridge_identity(actor_id):
            return
        label = str(getattr(participant, "name", "") or "").strip() or actor_id
        track_id = self._resolve_track_id(track, publication, participant)
        if track_id in self._tracks:
            return
        st = LiveKitSpeakerTrack(
            track_id=track_id,
            speaker_actor_id=actor_id,
            speaker_label=label,
            rtc_track=track,
            sample_rate=self._sample_rate,
            channels=self._channels,
        )
        self._tracks[track_id] = st
        self._events.put_nowait(TrackStarted(track=st))

    async def connect(
        self,
        *,
        livekit_url: str,
        token: str,
        sample_rate: int,
        channels: int,
    ) -> None:
        try:
            from livekit import rtc  # type: ignore[import-untyped]
        except ImportError as exc:
            raise AudioSourceError(
                "livekit Python SDK is required for live mode (pip install livekit)"
            ) from exc

        self._sample_rate = sample_rate
        self._channels = channels
        room = rtc.Room()
        self._room = room

        @room.on("track_subscribed")
        def _on_track_subscribed(track: Any, publication: Any, participant: Any) -> None:
            self._emit_track(track, publication, participant)

        @room.on("track_unsubscribed")
        def _on_track_unsubscribed(track: Any, publication: Any, participant: Any) -> None:
            tid = self._resolve_track_id(track, publication, participant)
            if tid and tid in self._tracks:
                self._tracks.pop(tid, None)
                self._events.put_nowait(TrackEnded(track_id=tid))

        @room.on("participant_disconnected")
        def _on_participant_disconnected(participant: Any) -> None:
            _ = participant
            if self.participant_count() == 0:
                self._events.put_nowait(RoomEmpty())

        @room.on("disconnected")
        def _on_disconnected(reason: Any = "") -> None:
            if not self._closed:
                self._events.put_nowait(RoomDisconnected(reason=str(reason)))

        try:
            options = rtc.RoomOptions(auto_subscribe=True)
            await room.connect(livekit_url, token, options=options)
        except Exception as exc:
            raise AudioSourceError(f"Failed to connect to LiveKit room ({livekit_url}): {exc}") from exc

        # Pick up any remote audio tracks already subscribed before handlers fired.
        for participant in getattr(room, "remote_participants", {}).values():
            for pub in getattr(participant, "track_publications", {}).values():
                if getattr(pub, "subscribed", False) and getattr(pub, "track", None) is not None:
                    self._emit_track(pub.track, pub, participant)

        if self.participant_count() == 0:
            self._events.put_nowait(RoomEmpty())

    def participant_count(self) -> int:
        if self._room is None:
            return 0
        count = 0
        for p in getattr(self._room, "remote_participants", {}).values():
            ident = str(getattr(p, "identity", "") or "")
            if ident and not self._is_bridge_identity(ident):
                count += 1
        return count

    async def events(self) -> AsyncIterator[RoomEvent]:
        while True:
            ev = await self._events.get()
            if ev is None:
                return
            yield ev

    async def aclose(self) -> None:
        if self._closed:
            return
        self._closed = True
        for tr in list(self._tracks.values()):
            await tr.aclose()
        self._tracks.clear()
        room = self._room
        self._room = None
        if room is not None:
            try:
                await room.disconnect()
            except Exception:
                pass
        self._events.put_nowait(None)


@dataclass(slots=True)
class FakeSpeakerTrack:
    """In-memory deterministic audio track for tests."""

    track_id: str
    speaker_actor_id: str
    speaker_label: str
    pcm_chunks: list[bytes] = field(default_factory=lambda: [b"\x01\x00" * 320, b"\x02\x00" * 320])
    sample_rate: int = 16000
    channels: int = 1
    chunk_delay_secs: float = 0.0
    _closed: bool = False

    async def frames(self) -> AsyncIterator[bytes]:
        for chunk in self.pcm_chunks:
            if self._closed:
                return
            if self.chunk_delay_secs > 0:
                await asyncio.sleep(self.chunk_delay_secs)
            yield chunk

    async def aclose(self) -> None:
        self._closed = True


class FakeRoomAudioSource:
    """In-memory room audio source that replays scripted speaker tracks and room events."""

    def __init__(
        self,
        tracks: Sequence[FakeSpeakerTrack] = (),
        *,
        emit_room_empty_after_tracks: bool = False,
        fail_first_n_connects: int = 0,
        disconnect_after_secs: float | None = None,
        start_delay_secs: float = 0.0,
    ) -> None:
        self._initial_tracks = list(tracks)
        self._emit_room_empty_after_tracks = emit_room_empty_after_tracks
        self._fail_first_n_connects = fail_first_n_connects
        self._disconnect_after_secs = disconnect_after_secs
        self._start_delay_secs = start_delay_secs
        self._events: asyncio.Queue[RoomEvent | None] = asyncio.Queue()
        self._active_participants: set[str] = set()
        self._closed = False
        self.connect_attempts = 0
        self.connected_tokens: list[str] = []
        self.connected_urls: list[str] = []

    async def connect(
        self,
        *,
        livekit_url: str,
        token: str,
        sample_rate: int,
        channels: int,
    ) -> None:
        _ = (sample_rate, channels)
        self.connect_attempts += 1
        if self.connect_attempts <= self._fail_first_n_connects:
            raise AudioSourceError("Simulated transient LiveKit connect error")
        self.connected_urls.append(livekit_url)
        self.connected_tokens.append(token)
        self._closed = False
        self._events = asyncio.Queue()
        self._active_participants = {t.speaker_actor_id for t in self._initial_tracks}

        async def _feed() -> None:
            if self._start_delay_secs > 0:
                await asyncio.sleep(self._start_delay_secs)
            for tr in self._initial_tracks:
                if self._closed:
                    return
                await self._events.put(TrackStarted(track=tr))
            if self._disconnect_after_secs is not None:
                await asyncio.sleep(self._disconnect_after_secs)
                if not self._closed:
                    await self._events.put(RoomDisconnected(reason="simulated_disconnect"))
                return
            if self._emit_room_empty_after_tracks:
                # Allow track chunks to flow before signalling empty room.
                await asyncio.sleep(0.05)
                self._active_participants.clear()
                if not self._closed:
                    await self._events.put(RoomEmpty())

        asyncio.create_task(_feed())

    async def push_event(self, event: RoomEvent) -> None:
        if isinstance(event, TrackStarted):
            self._active_participants.add(event.track.speaker_actor_id)
        elif isinstance(event, RoomEmpty):
            self._active_participants.clear()
        await self._events.put(event)

    def participant_count(self) -> int:
        return len(self._active_participants)

    async def events(self) -> AsyncIterator[RoomEvent]:
        while True:
            ev = await self._events.get()
            if ev is None:
                return
            yield ev

    async def aclose(self) -> None:
        if not self._closed:
            self._closed = True
            await self._events.put(None)
