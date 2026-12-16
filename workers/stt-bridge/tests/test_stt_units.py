"""Unit tests for the Awen STT bridge worker (zero real Deepgram or LiveKit network calls)."""

from __future__ import annotations

import asyncio
import json
from dataclasses import dataclass
from typing import Any
from urllib.parse import parse_qs, urlparse

import pytest

from stt_bridge.audio import FakeRoomAudioSource, FakeSpeakerTrack, RoomEmpty, TrackStarted
from stt_bridge.awen_client import SubscriberTokenInfo, SyncInfo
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
