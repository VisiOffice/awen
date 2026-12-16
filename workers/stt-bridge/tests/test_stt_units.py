"""Unit tests for the Awen STT bridge worker (zero real Deepgram or LiveKit network calls)."""

from __future__ import annotations

import asyncio
import json
from dataclasses import dataclass
from typing import Any
from urllib.parse import parse_qs, urlparse

import pytest

from stt_bridge.audio import (
    FakeRoomAudioSource,
    FakeSpeakerTrack,
    LiveKitRoomAudioSource,
    RoomEmpty,
    TrackStarted,
)
from stt_bridge.awen_client import AwenAPIError, SubscriberTokenInfo, SyncInfo
from stt_bridge.config import BridgeConfig
from stt_bridge.providers import STTProviderError, TranscriptChunk, create_provider
from stt_bridge.providers.deepgram import (
    DeepgramStreamingProvider,
    build_deepgram_ws_url,
    parse_deepgram_message,
)
from stt_bridge.providers.fake import FakeSTTProvider
from stt_bridge.providers.faster_whisper import FasterWhisperProvider, FasterWhisperStream
from stt_bridge.session import SyncTranscriptionSession
from stt_bridge.worker import STTBridgeWorker


class MockAwenClient:
    """In-memory mock of AwenRuntimeClient for pure unit tests."""

    def __init__(self, syncs: list[SyncInfo] | None = None) -> None:
        self.syncs: dict[str, SyncInfo] = {s.id: s for s in (syncs or [])}
        self.transcribing_calls: list[tuple[str, bool]] = []
        self.posted: list[dict[str, Any]] = []
        self.token_calls: list[str] = []

    async def list_active_syncs(self, workspace_id: str = "") -> list[SyncInfo]:
        return [
            s
            for s in self.syncs.values()
            if s.status == "active" and (not workspace_id or s.workspace_id == workspace_id)
        ]

    async def mint_subscriber_token(
        self,
        jam_id: str,
        *,
        workspace_id: str = "",
        identity: str = "",
        display_name: str = "Awen Transcription",
    ) -> SubscriberTokenInfo:
        _ = (workspace_id, display_name)
        self.token_calls.append(jam_id)
        s = self.syncs[jam_id]
        return SubscriberTokenInfo(
            jam=s,
            livekit_url="ws://127.0.0.1:7880",
            token=f"fake_lk_jwt_{jam_id}",
            identity=identity or f"awen_stt_{jam_id}",
        )

    async def set_transcribing(
        self,
        jam_id: str,
        transcribing: bool,
        *,
        workspace_id: str = "",
    ) -> SyncInfo:
        _ = workspace_id
        self.transcribing_calls.append((jam_id, transcribing))
        s = self.syncs[jam_id]
        s.transcribing = transcribing
        return s

    async def post_transcript(
        self,
        jam_id: str,
        *,
        speaker_actor_id: str,
        speaker_label: str,
        text: str,
        start_ms: int,
        end_ms: int,
        is_final: bool,
        workspace_id: str = "",
    ) -> dict[str, Any]:
        _ = workspace_id
        seg = {
            "id": f"tr_{len(self.posted) + 1}",
            "jam_id": jam_id,
            "speaker_actor_id": speaker_actor_id,
            "speaker_label": speaker_label,
            "text": text,
            "start_ms": start_ms,
            "end_ms": end_ms,
            "is_final": is_final,
        }
        self.posted.append(seg)
        return seg

    async def aclose(self) -> None:
        return


def _make_sync(jam_id: str = "jam_1", room: str = "awen_ch_1_jam_1") -> SyncInfo:
    return SyncInfo(
        id=jam_id,
        workspace_id="ws_1",
        channel_id="ch_1",
        livekit_room=room,
        title="Standup",
        status="active",
        started_by="act_alice",
        started_at=1700000000,
    )


def test_deepgram_ws_url_and_message_parser() -> None:
    url = build_deepgram_ws_url(
        model="nova-3",
        language="en",
        sample_rate=16000,
        channels=1,
        interim_results=True,
        endpointing_ms=300,
        utterance_end_ms=1000,
    )
    parsed = urlparse(url)
    qs = parse_qs(parsed.query)
    assert parsed.scheme == "wss"
    assert qs["model"] == ["nova-3"]
    assert qs["encoding"] == ["linear16"]
    assert qs["sample_rate"] == ["16000"]
    assert qs["channels"] == ["1"]
    assert qs["interim_results"] == ["true"]
    assert qs["smart_format"] == ["true"]
    assert qs["endpointing"] == ["300"]
    assert qs["utterance_end_ms"] == ["1000"]

    # Interim result
    interim_raw = json.dumps(
        {
            "type": "Results",
            "is_final": False,
            "speech_final": False,
            "start": 1.25,
            "duration": 0.4,
            "channel": {"alternatives": [{"transcript": "hello world"}]},
        }
    )
    interim = parse_deepgram_message(interim_raw)
    assert interim is not None
    assert interim.text == "hello world"
    assert interim.is_final is False
    assert interim.start_ms == 1250
    assert interim.end_ms == 1650

    # Final result
    final_raw = json.dumps(
        {
            "type": "Results",
            "is_final": True,
            "speech_final": True,
            "start": 1.25,
            "duration": 1.5,
            "channel": {"alternatives": [{"transcript": "Hello world, ship it."}]},
        }
    )
    final = parse_deepgram_message(final_raw)
    assert final is not None
    assert final.text == "Hello world, ship it."
    assert final.is_final is True
    assert final.speech_final is True
    assert final.start_ms == 1250
    assert final.end_ms == 2750

    # Non-transcript frames & empty transcripts return None.
    assert parse_deepgram_message(json.dumps({"type": "Metadata", "request_id": "abc"})) is None
    assert parse_deepgram_message(json.dumps({"type": "UtteranceEnd"})) is None
    assert (
        parse_deepgram_message(
            json.dumps({"type": "Results", "channel": {"alternatives": [{"transcript": "   "}]}})
        )
        is None
    )
    assert parse_deepgram_message("not-json") is None


async def test_deepgram_stream_with_mock_websocket() -> None:
    sent_messages: list[Any] = []
    connect_calls: list[tuple[str, dict[str, str]]] = []
    incoming = [
        json.dumps(
            {
                "type": "Results",
                "is_final": False,
                "start": 0.1,
                "duration": 0.3,
                "channel": {"alternatives": [{"transcript": "checking"}]},
            }
        ),
        json.dumps(
            {
                "type": "Results",
                "is_final": True,
                "speech_final": True,
                "start": 0.1,
                "duration": 0.9,
                "channel": {"alternatives": [{"transcript": "Checking metrics now."}]},
            }
        ),
    ]

    class FakeWS:
        def __init__(self) -> None:
            self.closed = False

        async def send(self, data: Any) -> None:
            sent_messages.append(data)

        async def close(self) -> None:
            self.closed = True

        def __aiter__(self):
            return self

        async def __anext__(self) -> str:
            if not incoming:
                raise StopAsyncIteration
            return incoming.pop(0)

    async def fake_connect(url: str, *, additional_headers: dict[str, str], **_kwargs: Any) -> FakeWS:
        connect_calls.append((url, additional_headers))
        return FakeWS()

    provider = DeepgramStreamingProvider(api_key="dg_test_key", ws_connect=fake_connect)
    stream = provider.open_stream(
        sample_rate=16000, channels=1, speaker_actor_id="act_1", speaker_label="Alice"
    )
    await stream.start()
    await stream.send_audio(b"\x00\x01" * 160)
    await stream.finish()

    chunks = [c async for c in stream.results()]
    await stream.aclose()

    assert len(connect_calls) == 1
    assert connect_calls[0][1]["Authorization"] == "Token dg_test_key"
    assert sent_messages[0] == b"\x00\x01" * 160
    assert json.loads(sent_messages[1]) == {"type": "CloseStream"}
    assert len(chunks) == 2
    assert chunks[0].is_final is False and chunks[0].text == "checking"
    assert chunks[1].is_final is True and chunks[1].text == "Checking metrics now."


async def test_faster_whisper_stub_and_missing_dep() -> None:
    @dataclass
    class FakeSeg:
        text: str

    class FakeModel:
        def transcribe(self, _wav_io: Any, vad_filter: bool = True):
            assert vad_filter is True
            return ([FakeSeg("Local whisper works")], None)

    stream = FasterWhisperStream(FakeModel(), sample_rate=16000, channels=1, chunk_secs=0.5)
    await stream.start()
    await stream.send_audio(b"\x00\x00" * 4000)
    await stream.finish()
    chunks = [c async for c in stream.results()]
    await stream.aclose()
    assert len(chunks) == 1
    assert chunks[0].text == "Local whisper works"
    assert chunks[0].is_final is True

    # Without faster-whisper installed, opening a stream gives a clear error.
    prov = FasterWhisperProvider()
    with pytest.raises(STTProviderError, match="faster-whisper"):
        prov.open_stream(sample_rate=16000, channels=1, speaker_actor_id="act_1", speaker_label="Alice")


def test_create_provider_validation() -> None:
    assert create_provider(BridgeConfig(stt_provider="fake")).name == "fake"
    assert create_provider(BridgeConfig(stt_provider="deepgram")).name == "deepgram"
    assert create_provider(BridgeConfig(stt_provider="faster-whisper")).name == "faster-whisper"
    with pytest.raises(STTProviderError):
        create_provider(BridgeConfig(stt_provider="unknown-stt"))


async def test_session_multi_speaker_attribution_and_empty_room_teardown() -> None:
    sync = _make_sync()
    client = MockAwenClient([sync])
    provider = FakeSTTProvider(
        scripts_by_speaker={
            "act_alice": [
                TranscriptChunk("Starting", is_final=False, start_ms=0, end_ms=300),
                TranscriptChunk("Starting the release review.", is_final=True, start_ms=0, end_ms=900),
            ],
            "act_bob": [
                TranscriptChunk("All green on CI.", is_final=True, start_ms=100, end_ms=800),
            ],
        }
    )
    source = FakeRoomAudioSource(
        tracks=[
            FakeSpeakerTrack(track_id="trk_a", speaker_actor_id="act_alice", speaker_label="Alice"),
            FakeSpeakerTrack(track_id="trk_b", speaker_actor_id="act_bob", speaker_label="Bob"),
        ],
        emit_room_empty_after_tracks=True,
    )
    cfg = BridgeConfig(
        stt_provider="fake",
        empty_room_grace_secs=0.05,
        initial_backoff_secs=0.01,
    )
    session = SyncTranscriptionSession(
        sync,
        config=cfg,
        client=client,  # type: ignore[arg-type]
        provider=provider,
        audio_source_factory=lambda _jid, _room: source,
    )
    await asyncio.wait_for(session.run(), timeout=3.0)

    # Transcribing toggled True on join and False on clean teardown.
    assert client.transcribing_calls == [("jam_1", True), ("jam_1", False)]
    assert sync.transcribing is False

    # All segments posted with accurate speaker attribution.
    alice_segs = [p for p in client.posted if p["speaker_actor_id"] == "act_alice"]
    bob_segs = [p for p in client.posted if p["speaker_actor_id"] == "act_bob"]
    assert [(s["text"], s["is_final"]) for s in alice_segs] == [
        ("Starting", False),
        ("Starting the release review.", True),
    ]
    assert [(s["text"], s["is_final"]) for s in bob_segs] == [("All green on CI.", True)]
    assert all(s["speaker_label"] == "Alice" for s in alice_segs)
    assert all(s["speaker_label"] == "Bob" for s in bob_segs)


async def test_session_reconnects_with_backoff_on_connect_and_stt_failures() -> None:
    sync = _make_sync()
    client = MockAwenClient([sync])
    provider = FakeSTTProvider(
        scripts_by_speaker={
            "act_alice": [
                TranscriptChunk("Recovered after backoff.", is_final=True, start_ms=0, end_ms=600)
            ]
        },
        fail_first_n_starts=1,
    )
    source = FakeRoomAudioSource(
        tracks=[FakeSpeakerTrack(track_id="trk_a", speaker_actor_id="act_alice", speaker_label="Alice")],
        emit_room_empty_after_tracks=True,
        fail_first_n_connects=1,
    )
    cfg = BridgeConfig(
        stt_provider="fake",
        empty_room_grace_secs=0.08,
        initial_backoff_secs=0.01,
        max_backoff_secs=0.05,
    )
    session = SyncTranscriptionSession(
        sync,
        config=cfg,
        client=client,  # type: ignore[arg-type]
        provider=provider,
        audio_source_factory=lambda _jid, _room: source,
    )
    await asyncio.wait_for(session.run(), timeout=3.0)

    assert source.connect_attempts == 2
    assert provider.open_count == 2
    assert len(client.posted) == 1
    assert client.posted[0]["text"] == "Recovered after backoff."
    assert client.transcribing_calls == [("jam_1", True), ("jam_1", False)]


async def test_worker_bounded_concurrency_and_ended_sync_teardown() -> None:
    s1 = _make_sync("jam_1", "room_1")
    s2 = _make_sync("jam_2", "room_2")
    client = MockAwenClient([s1, s2])
    provider = FakeSTTProvider(
        default_script=[TranscriptChunk("Hello", is_final=True, start_ms=0, end_ms=500)]
    )

    def make_source(_jid: str, _room: str) -> FakeRoomAudioSource:
        # Keep room open until worker cancels on Sync end.
        return FakeRoomAudioSource(
            tracks=[FakeSpeakerTrack(track_id="trk_1", speaker_actor_id="act_alice", speaker_label="Alice")],
            emit_room_empty_after_tracks=False,
        )

    cfg = BridgeConfig(
        stt_provider="fake",
        max_concurrent_syncs=1,
        poll_interval_secs=0.02,
        initial_backoff_secs=0.01,
    )
    worker = STTBridgeWorker(
        cfg,
        client=client,  # type: ignore[arg-type]
        provider=provider,
        audio_source_factory=make_source,
    )
    try:
        # First reconcile: concurrency cap=1 so only 1 Sync starts.
        await worker.reconcile_once()
        await asyncio.sleep(0.05)
        assert len(worker.active_sync_ids) == 1
        first_id = next(iter(worker.active_sync_ids))
        assert client.syncs[first_id].transcribing is True

        # End first Sync -> worker tears it down and picks up the second Sync!
        client.syncs[first_id].status = "ended"
        await worker.reconcile_once()
        await asyncio.sleep(0.05)
        assert client.syncs[first_id].transcribing is False
        assert len(worker.active_sync_ids) == 1
        second_id = next(iter(worker.active_sync_ids))
        assert second_id != first_id
        assert client.syncs[second_id].transcribing is True
    finally:
        await worker.aclose()

    assert len(worker.active_sync_ids) == 0
    assert s1.transcribing is False
    assert s2.transcribing is False


async def test_deepgram_keepalive_sent_during_silence_and_stopped_on_close() -> None:
    sent_messages: list[Any] = []
    closed_event = asyncio.Event()

    class SilentFakeWS:
        async def send(self, data: Any) -> None:
            sent_messages.append(data)

        async def close(self) -> None:
            closed_event.set()

        def __aiter__(self):
            return self

        async def __anext__(self) -> str:
            await closed_event.wait()
            raise StopAsyncIteration

    async def fake_connect(_url: str, *, additional_headers: dict[str, str], **_kwargs: Any) -> SilentFakeWS:
        _ = additional_headers
        return SilentFakeWS()

    provider = DeepgramStreamingProvider(
        api_key="dg_keepalive_key",
        keepalive_interval_secs=0.04,
        ws_connect=fake_connect,
    )
    stream = provider.open_stream(
        sample_rate=16000, channels=1, speaker_actor_id="act_1", speaker_label="Alice"
    )
    await stream.start()
    # Stay silent long enough for multiple KeepAlive frames to be sent.
    await asyncio.sleep(0.14)
    await stream.finish()
    await stream.aclose()

    keepalives = [m for m in sent_messages if isinstance(m, str) and json.loads(m) == {"type": "KeepAlive"}]
    assert len(keepalives) >= 2
    assert any(isinstance(m, str) and json.loads(m) == {"type": "CloseStream"} for m in sent_messages)

    count_after_close = len(sent_messages)
    await asyncio.sleep(0.09)
    assert len(sent_messages) == count_after_close


async def test_recv_task_early_exit_or_error_cancels_send_task_without_hanging() -> None:
    """When Deepgram/STT receive loop errors or exits while track is still open, send_task must not hang."""
    sync = _make_sync()
    client = MockAwenClient([sync])

    class InfiniteSilentTrack:
        track_id = "trk_silent"
        speaker_actor_id = "act_alice"
        speaker_label = "Alice"
        sample_rate = 16000
        channels = 1

        def __init__(self) -> None:
            self._stop = asyncio.Event()

        async def frames(self):
            yield b"\x01\x00" * 160
            await self._stop.wait()

        async def aclose(self) -> None:
            self._stop.set()

    class DroppingStream:
        def __init__(self, attempt: int, on_second_done: asyncio.Event) -> None:
            self._attempt = attempt
            self._on_second_done = on_second_done
            self.closed = False

        async def start(self) -> None:
            return

        async def send_audio(self, _pcm_bytes: bytes) -> None:
            return

        async def finish(self) -> None:
            return

        async def results(self):
            if self._attempt == 1:
                await asyncio.sleep(0.02)
                raise STTProviderError("Simulated remote socket close")
            if self._attempt == 2:
                # Unexpected clean EOF from STT while send_task is still waiting for audio.
                await asyncio.sleep(0.02)
                self._on_second_done.set()
                return
            yield TranscriptChunk("Recovered third attempt", is_final=True, start_ms=0, end_ms=500)
            await asyncio.sleep(10.0)

        async def aclose(self) -> None:
            self.closed = True

    second_done = asyncio.Event()
    opened_streams: list[DroppingStream] = []

    class DroppingProvider:
        name = "dropping"

        def open_stream(self, **_kwargs: Any) -> DroppingStream:
            st = DroppingStream(len(opened_streams) + 1, second_done)
            opened_streams.append(st)
            return st

    track = InfiniteSilentTrack()
    source = FakeRoomAudioSource(tracks=[])
    cfg = BridgeConfig(
        stt_provider="fake",
        empty_room_grace_secs=10.0,
        initial_backoff_secs=0.01,
        max_backoff_secs=0.02,
    )
    session = SyncTranscriptionSession(
        sync,
        config=cfg,
        client=client,  # type: ignore[arg-type]
        provider=DroppingProvider(),  # type: ignore[arg-type]
        audio_source_factory=lambda _jid, _room: source,
    )
    run_task = asyncio.create_task(session.run())
    try:
        await asyncio.sleep(0.02)
        await source.push_event(TrackStarted(track=track))
        # Must recover past attempt 1 (error) and attempt 2 (early EOF) without deadlocking send_task!
        await asyncio.wait_for(second_done.wait(), timeout=2.0)
        deadline = asyncio.get_running_loop().time() + 2.0
        while asyncio.get_running_loop().time() < deadline:
            if len(client.posted) >= 1:
                break
            await asyncio.sleep(0.01)
        assert len(opened_streams) >= 3
        assert opened_streams[0].closed is True
        assert opened_streams[1].closed is True
        assert client.posted[0]["text"] == "Recovered third attempt"
    finally:
        session.request_stop()
        await asyncio.wait_for(run_task, timeout=2.0)


async def test_room_starts_empty_and_worker_respects_empty_cooldown() -> None:
    sync = _make_sync("jam_empty", "room_empty")
    client = MockAwenClient([sync])
    provider = FakeSTTProvider()
    sources_created: list[FakeRoomAudioSource] = []

    def make_empty_source(_jid: str, _room: str) -> FakeRoomAudioSource:
        src = FakeRoomAudioSource(tracks=[], emit_room_empty_after_tracks=False)
        sources_created.append(src)
        return src

    cfg = BridgeConfig(
        stt_provider="fake",
        empty_room_grace_secs=0.05,
        empty_room_cooldown_secs=0.25,
        initial_backoff_secs=0.01,
    )
    worker = STTBridgeWorker(
        cfg,
        client=client,  # type: ignore[arg-type]
        provider=provider,
        audio_source_factory=make_empty_source,
    )
    try:
        # First reconcile starts session; room starts empty -> empty timer fires and tears down!
        await worker.reconcile_once()
        deadline = asyncio.get_running_loop().time() + 2.0
        while asyncio.get_running_loop().time() < deadline:
            if not worker.active_sync_ids:
                break
            await asyncio.sleep(0.02)
        assert worker.active_sync_ids == set()
        assert len(sources_created) == 1
        assert sync.transcribing is False

        # Reconciling immediately while inside empty cooldown must NOT respawn the empty room!
        await worker.reconcile_once()
        await asyncio.sleep(0.02)
        assert worker.active_sync_ids == set()
        assert len(sources_created) == 1

        # Once cooldown elapses, reconcile_once may check the Sync again.
        await asyncio.sleep(0.26)
        await worker.reconcile_once()
        await asyncio.sleep(0.02)
        assert len(sources_created) == 2

        # Ending the Sync clears any cooldown entry.
        sync.status = "ended"
        await worker.reconcile_once()
        assert "jam_empty" not in worker._empty_cooldowns
    finally:
        await worker.aclose()


async def test_worker_reasserts_transcribing_after_server_reset() -> None:
    sync = _make_sync("jam_reassert", "room_reassert")
    client = MockAwenClient([sync])
    provider = FakeSTTProvider(
        default_script=[TranscriptChunk("Alive", is_final=True, start_ms=0, end_ms=300)]
    )

    def make_source(_jid: str, _room: str) -> FakeRoomAudioSource:
        return FakeRoomAudioSource(
            tracks=[FakeSpeakerTrack(track_id="trk_1", speaker_actor_id="act_alice", speaker_label="Alice")],
            emit_room_empty_after_tracks=False,
        )

    cfg = BridgeConfig(stt_provider="fake", initial_backoff_secs=0.01)
    worker = STTBridgeWorker(
        cfg,
        client=client,  # type: ignore[arg-type]
        provider=provider,
        audio_source_factory=make_source,
    )
    try:
        await worker.reconcile_once()
        await asyncio.sleep(0.05)
        assert sync.transcribing is True
        assert client.transcribing_calls == [("jam_reassert", True)]

        # Simulate awen-server restart where in-memory Jam.transcribing reset to False.
        sync.transcribing = False
        await worker.reconcile_once()
        assert sync.transcribing is True
        assert client.transcribing_calls == [("jam_reassert", True), ("jam_reassert", True)]
    finally:
        await worker.aclose()


@pytest.mark.parametrize("error_status", [404, 409])
async def test_post_transcript_404_or_409_stops_session_cleanly(error_status: int) -> None:
    sync = _make_sync("jam_ended_midstream", "room_ended")

    class EndingClient(MockAwenClient):
        async def post_transcript(self, jam_id: str, **_kwargs: Any) -> dict[str, Any]:
            raise AwenAPIError(error_status, "sync has ended", f"/v1/jams/{jam_id}/transcripts")

    client = EndingClient([sync])
    provider = FakeSTTProvider(
        default_script=[
            TranscriptChunk("First chunk hits ended sync", is_final=False, start_ms=0, end_ms=200),
            TranscriptChunk("Second chunk should never post", is_final=True, start_ms=200, end_ms=500),
        ]
    )
    # Keep track open with many slow chunks to prove session stops immediately on 404/409!
    track = FakeSpeakerTrack(
        track_id="trk_a",
        speaker_actor_id="act_alice",
        speaker_label="Alice",
        pcm_chunks=[b"\x01\x00" * 160] * 50,
        chunk_delay_secs=0.05,
    )
    source = FakeRoomAudioSource(tracks=[track], emit_room_empty_after_tracks=False)
    cfg = BridgeConfig(stt_provider="fake", empty_room_grace_secs=10.0, initial_backoff_secs=0.01)
    session = SyncTranscriptionSession(
        sync,
        config=cfg,
        client=client,  # type: ignore[arg-type]
        provider=provider,
        audio_source_factory=lambda _jid, _room: source,
    )
    await asyncio.wait_for(session.run(), timeout=2.0)
    assert sync.transcribing is False
    assert provider.open_count == 1
    assert provider.streams[0]._closed is True


async def test_bounded_completed_sessions_and_posted_segments() -> None:
    # Verify SyncTranscriptionSession.posted_segments is bounded.
    sync = _make_sync("jam_bound", "room_bound")
    client = MockAwenClient([sync])
    many_chunks = [
        TranscriptChunk(f"seg {i}", is_final=True, start_ms=i * 100, end_ms=(i + 1) * 100)
        for i in range(10)
    ]
    provider = FakeSTTProvider(default_script=many_chunks)
    source = FakeRoomAudioSource(
        tracks=[
            FakeSpeakerTrack(
                track_id="trk_a",
                speaker_actor_id="act_alice",
                speaker_label="Alice",
                pcm_chunks=[b"\x01\x00" * 160] * 10,
            )
        ],
        emit_room_empty_after_tracks=True,
    )
    cfg = BridgeConfig(
        stt_provider="fake",
        max_posted_segments=3,
        max_completed_sessions=2,
        empty_room_grace_secs=0.05,
        initial_backoff_secs=0.01,
    )
    session = SyncTranscriptionSession(
        sync,
        config=cfg,
        client=client,  # type: ignore[arg-type]
        provider=provider,
        audio_source_factory=lambda _jid, _room: source,
    )
    await asyncio.wait_for(session.run(), timeout=3.0)
    assert len(client.posted) == 10
    assert len(session.posted_segments) == 3
    assert [s["text"] for s in session.posted_segments] == ["seg 7", "seg 8", "seg 9"]

    # Verify STTBridgeWorker.completed_sessions is bounded.
    worker = STTBridgeWorker(
        cfg,
        client=MockAwenClient([]),  # type: ignore[arg-type]
        provider=FakeSTTProvider(),
        audio_source_factory=lambda _jid, _room: FakeRoomAudioSource(tracks=[]),
    )
    for i in range(5):
        s = _make_sync(f"jam_c_{i}", f"room_c_{i}")
        worker.client.syncs[s.id] = s  # type: ignore[attr-defined]
        await worker.reconcile_once()
        s.status = "ended"
        await worker.reconcile_once()
    await worker.aclose()
    assert len(worker.completed_sessions) == 2
    assert [sess.sync.id for sess in worker.completed_sessions] == ["jam_c_3", "jam_c_4"]


def test_secrets_omitted_from_dataclass_repr() -> None:
    cfg = BridgeConfig(
        runtime_secret="rt_super_secret_value_xyz",
        deepgram_api_key="dg_super_secret_key_abc",
    )
    cfg_repr = repr(cfg)
    assert "rt_super_secret_value_xyz" not in cfg_repr
    assert "dg_super_secret_key_abc" not in cfg_repr

    tok = SubscriberTokenInfo(
        jam=_make_sync(),
        livekit_url="ws://127.0.0.1:7880",
        token="eyJhbGciOiJIUzI1NiJ9.super_secret_jwt.sig",
        identity="awen_stt_jam_1",
    )
    tok_repr = repr(tok)
    assert "super_secret_jwt" not in tok_repr
    assert "awen_stt_jam_1" in tok_repr


def test_livekit_resolve_track_id_fallback_matches_for_unsubscribe() -> None:
    class Obj:
        def __init__(self, **kw: Any) -> None:
            self.__dict__.update(kw)

    pub_no_sid = Obj(sid="")
    track_with_sid = Obj(sid="TR_track_123")
    participant = Obj(identity="act_alice")
    assert LiveKitRoomAudioSource._resolve_track_id(track_with_sid, pub_no_sid, participant) == "TR_track_123"

    track_no_sid = Obj(sid="")
    assert LiveKitRoomAudioSource._resolve_track_id(track_no_sid, pub_no_sid, participant) == "act_alice"


async def test_faster_whisper_model_loaded_off_event_loop_thread() -> None:
    import threading

    main_tid = threading.get_ident()
    loader_tids: list[int] = []

    class FakeModel:
        def transcribe(self, _wav_io: Any, vad_filter: bool = True):
            _ = vad_filter
            return ([], None)

    def fake_loader() -> FakeModel:
        loader_tids.append(threading.get_ident())
        return FakeModel()

    stream = FasterWhisperStream(
        None,
        sample_rate=16000,
        channels=1,
        chunk_secs=0.5,
        model_loader=fake_loader,
    )
    await stream.start()
    await stream.aclose()
    assert len(loader_tids) == 1
    assert loader_tids[0] != main_tid


async def test_worker_hung_teardown_is_bounded_by_timeout() -> None:
    s1 = _make_sync("jam_hang", "room_hang")
    s2 = _make_sync("jam_next", "room_next")
    client = MockAwenClient([s1])
    provider = FakeSTTProvider()

    class HangingCloseSource(FakeRoomAudioSource):
        async def aclose(self) -> None:
            await asyncio.sleep(5.0)

    def make_source(jid: str, _room: str) -> FakeRoomAudioSource:
        if jid == "jam_hang":
            return HangingCloseSource(
                tracks=[FakeSpeakerTrack(track_id="trk_1", speaker_actor_id="act_alice", speaker_label="Alice")],
                emit_room_empty_after_tracks=False,
            )
        return FakeRoomAudioSource(
            tracks=[FakeSpeakerTrack(track_id="trk_2", speaker_actor_id="act_alice", speaker_label="Alice")],
            emit_room_empty_after_tracks=False,
        )

    cfg = BridgeConfig(
        stt_provider="fake",
        teardown_timeout_secs=0.05,
        initial_backoff_secs=0.01,
    )
    worker = STTBridgeWorker(
        cfg,
        client=client,  # type: ignore[arg-type]
        provider=provider,
        audio_source_factory=make_source,
    )
    try:
        await worker.reconcile_once()
        await asyncio.sleep(0.05)
        assert "jam_hang" in worker.active_sync_ids

        # End s1 and start s2; reconciliation must not stall for 5s waiting on HangingCloseSource.aclose().
        s1.status = "ended"
        client.syncs[s2.id] = s2
        await asyncio.wait_for(worker.reconcile_once(), timeout=1.0)
        assert "jam_next" in worker.active_sync_ids
    finally:
        await worker.aclose()
