"""Integration tests running the Python STT bridge worker against a real `build/awen-server` binary."""

from __future__ import annotations

import asyncio
import base64
import json
import os
import socket
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

import httpx
import pytest
import websockets

from stt_bridge.audio import FakeRoomAudioSource, FakeSpeakerTrack
from stt_bridge.config import BridgeConfig
from stt_bridge.providers import TranscriptChunk
from stt_bridge.providers.fake import FakeSTTProvider
from stt_bridge.worker import STTBridgeWorker

REPO_ROOT = Path(__file__).resolve().parents[3]
AWEN_SERVER_BIN = REPO_ROOT / "build" / "awen-server"
BRIDGE_SCRIPT = REPO_ROOT / "workers" / "stt-bridge" / "bridge.py"
RUNTIME_SECRET = "test_stt_bridge_runtime_secret_12345"


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


class RunningAwenServer:
    def __init__(self, port: int, proc: subprocess.Popen[bytes]) -> None:
        self.port = port
        self.base_url = f"http://127.0.0.1:{port}"
        self.ws_url = f"ws://127.0.0.1:{port}/v1/ws"
        self.proc = proc

    def stop(self) -> None:
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5)


@pytest.fixture()
def awen_server() -> RunningAwenServer:
    if not AWEN_SERVER_BIN.exists():
        pytest.skip(f"Missing server binary at {AWEN_SERVER_BIN}; build with ./scripts/odin.sh build server ...")
    port = _free_port()
    env = {
        **os.environ,
        "AWEN_HOST": "127.0.0.1",
        "AWEN_PORT": str(port),
        "AWEN_AUTH_MODE": "local",
        "AWEN_RUNTIME_SECRET": RUNTIME_SECRET,
        "AWEN_DISABLE_UNFURL_FETCH": "true",
        "AWEN_DATABASE_URL": "",
    }
    proc = subprocess.Popen(
        [str(AWEN_SERVER_BIN)],
        env=env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    srv = RunningAwenServer(port, proc)
    deadline = time.monotonic() + 10.0
    ready = False
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"awen-server exited prematurely with code {proc.returncode}")
        try:
            r = httpx.get(f"{srv.base_url}/v1/health", timeout=0.5)
            if r.status_code == 200:
                ready = True
                break
        except Exception:
            pass
        time.sleep(0.05)
    if not ready:
        srv.stop()
        raise RuntimeError("Timed out waiting for awen-server health check")
    try:
        yield srv
    finally:
        srv.stop()


def _decode_jwt_payload(jwt_token: str) -> dict[str, Any]:
    parts = jwt_token.split(".")
    assert len(parts) == 3
    padded = parts[1] + "=" * ((4 - len(parts[1]) % 4) % 4)
    return json.loads(base64.urlsafe_b64decode(padded).decode("utf-8"))


async def _bootstrap_and_setup(http: httpx.AsyncClient, base_url: str) -> dict[str, Any]:
    r = await http.post(
        f"{base_url}/v1/auth/bootstrap",
        json={"slug": "stt-e2e", "workspace_name": "STT E2E", "handle": "alice", "display_name": "Alice"},
    )
    assert r.status_code == 201, r.text
    boot = r.json()
    alice_token = boot["token"]
    ws_id = boot["workspace"]["id"]

    # Create a private channel and add a spawned agent Scout to verify private channel permissions.
    r = await http.post(
        f"{base_url}/v1/workspaces/{ws_id}/channels",
        headers={"Authorization": f"Bearer {alice_token}"},
        json={"name": "eng-sync", "kind": "private"},
    )
    assert r.status_code == 201, r.text
    ch = r.json()

    r = await http.post(
        f"{base_url}/v1/workspaces/{ws_id}/agents",
        headers={"Authorization": f"Bearer {alice_token}"},
        json={"handle": "scout", "display_name": "Scout Agent"},
    )
    assert r.status_code == 201, r.text
    scout = r.json()

    r = await http.post(
        f"{base_url}/v1/channels/{ch['id']}/members",
        headers={"Authorization": f"Bearer {alice_token}"},
        json={"actor_id": scout["actor"]["id"], "role": "member"},
    )
    assert r.status_code == 200, r.text

    return {
        "ws_id": ws_id,
        "alice": boot["actor"],
        "alice_token": alice_token,
        "scout": scout["actor"],
        "scout_token": scout["token"],
        "channel": ch,
    }


async def test_live_worker_end_to_end_interim_final_speakers_and_flag(
    awen_server: RunningAwenServer,
) -> None:
    async with httpx.AsyncClient() as http:
        env = await _bootstrap_and_setup(http, awen_server.base_url)
        ws_id = env["ws_id"]
        alice = env["alice"]
        scout = env["scout"]
        alice_token = env["alice_token"]
        ch_id = env["channel"]["id"]

        # Connect WebSocket as Alice to observe ephemeral interim frames, flag updates, and durable events.
        ws_frames: list[dict[str, Any]] = []
        ws_done = asyncio.Event()

        async with websockets.connect(f"{awen_server.ws_url}?token={alice_token}") as ws:
            hello = json.loads(await asyncio.wait_for(ws.recv(), timeout=3.0))
            assert hello["op"] == "hello"
            await ws.send(json.dumps({"op": "subscribe", "channel_ids": [ch_id]}))

            async def _drain_ws() -> None:
                while not ws_done.is_set():
                    try:
                        raw = await asyncio.wait_for(ws.recv(), timeout=0.1)
                        ws_frames.append(json.loads(raw))
                    except asyncio.TimeoutError:
                        continue
                    except Exception:
                        break

            ws_reader = asyncio.create_task(_drain_ws())

            # Start a Sync in the private channel.
            r = await http.post(
                f"{awen_server.base_url}/v1/channels/{ch_id}/jams",
                headers={"Authorization": f"Bearer {alice_token}"},
                json={"title": "Weekly Eng Sync"},
            )
            assert r.status_code == 201, r.text
            jam = r.json()["jam"]
            jam_id = jam["id"]
            assert jam["transcribing"] is False

            # Configure worker with fake STT provider + fake audio source for Alice and Scout.
            provider = FakeSTTProvider(
                scripts_by_speaker={
                    alice["id"]: [
                        TranscriptChunk("interim cobalt partial", is_final=False, start_ms=100, end_ms=500),
                        TranscriptChunk(
                            "Finalized titanium release checklist.",
                            is_final=True,
                            start_ms=100,
                            end_ms=1500,
                        ),
                    ],
                    scout["id"]: [
                        TranscriptChunk("interim emerald draft", is_final=False, start_ms=1600, end_ms=1900),
                        TranscriptChunk(
                            "Confirmed all tungsten benchmarks pass.",
                            is_final=True,
                            start_ms=1600,
                            end_ms=2800,
                        ),
                    ],
                }
            )
            created_sources: list[FakeRoomAudioSource] = []

            def make_source(_jid: str, _room: str) -> FakeRoomAudioSource:
                src = FakeRoomAudioSource(
                    tracks=[
                        FakeSpeakerTrack(
                            track_id="trk_alice",
                            speaker_actor_id=alice["id"],
                            speaker_label="Alice",
                        ),
                        FakeSpeakerTrack(
                            track_id="trk_scout",
                            speaker_actor_id=scout["id"],
                            speaker_label="Scout Agent",
                        ),
                    ],
                    emit_room_empty_after_tracks=False,
                )
                created_sources.append(src)
                return src

            cfg = BridgeConfig(
                awen_url=awen_server.base_url,
                runtime_secret=RUNTIME_SECRET,
                stt_provider="fake",
                poll_interval_secs=0.05,
                initial_backoff_secs=0.02,
            )
            worker = STTBridgeWorker(cfg, provider=provider, audio_source_factory=make_source)
            try:
                await worker.reconcile_once()

                # Wait for both final segments to persist and transcribing flag to turn True.
                deadline = time.monotonic() + 5.0
                transcripts: list[dict[str, Any]] = []
                while time.monotonic() < deadline:
                    tr_resp = await http.get(
                        f"{awen_server.base_url}/v1/jams/{jam_id}/transcripts",
                        headers={"Authorization": f"Bearer {alice_token}"},
                    )
                    assert tr_resp.status_code == 200
                    transcripts = tr_resp.json()["transcripts"]
                    if len(transcripts) >= 2:
                        break
                    await asyncio.sleep(0.05)

                # Verify minted LiveKit subscriber token claims!
                assert len(created_sources) == 1
                assert len(created_sources[0].connected_tokens) == 1
                claims = _decode_jwt_payload(created_sources[0].connected_tokens[0])
                assert claims["video"]["room"] == jam["livekit_room"]
                assert claims["video"]["roomJoin"] is True
                assert claims["video"]["canPublish"] is False
                assert claims["video"]["canSubscribe"] is True
                assert claims["video"]["canPublishData"] is False
                assert claims["video"]["hidden"] is True

                # Verify transcribing flag is True while Sync is active!
                active_resp = await http.get(
                    f"{awen_server.base_url}/v1/channels/{ch_id}/jams",
                    headers={"Authorization": f"Bearer {alice_token}"},
                )
                assert active_resp.status_code == 200
                assert active_resp.json()["active"] is True
                assert active_resp.json()["jam"]["transcribing"] is True

                # Verify ONLY the 2 final segments were persisted, with exact speaker_actor_id!
                assert len(transcripts) == 2
                by_speaker = {t["speaker_actor_id"]: t for t in transcripts}
                assert set(by_speaker.keys()) == {alice["id"], scout["id"]}
                assert by_speaker[alice["id"]]["speaker_label"] == "Alice"
                assert by_speaker[alice["id"]]["text"] == "Finalized titanium release checklist."
                assert by_speaker[alice["id"]]["is_final"] is True
                assert by_speaker[scout["id"]]["speaker_label"] == "Scout Agent"
                assert by_speaker[scout["id"]]["text"] == "Confirmed all tungsten benchmarks pass."
                assert by_speaker[scout["id"]]["is_final"] is True

                # Verify search finds final segments and does NOT find interim text.
                sr_final = await http.get(
                    f"{awen_server.base_url}/v1/workspaces/{ws_id}/search",
                    params={"q": "titanium"},
                    headers={"Authorization": f"Bearer {alice_token}"},
                )
                assert sr_final.status_code == 200
                assert any(h["source"] == "jam_transcript" for h in sr_final.json()["hits"])

                sr_interim = await http.get(
                    f"{awen_server.base_url}/v1/workspaces/{ws_id}/search",
                    params={"q": "cobalt"},
                    headers={"Authorization": f"Bearer {alice_token}"},
                )
                assert sr_interim.status_code == 200
                assert sr_interim.json()["hits"] == []

                # Allow WS frames to flush, then verify ephemeral interim + transcribing + durable final frames!
                await asyncio.sleep(0.15)
                ephemeral_interims = [
                    f
                    for f in ws_frames
                    if f.get("op") == "ephemeral" and f.get("type") == "jam.transcript"
                ]
                assert len(ephemeral_interims) == 2
                interim_texts = {f["payload"]["text"] for f in ephemeral_interims}
                assert interim_texts == {"interim cobalt partial", "interim emerald draft"}
                assert all(f["is_final"] is False for f in ephemeral_interims)

                flag_on_frames = [
                    f
                    for f in ws_frames
                    if f.get("op") == "ephemeral"
                    and f.get("type") == "jam.transcribing"
                    and f.get("transcribing") is True
                ]
                assert len(flag_on_frames) >= 1

                durable_finals = [
                    f
                    for f in ws_frames
                    if f.get("op") == "event"
                    and f.get("event", {}).get("type") == "jam.transcript"
                ]
                assert len(durable_finals) == 2

                # End the Sync on the server -> worker reconciles and tears down cleanly!
                end_resp = await http.post(
                    f"{awen_server.base_url}/v1/jams/{jam_id}/end",
                    headers={"Authorization": f"Bearer {alice_token}"},
                )
                assert end_resp.status_code == 200
                assert end_resp.json()["transcribing"] is False

                await worker.reconcile_once()
                assert worker.active_sync_ids == set()
            finally:
                ws_done.set()
                await ws_reader
                await worker.aclose()


async def test_room_empty_teardown_toggles_transcribing_off_on_server(
    awen_server: RunningAwenServer,
) -> None:
    async with httpx.AsyncClient() as http:
        env = await _bootstrap_and_setup(http, awen_server.base_url)
        alice = env["alice"]
        alice_token = env["alice_token"]
        ch_id = env["channel"]["id"]

        r = await http.post(
            f"{awen_server.base_url}/v1/channels/{ch_id}/jams",
            headers={"Authorization": f"Bearer {alice_token}"},
            json={"title": "Empty Room Test Sync"},
        )
        assert r.status_code == 201
        jam_id = r.json()["jam"]["id"]

        provider = FakeSTTProvider(
            scripts_by_speaker={
                alice["id"]: [TranscriptChunk("Quick note before leaving.", is_final=True, start_ms=0, end_ms=500)]
            }
        )

        def make_source(_jid: str, _room: str) -> FakeRoomAudioSource:
            return FakeRoomAudioSource(
                tracks=[FakeSpeakerTrack(track_id="trk_a", speaker_actor_id=alice["id"], speaker_label="Alice")],
                emit_room_empty_after_tracks=True,
            )

        cfg = BridgeConfig(
            awen_url=awen_server.base_url,
            runtime_secret=RUNTIME_SECRET,
            stt_provider="fake",
            empty_room_grace_secs=0.1,
            initial_backoff_secs=0.02,
        )
        worker = STTBridgeWorker(cfg, provider=provider, audio_source_factory=make_source)
        try:
            await worker.reconcile_once()
            # Wait for room-empty teardown to finish and reset transcribing to False.
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                if not worker.active_sync_ids:
                    break
                await asyncio.sleep(0.05)
            assert worker.active_sync_ids == set()

            active_resp = await http.get(
                f"{awen_server.base_url}/v1/channels/{ch_id}/jams",
                headers={"Authorization": f"Bearer {alice_token}"},
            )
            assert active_resp.status_code == 200
            assert active_resp.json()["active"] is True
            assert active_resp.json()["jam"]["transcribing"] is False

            tr_resp = await http.get(
                f"{awen_server.base_url}/v1/jams/{jam_id}/transcripts",
                headers={"Authorization": f"Bearer {alice_token}"},
            )
            assert tr_resp.status_code == 200
            assert len(tr_resp.json()["transcripts"]) == 1
            assert tr_resp.json()["transcripts"][0]["text"] == "Quick note before leaving."
        finally:
            await worker.aclose()


async def test_legacy_bridge_simulate_mode_still_works(awen_server: RunningAwenServer) -> None:
    async with httpx.AsyncClient() as http:
        env = await _bootstrap_and_setup(http, awen_server.base_url)
        alice_token = env["alice_token"]
        ch_id = env["channel"]["id"]

        r = await http.post(
            f"{awen_server.base_url}/v1/channels/{ch_id}/jams",
            headers={"Authorization": f"Bearer {alice_token}"},
            json={"title": "Simulate Test Sync"},
        )
        assert r.status_code == 201
        jam_id = r.json()["jam"]["id"]

        proc = await asyncio.create_subprocess_exec(
            sys.executable,
            str(BRIDGE_SCRIPT),
            "--awen-url",
            awen_server.base_url,
            "--awen-token",
            alice_token,
            "--jam-id",
            jam_id,
            "--simulate",
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        stdout, stderr = await asyncio.wait_for(proc.communicate(), timeout=15.0)
        assert proc.returncode == 0, stderr.decode("utf-8", errors="replace")
        lines = [json.loads(line) for line in stdout.decode("utf-8").splitlines() if line.strip()]
        assert len(lines) == 3

        tr_resp = await http.get(
            f"{awen_server.base_url}/v1/jams/{jam_id}/transcripts",
            headers={"Authorization": f"Bearer {alice_token}"},
        )
        assert tr_resp.status_code == 200
        assert len(tr_resp.json()["transcripts"]) == 3
