"""Unit and end-to-end tests for Agents in Syncs (#60): sync_mention, sync_ended, read_sync_transcript, and MCP."""

from __future__ import annotations

import asyncio
import json
import os
import socket
import subprocess
import time
from pathlib import Path
from typing import Any

import httpx
import pytest

from agent_runtime.awen_client import AwenClient
from agent_runtime.config import RuntimeConfig
from agent_runtime.providers import FakeProvider, ProviderRegistry, ToolUseBlock
from agent_runtime.providers.fake_provider import (
    make_text_response,
    make_thinking_tool_use_response,
)
from agent_runtime.runner import (
    build_system_prompt,
    build_trigger_user_message,
    handle_trigger,
)
from agent_runtime.tools import (
    DEFAULT_ALLOWED_TOOLS,
    build_exposed_tools,
    effective_allowed_tools,
    execute_tool_call,
)
from agent_runtime.write_tools import WRITE_MUTATING_TOOLS

REPO_ROOT = Path(__file__).resolve().parents[3]
AWEN_SERVER_BIN = REPO_ROOT / "build" / "awen-server"
AWEN_CLI_BIN = REPO_ROOT / "build" / "awen"
RUNTIME_SECRET = "test_sync_agents_runtime_secret_12345"


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


class RunningAwenServer:
    def __init__(self, port: int, proc: subprocess.Popen[bytes]) -> None:
        self.port = port
        self.base_url = f"http://127.0.0.1:{port}"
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
        "AWEN_PROACTIVE_NOISE_BUDGET": "1",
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


# --- Unit tests ---


def test_read_sync_transcript_in_default_safe_tools_and_system_prompt_stable() -> None:
    assert "read_sync_transcript" in DEFAULT_ALLOWED_TOOLS
    exposed_names = [s.name for s in build_exposed_tools({"allowed_tools": None})]
    assert "read_sync_transcript" in exposed_names
    assert effective_allowed_tools({"allowed_tools": []}) == frozenset()
    assert "read_sync_transcript" not in [s.name for s in build_exposed_tools({"allowed_tools": ["read_messages"]})]

    actor = {"id": "agt_scout", "handle": "scout", "display_name": "Scout"}
    profile = {"instructions": "Track metrics.", "send_mode": "direct"}
    p1 = build_system_prompt(actor, profile)
    p2 = build_system_prompt(actor, profile)
    assert p1 == p2
    assert "sync_mention" in p1
    assert "sync_ended" in p1
    assert "read_sync_transcript" in p1


def test_build_trigger_user_message_for_sync_mention_sync_ended_and_active_sync_mention() -> None:
    actors = {"act_alice": {"id": "act_alice", "handle": "alice", "display_name": "Alice"}}
    # 1. sync_mention with folded follow-up and recent transcripts.
    sm_delivery = {
        "trigger": {
            "id": "trg_sm",
            "kind": "sync_mention",
            "channel_id": "ch_1",
            "jam_id": "jam_1",
            "transcript_id": "tr_2",
            "prompt": (
                'Live Sync "Q3 Review" (jam_id=jam_1) in #general.\n'
                'Alice addressed you aloud: "Scout, what was our Q3 churn?"\n'
                'Follow-up from Alice: "Break it down by enterprise."'
            ),
        },
        "context": {
            "channel_id": "ch_1",
            "channel_name": "general",
            "channel_kind": "public",
            "jam_id": "jam_1",
            "jam": {"id": "jam_1", "title": "Q3 Review", "status": "active"},
            "transcript_segment": {
                "id": "tr_2",
                "speaker_actor_id": "act_alice",
                "speaker_label": "Alice",
                "text": "Scout, what was our Q3 churn?",
                "start_ms": 65000,
            },
            "recent_transcripts": [
                {"id": "tr_1", "speaker_label": "Alice", "text": "Let's review metrics.", "start_ms": 5000},
                {"id": "tr_2", "speaker_label": "Alice", "text": "Scout, what was our Q3 churn?", "start_ms": 65000},
            ],
        },
    }
    sm_msg = build_trigger_user_message(
        sm_delivery, recent_messages=[], thread_messages=[], actors_by_id=actors
    )
    assert "Trigger kind: sync_mention" in sm_msg
    assert 'Sync: "Q3 Review" (jam_id=jam_1, status=active)' in sm_msg
    assert "## Live Sync Transcript (Recent)" in sm_msg
    assert "[01:05] Alice: Scout, what was our Q3 churn?" in sm_msg
    assert "Follow-up from Alice: \"Break it down by enterprise.\"" in sm_msg
    assert "listening to a live Sync" in sm_msg

    # 2. sync_ended summary prompt.
    se_delivery = {
        "trigger": {
            "id": "trg_se",
            "kind": "sync_ended",
            "channel_id": "ch_1",
            "jam_id": "jam_1",
            "prompt": "Sync ended; summarize decisions and action items.",
        },
        "context": {
            "channel_id": "ch_1",
            "channel_name": "general",
            "channel_kind": "public",
            "effective_autonomy": "act",
            "jam_id": "jam_1",
            "jam": {"id": "jam_1", "title": "Q3 Review", "status": "ended"},
            "recent_transcripts": [
                {"id": "tr_1", "speaker_label": "Alice", "text": "Decision: ship v2 Friday.", "start_ms": 1000},
            ],
        },
    }
    se_msg = build_trigger_user_message(
        se_delivery, recent_messages=[], thread_messages=[], actors_by_id=actors
    )
    assert "Trigger kind: sync_ended" in se_msg
    assert "## Sync Transcript" in se_msg
    assert "Decision: ship v2 Friday." in se_msg
    assert "Decisions, and Action Items" in se_msg

    # 3. Typed @mention during active Sync includes Live Sync Transcript section.
    tm_delivery = {
        "trigger": {
            "id": "trg_tm",
            "kind": "mention",
            "channel_id": "ch_1",
            "thread_root_id": "msg_1",
            "message_id": "msg_1",
            "jam_id": "jam_1",
        },
        "context": {
            "channel_id": "ch_1",
            "channel_name": "general",
            "channel_kind": "public",
            "jam_id": "jam_1",
            "jam": {"id": "jam_1", "title": "Q3 Review", "status": "active"},
            "message": {"id": "msg_1", "author_id": "act_alice", "body": "@scout check the slide deck"},
            "recent_transcripts": [
                {"id": "tr_1", "speaker_label": "Alice", "text": "Slide 4 looks off.", "start_ms": 2000},
            ],
        },
    }
    tm_msg = build_trigger_user_message(
        tm_delivery, recent_messages=[], thread_messages=[], actors_by_id=actors
    )
    assert "## Live Sync Transcript (Recent)" in tm_msg
    assert "Slide 4 looks off." in tm_msg


def test_sync_ended_suggest_withholds_mutating_write_tools_and_start_jam() -> None:
    profile = {
        "allowed_tools": [
            "read_messages",
            "read_sync_transcript",
            "search",
            "search_pages",
            "read_page",
            "page_history",
            "edit_page",
            "create_page",
            "undo_page_change",
            "start_jam",
            "create_draft",
            "reply_in_thread",
        ]
    }
    allowed = effective_allowed_tools(profile, sync_ended_suggest=True)
    for blocked in WRITE_MUTATING_TOOLS | {"start_jam"}:
        assert blocked not in allowed
    for kept in (
        "read_messages",
        "read_sync_transcript",
        "search",
        "search_pages",
        "read_page",
        "page_history",
        "create_draft",
        "reply_in_thread",
    ):
        assert kept in allowed

    exposed_names = {
        s.name for s in build_exposed_tools(profile, sync_ended_suggest=True, write_enabled=True)
    }
    assert exposed_names.isdisjoint(WRITE_MUTATING_TOOLS | {"start_jam"})
    assert {"read_sync_transcript", "search_pages", "read_page", "page_history", "create_draft"} <= exposed_names

    # Explicit empty allowlist stays empty.
    assert effective_allowed_tools({"allowed_tools": []}, sync_ended_suggest=True) == frozenset()


def test_build_trigger_user_message_bounds_sync_text_and_preserves_multiline_followups() -> None:
    actors = {"act_alice": {"id": "act_alice", "handle": "alice", "display_name": "Alice"}}
    huge_seg = "Scout " + ("A" * 10_000)
    huge_prompt = (
        'Live Sync "Big Sync" (jam_id=jam_big) in #general.\n'
        'Alice addressed you aloud: "Scout ..."\n'
        'Follow-up from Alice: "First line\nSecond continuation line"\n'
        + ("B" * 10_000)
    )
    delivery = {
        "trigger": {
            "id": "trg_big",
            "kind": "sync_mention",
            "channel_id": "ch_1",
            "jam_id": "jam_big",
            "transcript_id": "tr_1",
            "prompt": huge_prompt,
        },
        "context": {
            "channel_id": "ch_1",
            "channel_name": "general",
            "channel_kind": "public",
            "jam_id": "jam_big",
            "jam": {"id": "jam_big", "title": "Big Sync", "status": "active"},
            "transcript_segment": {
                "id": "tr_1",
                "speaker_actor_id": "act_alice",
                "speaker_label": "Alice",
                "text": huge_seg,
                "start_ms": 1000,
            },
            "recent_transcripts": [
                {"id": "tr_0", "speaker_label": "Alice", "text": "Earlier context line.", "start_ms": 500},
            ],
        },
    }
    msg = build_trigger_user_message(
        delivery, recent_messages=[], thread_messages=[], actors_by_id=actors, max_context_chars=8000
    )
    assert len(msg) <= 8000
    assert "Earlier context line." in msg
    assert "Second continuation line" in msg
    assert "listening to a live Sync" in msg


@pytest.mark.asyncio
async def test_read_sync_transcript_validation_url_encoding_and_limits() -> None:
    requested_paths: list[str] = []

    def handler(request: httpx.Request) -> httpx.Response:
        requested_paths.append(request.url.raw_path.decode("ascii"))
        return httpx.Response(
            200,
            json={
                "transcripts": [
                    {
                        "id": "tr_1",
                        "speaker_actor_id": "act_alice",
                        "speaker_label": "X" * 300,
                        "text": "Hello Sync",
                        "is_final": True,
                    }
                ]
            },
        )

    transport = httpx.MockTransport(handler)
    async with httpx.AsyncClient(transport=transport) as http_client:
        client = AwenClient("http://awen.test", "secret", http_client=http_client)
        allowed = frozenset({"read_sync_transcript"})

        # Invalid jam_ids must be rejected before issuing any HTTP call.
        for bad_id in (
            "",
            "jam/1",
            "jam\\1",
            "../jams",
            "jam_1?foo=bar",
            "jam_1#frag",
            "jam_1%2F2",
            "jam 1",
            "jam\n1",
            "jam\x001",
            "j" * 129,
        ):
            res = await execute_tool_call(
                client=client,
                agent_id="agt_1",
                workspace_id="ws_1",
                trigger_id="trg_1",
                trigger_channel_id="ch_1",
                trigger_thread_root_id="",
                send_mode="draft",
                allowed_tools=allowed,
                tool_use=ToolUseBlock(id="tu_bad", name="read_sync_transcript", input={"jam_id": bad_id}),
            )
            assert res.block.is_error
            assert "valid jam_id" in res.block.content
        assert requested_paths == []

        # Non-finite / bool limits safely fall back to default 100, and speaker_label is capped to 120 chars.
        for weird_limit in (True, False, float("nan"), float("inf"), float("-inf")):
            res = await execute_tool_call(
                client=client,
                agent_id="agt_1",
                workspace_id="ws_1",
                trigger_id="trg_1",
                trigger_channel_id="ch_1",
                trigger_thread_root_id="",
                send_mode="draft",
                allowed_tools=allowed,
                tool_use=ToolUseBlock(
                    id="tu_ok",
                    name="read_sync_transcript",
                    input={"jam_id": "jam_abc:1", "limit": weird_limit},
                ),
            )
            assert not res.block.is_error
            parsed = json.loads(res.block.content)
            assert len(parsed["transcripts"]) == 1
            assert len(parsed["transcripts"][0]["speaker_label"]) == 120

        # Confirm AwenClient.get_jam_transcripts URL-encodes jam_id.
        assert requested_paths[0] == "/v1/jams/jam_abc%3A1/transcripts"


@pytest.mark.asyncio
async def test_sync_ended_suggest_blocks_mutating_tools_in_runner_e2e(awen_server: RunningAwenServer) -> None:
    """In suggest mode on sync_ended, runner withholds mutating VisiWrite tools and start_jam,
    rejects them if the model emits them anyway, and submits the summary strictly as a draft."""
    base = awen_server.base_url
    async with httpx.AsyncClient() as http:
        boot = (
            await http.post(
                f"{base}/v1/auth/bootstrap",
                json={"slug": "sync-sug-blk", "workspace_name": "Sync Sug Blk", "handle": "alice", "display_name": "Alice"},
            )
        ).json()
        ws_id = boot["workspace"]["id"]
        ch_id = boot["default_channel"]["id"]
        alice_id = boot["actor"]["id"]
        alice_tok = boot["token"]

        ag = (
            await http.post(
                f"{base}/v1/workspaces/{ws_id}/agents",
                headers={"Authorization": f"Bearer {alice_tok}"},
                json={
                    "handle": "sugguard",
                    "display_name": "SugGuard",
                    "model": "fake/sug-guard",
                    "autonomy": "suggest",
                    "send_mode": "direct",
                    "runtime": "hosted",
                    "allowed_tools": [
                        "read_sync_transcript",
                        "read_page",
                        "edit_page",
                        "create_page",
                        "undo_page_change",
                        "start_jam",
                        "create_draft",
                    ],
                },
            )
        ).json()
        ag_id = ag["actor"]["id"]
        rm = await http.post(
            f"{base}/v1/channels/{ch_id}/members",
            headers={"Authorization": f"Bearer {alice_tok}"},
            json={"actor_id": ag_id, "role": "member"},
        )
        assert rm.status_code == 200

        jam = (
            await http.post(
                f"{base}/v1/channels/{ch_id}/jams",
                headers={"Authorization": f"Bearer {alice_tok}"},
                json={"title": "Suggest Guard Sync"},
            )
        ).json()["jam"]
        await http.post(
            f"{base}/v1/jams/{jam['id']}/transcripts",
            headers={"Authorization": f"Bearer {RUNTIME_SECRET}"},
            json={"speaker_actor_id": alice_id, "text": "Decision: keep roadmap unchanged.", "is_final": True},
        )
        await http.post(
            f"{base}/v1/jams/{jam['id']}/end",
            headers={"Authorization": f"Bearer {alice_tok}"},
            json={},
        )

        seen_tool_names: list[set[str]] = []

        def turn1(call: dict[str, Any]) -> Any:
            seen_tool_names.append({t.name for t in call["tools"]})
            return make_thinking_tool_use_response(
                [
                    ToolUseBlock(id="tu_edit", name="edit_page", input={"page_id": "pg_1", "body": "hack"}),
                    ToolUseBlock(id="tu_jam", name="start_jam", input={"channel_id": ch_id}),
                ]
            )

        def turn2(call: dict[str, Any]) -> Any:
            return make_text_response("Sync Summary Draft: keep roadmap unchanged.")

        fake = FakeProvider(scripts={"sug-guard": [turn1, turn2]})
        cfg = RuntimeConfig(
            awen_url=base,
            runtime_secret=RUNTIME_SECRET,
            default_model="fake/sug-guard",
            write_url="http://write.example.test",
        )
        providers = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(base, RUNTIME_SECRET) as client:
            delivery = await client.poll_trigger(ag_id, wait_secs=0)
            assert delivery["trigger"]["kind"] == "sync_ended"
            turn = await handle_trigger(
                client=client,
                providers=providers,
                config=cfg,
                actor=ag["actor"],
                delivery=delivery,
            )
            assert turn.outcome == "done"
            assert turn.send_mode == "draft"
            assert turn.created_draft_id and not turn.posted_message_id
            assert "edit_page" in turn.rejected_tools
            assert "start_jam" in turn.rejected_tools
            assert seen_tool_names
            assert seen_tool_names[0].isdisjoint(WRITE_MUTATING_TOOLS | {"start_jam"})
            assert "read_sync_transcript" in seen_tool_names[0]
            assert "read_page" in seen_tool_names[0]
            assert "create_draft" in seen_tool_names[0]


# --- End-to-end tests against real build/awen-server ---


@pytest.mark.asyncio
async def test_sync_mention_live_stt_produces_channel_answer_e2e(awen_server: RunningAwenServer) -> None:
    """Acceptance test: during a Sync with live STT, saying 'Scout, what was our Q3 churn?'
    produces a text answer from Scout in the channel."""
    base = awen_server.base_url
    async with httpx.AsyncClient() as http:
        boot = (
            await http.post(
                f"{base}/v1/auth/bootstrap",
                json={"slug": "sync-e2e", "workspace_name": "Sync E2E", "handle": "alice", "display_name": "Alice"},
            )
        ).json()
        ws_id = boot["workspace"]["id"]
        ch_id = boot["default_channel"]["id"]
        alice_id = boot["actor"]["id"]
        alice_tok = boot["token"]

        scout = (
            await http.post(
                f"{base}/v1/workspaces/{ws_id}/agents",
                headers={"Authorization": f"Bearer {alice_tok}"},
                json={
                    "handle": "scout",
                    "display_name": "Scout",
                    "model": "fake/sync-churn",
                    "send_mode": "direct",
                    "autonomy": "on_request",
                    "runtime": "hosted",
                    "instructions": "Answer team metrics questions concisely.",
                },
            )
        ).json()
        scout_id = scout["actor"]["id"]

        r = await http.post(
            f"{base}/v1/channels/{ch_id}/members",
            headers={"Authorization": f"Bearer {alice_tok}"},
            json={"actor_id": scout_id, "role": "member"},
        )
        assert r.status_code == 200

        # Start Sync and enable live transcription -> Scout appears in listening_agent_ids.
        jam_resp = (
            await http.post(
                f"{base}/v1/channels/{ch_id}/jams",
                headers={"Authorization": f"Bearer {alice_tok}"},
                json={"title": "Q3 Metrics Sync"},
            )
        ).json()
        jam_id = jam_resp["jam"]["id"]

        tr_on = await http.post(
            f"{base}/v1/runtime/jams/{jam_id}/transcribing",
            headers={"Authorization": f"Bearer {RUNTIME_SECRET}"},
            json={"transcribing": True},
        )
        assert tr_on.status_code == 200
        assert tr_on.json().get("listening_agent_ids") == [scout_id]

        # Interim segment does NOT trigger.
        r_int = await http.post(
            f"{base}/v1/jams/{jam_id}/transcripts",
            headers={"Authorization": f"Bearer {RUNTIME_SECRET}"},
            json={
                "speaker_actor_id": alice_id,
                "text": "Scout, what was our Q3 churn?",
                "start_ms": 1000,
                "end_ms": 2000,
                "is_final": False,
            },
        )
        assert r_int.status_code == 200

        # Final STT segment triggers Scout!
        r_fin = await http.post(
            f"{base}/v1/jams/{jam_id}/transcripts",
            headers={"Authorization": f"Bearer {RUNTIME_SECRET}"},
            json={
                "speaker_actor_id": alice_id,
                "text": "Scout, what was our Q3 churn?",
                "start_ms": 1000,
                "end_ms": 2500,
                "is_final": True,
            },
        )
        assert r_fin.status_code == 201

        captured_prompts: list[str] = []

        def turn1(call: dict[str, Any]) -> Any:
            captured_prompts.append(str(call["messages"][0]["content"]))
            return make_thinking_tool_use_response(
                [ToolUseBlock(id="tu_tr", name="read_sync_transcript", input={"jam_id": jam_id})]
            )

        def turn2(call: dict[str, Any]) -> Any:
            tool_msg = json.dumps(call["messages"][-1])
            assert "Q3 churn" in tool_msg
            return make_text_response("Q3 net churn was 2.1% (down from 2.8% in Q2).")

        fake = FakeProvider(scripts={"sync-churn": [turn1, turn2]})
        cfg = RuntimeConfig(awen_url=base, runtime_secret=RUNTIME_SECRET, default_model="fake/sync-churn")
        providers = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(base, RUNTIME_SECRET) as client:
            delivery = await client.poll_trigger(scout_id, wait_secs=0)
            assert delivery["trigger"] is not None
            assert delivery["trigger"]["kind"] == "sync_mention"
            assert delivery["trigger"]["jam_id"] == jam_id

            turn = await handle_trigger(
                client=client,
                providers=providers,
                config=cfg,
                actor=scout["actor"],
                delivery=delivery,
            )
            assert turn.outcome == "done"
            assert turn.ack_result == "done"
            assert "read_sync_transcript" in turn.tool_calls
            assert turn.posted_message_id

        # Verify Scout's answer was posted directly in the channel!
        msgs_resp = (
            await http.get(
                f"{base}/v1/channels/{ch_id}/messages",
                headers={"Authorization": f"Bearer {alice_tok}"},
            )
        ).json()
        scout_msgs = [m for m in msgs_resp["messages"] if m["author_id"] == scout_id]
        assert len(scout_msgs) == 1
        assert "2.1%" in scout_msgs[0]["body"]
        assert scout_msgs[0].get("thread_root_id", "") == ""
        assert captured_prompts and "Q3 churn" in captured_prompts[0]


@pytest.mark.asyncio
async def test_sync_ended_summary_direct_draft_suggest_and_budget_e2e(awen_server: RunningAwenServer) -> None:
    """Ending a Sync with final transcripts enqueues sync_ended for suggest/act agents,
    posts directly (act+direct) or as draft (act+draft, suggest), and enforces noise budget."""
    base = awen_server.base_url
    async with httpx.AsyncClient() as http:
        boot = (
            await http.post(
                f"{base}/v1/auth/bootstrap",
                json={"slug": "sync-end-e2e", "workspace_name": "Sync End E2E", "handle": "alice", "display_name": "Alice"},
            )
        ).json()
        ws_id = boot["workspace"]["id"]
        ch_id = boot["default_channel"]["id"]
        alice_id = boot["actor"]["id"]
        alice_tok = boot["token"]

        async def spawn(payload: dict[str, Any]) -> dict[str, Any]:
            r = await http.post(
                f"{base}/v1/workspaces/{ws_id}/agents",
                headers={"Authorization": f"Bearer {alice_tok}"},
                json=payload,
            )
            assert r.status_code == 201, r.text
            ag = r.json()
            rm = await http.post(
                f"{base}/v1/channels/{ch_id}/members",
                headers={"Authorization": f"Bearer {alice_tok}"},
                json={"actor_id": ag["actor"]["id"], "role": "member"},
            )
            assert rm.status_code == 200
            return ag

        ag_act_direct = await spawn({
            "handle": "actdirect",
            "display_name": "Act Direct",
            "model": "fake/summary",
            "autonomy": "act",
            "send_mode": "direct",
            "runtime": "hosted",
        })
        ag_act_draft = await spawn({
            "handle": "actdraft",
            "display_name": "Act Draft",
            "model": "fake/summary",
            "autonomy": "act",
            "send_mode": "draft",
            "runtime": "hosted",
        })
        ag_suggest = await spawn({
            "handle": "suggestbot",
            "display_name": "Suggest Bot",
            "model": "fake/summary",
            "autonomy": "suggest",
            "send_mode": "direct",  # Suggest autonomy must still submit a draft, never auto-post!
            "runtime": "hosted",
        })

        # Start Sync #1, add final transcript, end Sync #1.
        jam1 = (
            await http.post(
                f"{base}/v1/channels/{ch_id}/jams",
                headers={"Authorization": f"Bearer {alice_tok}"},
                json={"title": "Release Sync 1"},
            )
        ).json()["jam"]
        r = await http.post(
            f"{base}/v1/jams/{jam1['id']}/transcripts",
            headers={"Authorization": f"Bearer {RUNTIME_SECRET}"},
            json={
                "speaker_actor_id": alice_id,
                "text": "Decision: ship v2.1 Thursday. Action item: Alice to cut release branch.",
                "start_ms": 1000,
                "end_ms": 4000,
                "is_final": True,
            },
        )
        assert r.status_code == 201
        re = await http.post(
            f"{base}/v1/jams/{jam1['id']}/end",
            headers={"Authorization": f"Bearer {alice_tok}"},
            json={},
        )
        assert re.status_code == 200

        fake = FakeProvider(
            scripts={
                "summary": [
                    make_text_response(
                        "**Sync Summary**\n- **Decisions:** Ship v2.1 Thursday\n- **Action Items:** Alice to cut release branch"
                    )
                ]
            }
        )
        cfg = RuntimeConfig(awen_url=base, runtime_secret=RUNTIME_SECRET, default_model="fake/summary")
        providers = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(base, RUNTIME_SECRET) as client:
            # 1. act + direct -> posts summary message directly.
            d1 = await client.poll_trigger(ag_act_direct["actor"]["id"], wait_secs=0)
            assert d1["trigger"]["kind"] == "sync_ended"
            t1 = await handle_trigger(
                client=client, providers=providers, config=cfg, actor=ag_act_direct["actor"], delivery=d1
            )
            assert t1.outcome == "done" and t1.posted_message_id and not t1.created_draft_id

            # 2. act + draft -> creates pending summary draft.
            d2 = await client.poll_trigger(ag_act_draft["actor"]["id"], wait_secs=0)
            assert d2["trigger"]["kind"] == "sync_ended"
            t2 = await handle_trigger(
                client=client, providers=providers, config=cfg, actor=ag_act_draft["actor"], delivery=d2
            )
            assert t2.outcome == "done" and t2.created_draft_id and not t2.posted_message_id

            # 3. suggest (even with send_mode=direct) -> creates pending summary draft.
            d3 = await client.poll_trigger(ag_suggest["actor"]["id"], wait_secs=0)
            assert d3["trigger"]["kind"] == "sync_ended"
            t3 = await handle_trigger(
                client=client, providers=providers, config=cfg, actor=ag_suggest["actor"], delivery=d3
            )
            assert t3.outcome == "done" and t3.created_draft_id and not t3.posted_message_id

            # Start & end Sync #2 -> noise budget is 1 per agent per channel per day -> hits budget_exceeded!
            jam2 = (
                await http.post(
                    f"{base}/v1/channels/{ch_id}/jams",
                    headers={"Authorization": f"Bearer {alice_tok}"},
                    json={"title": "Release Sync 2"},
                )
            ).json()["jam"]
            await http.post(
                f"{base}/v1/jams/{jam2['id']}/transcripts",
                headers={"Authorization": f"Bearer {RUNTIME_SECRET}"},
                json={
                    "speaker_actor_id": alice_id,
                    "text": "Quick follow-up check.",
                    "start_ms": 1000,
                    "end_ms": 2000,
                    "is_final": True,
                },
            )
            await http.post(
                f"{base}/v1/jams/{jam2['id']}/end",
                headers={"Authorization": f"Bearer {alice_tok}"},
                json={},
            )

            d4 = await client.poll_trigger(ag_act_direct["actor"]["id"], wait_secs=0)
            assert d4["trigger"]["kind"] == "sync_ended"
            t4 = await handle_trigger(
                client=client, providers=providers, config=cfg, actor=ag_act_direct["actor"], delivery=d4
            )
            assert t4.outcome == "budget_exceeded"
            assert t4.ack_result == "done"


@pytest.mark.asyncio
async def test_mcp_wait_for_trigger_receives_sync_triggers_e2e(awen_server: RunningAwenServer) -> None:
    """External MCP agent receives sync_mention with jam_id, transcript_segment, and recent_transcripts."""
    if not AWEN_CLI_BIN.exists():
        pytest.skip(f"Missing CLI binary at {AWEN_CLI_BIN}; build with ./scripts/odin.sh build cli ...")

    base = awen_server.base_url
    async with httpx.AsyncClient() as http:
        boot = (
            await http.post(
                f"{base}/v1/auth/bootstrap",
                json={"slug": "mcp-sync-e2e", "workspace_name": "MCP Sync E2E", "handle": "alice", "display_name": "Alice"},
            )
        ).json()
        ws_id = boot["workspace"]["id"]
        ch_id = boot["default_channel"]["id"]
        alice_id = boot["actor"]["id"]
        alice_tok = boot["token"]

        ext = (
            await http.post(
                f"{base}/v1/workspaces/{ws_id}/agents",
                headers={"Authorization": f"Bearer {alice_tok}"},
                json={"handle": "extscout", "display_name": "Ext Scout", "runtime": "external"},
            )
        ).json()
        await http.post(
            f"{base}/v1/channels/{ch_id}/members",
            headers={"Authorization": f"Bearer {alice_tok}"},
            json={"actor_id": ext["actor"]["id"], "role": "member"},
        )

        jam = (
            await http.post(
                f"{base}/v1/channels/{ch_id}/jams",
                headers={"Authorization": f"Bearer {alice_tok}"},
                json={"title": "External MCP Sync"},
            )
        ).json()["jam"]

        await http.post(
            f"{base}/v1/jams/{jam['id']}/transcripts",
            headers={"Authorization": f"Bearer {RUNTIME_SECRET}"},
            json={
                "speaker_actor_id": alice_id,
                "text": "Ext Scout, can you check the build logs?",
                "start_ms": 500,
                "end_ms": 2000,
                "is_final": True,
            },
        )

    rpc_input = "\n".join(
        [
            json.dumps({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {"protocolVersion": "2024-11-05", "clientInfo": {"name": "TestMCP"}},
            }),
            json.dumps({
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {"name": "awen_wait_for_trigger", "arguments": {"wait_seconds": 0}},
            }),
        ]
    ) + "\n"

    proc = subprocess.run(
        [str(AWEN_CLI_BIN), "mcp"],
        input=rpc_input.encode("utf-8"),
        capture_output=True,
        env={**os.environ, "AWEN_URL": base, "AWEN_TOKEN": ext["token"]},
        timeout=15,
        check=True,
    )
    lines = [json.loads(line) for line in proc.stdout.decode("utf-8").splitlines() if line.strip()]
    wait_reply = next(obj for obj in lines if obj.get("id") == 2)
    assert not wait_reply["result"]["isError"]
    payload = json.loads(wait_reply["result"]["content"][0]["text"])
    assert payload["trigger"]["kind"] == "sync_mention"
    assert payload["trigger"]["jam_id"] == jam["id"]
    assert payload["context"]["jam"]["title"] == "External MCP Sync"
    assert "build logs" in payload["context"]["transcript_segment"]["text"]
    assert len(payload["context"]["recent_transcripts"]) == 1
