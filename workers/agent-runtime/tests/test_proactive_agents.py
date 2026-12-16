"""Proactive agent unit and end-to-end tests using the zero-cost `fake` provider only."""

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
from agent_runtime.config import DEFAULT_RELEVANCE_MODEL, RuntimeConfig
from agent_runtime.proactive import (
    is_active_human_back_and_forth,
    parse_relevance_response,
)
from agent_runtime.providers import FakeProvider, ProviderRegistry, ToolUseBlock
from agent_runtime.providers.fake_provider import (
    make_text_response,
    make_thinking_tool_use_response,
)
from agent_runtime.runner import handle_trigger
from agent_runtime.tools import build_exposed_tools

REPO_ROOT = Path(__file__).resolve().parents[3]
AWEN_SERVER_BIN = REPO_ROOT / "build" / "awen-server"
AWEN_CLI_BIN = REPO_ROOT / "build" / "awen"
RUNTIME_SECRET = "test_proactive_runtime_secret_998877"


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


class RunningProactiveServer:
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
def proactive_server() -> RunningProactiveServer:
    if not AWEN_SERVER_BIN.exists():
        pytest.skip(f"Missing server binary at {AWEN_SERVER_BIN}")
    port = _free_port()
    env = {
        **os.environ,
        "AWEN_HOST": "127.0.0.1",
        "AWEN_PORT": str(port),
        "AWEN_AUTH_MODE": "local",
        "AWEN_RUNTIME_SECRET": RUNTIME_SECRET,
        "AWEN_DISABLE_UNFURL_FETCH": "true",
        "AWEN_DATABASE_URL": "",
        "AWEN_PROACTIVE_DEBOUNCE_SECS": "1",
        "AWEN_PROACTIVE_NOISE_BUDGET": "2",
    }
    proc = subprocess.Popen(
        [str(AWEN_SERVER_BIN)],
        env=env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    srv = RunningProactiveServer(port, proc)
    deadline = time.monotonic() + 10.0
    ready = False
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"awen-server exited with code {proc.returncode}")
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
        raise RuntimeError("Timed out waiting for awen-server health")
    try:
        yield srv
    finally:
        srv.stop()


async def _bootstrap(http: httpx.AsyncClient, base_url: str, slug: str) -> dict[str, Any]:
    r = await http.post(
        f"{base_url}/v1/auth/bootstrap",
        json={"slug": slug, "workspace_name": slug, "handle": "alice", "display_name": "Alice"},
    )
    assert r.status_code == 201, r.text
    return r.json()


async def _create_channel(
    http: httpx.AsyncClient, base_url: str, ws_id: str, token: str, name: str
) -> dict[str, Any]:
    r = await http.post(
        f"{base_url}/v1/workspaces/{ws_id}/channels",
        headers={"Authorization": f"Bearer {token}"},
        json={"kind": "public", "name": name, "topic": f"{name} channel"},
    )
    assert r.status_code == 201, r.text
    return r.json()


async def _spawn_agent(
    http: httpx.AsyncClient, base_url: str, ws_id: str, token: str, payload: dict[str, Any]
) -> dict[str, Any]:
    r = await http.post(
        f"{base_url}/v1/workspaces/{ws_id}/agents",
        headers={"Authorization": f"Bearer {token}"},
        json=payload,
    )
    assert r.status_code == 201, r.text
    return r.json()


async def _add_member(
    http: httpx.AsyncClient, base_url: str, channel_id: str, token: str, actor_id: str
) -> None:
    r = await http.post(
        f"{base_url}/v1/channels/{channel_id}/members",
        headers={"Authorization": f"Bearer {token}"},
        json={"actor_id": actor_id, "role": "member"},
    )
    assert r.status_code == 200, r.text


async def _post_message(
    http: httpx.AsyncClient,
    base_url: str,
    channel_id: str,
    token: str,
    body: str,
    *,
    thread_root_id: str = "",
) -> dict[str, Any]:
    payload: dict[str, Any] = {"body": body}
    if thread_root_id:
        payload["thread_root_id"] = thread_root_id
    r = await http.post(
        f"{base_url}/v1/channels/{channel_id}/messages",
        headers={"Authorization": f"Bearer {token}"},
        json=payload,
    )
    assert r.status_code == 201, r.text
    return r.json()


# --- Unit tests ---


def test_relevance_parser_and_default_model() -> None:
    assert DEFAULT_RELEVANCE_MODEL == "anthropic/claude-haiku-5-5"
    assert parse_relevance_response('{"relevant": true, "reason": "Unanswered billing question"}') == (
        True,
        "Unanswered billing question",
    )
    assert parse_relevance_response('```json\n{"relevant": false, "reason": "Casual banter"}\n```') == (
        False,
        "Casual banter",
    )
    # Invalid / empty output fails closed (False).
    assert parse_relevance_response("not json at all")[0] is False
    assert parse_relevance_response("")[0] is False


def test_active_human_back_and_forth_detection() -> None:
    now = 1_765_900_000.0
    actors = {
        "act_alice": {"id": "act_alice", "kind": "human", "handle": "alice"},
        "act_bob": {"id": "act_bob", "kind": "human", "handle": "bob"},
        "agt_helper": {"id": "agt_helper", "kind": "agent", "handle": "helper"},
    }

    # Single unanswered human question 15s ago -> NOT a back-and-forth (agent may suggest).
    single = [{"id": "msg_1", "author_id": "act_alice", "body": "How do I export invoices?", "created_at": now - 15}]
    assert not is_active_human_back_and_forth(
        thread_root_id="msg_1",
        recent_messages=single,
        thread_messages=[],
        activity_messages=single,
        actors_by_id=actors,
        cooldown_secs=120.0,
        now_unix=now,
    )

    # Human thread reply within 120s -> active human back-and-forth -> SKIP.
    thread_replies = [
        {"id": "msg_2", "thread_root_id": "msg_1", "author_id": "act_bob", "body": "I'm checking!", "created_at": now - 30}
    ]
    assert is_active_human_back_and_forth(
        thread_root_id="msg_1",
        recent_messages=single,
        thread_messages=thread_replies,
        activity_messages=thread_replies,
        actors_by_id=actors,
        cooldown_secs=120.0,
        now_unix=now,
    )

    # Same thread, but last human reply was 5 minutes ago -> cooldown elapsed -> allowed.
    old_replies = [
        {"id": "msg_2", "thread_root_id": "msg_1", "author_id": "act_bob", "body": "Checked it", "created_at": now - 300}
    ]
    old_root = [{"id": "msg_1", "author_id": "act_alice", "body": "Question", "created_at": now - 400}]
    assert not is_active_human_back_and_forth(
        thread_root_id="msg_1",
        recent_messages=old_root,
        thread_messages=old_replies,
        activity_messages=old_replies,
        actors_by_id=actors,
        cooldown_secs=120.0,
        now_unix=now,
    )

    # Two distinct humans posting top-level within 120s -> active back-and-forth -> SKIP.
    unthreaded = [
        {"id": "msg_1", "author_id": "act_alice", "body": "Hey Bob", "created_at": now - 40},
        {"id": "msg_2", "author_id": "act_bob", "body": "Hey Alice!", "created_at": now - 10},
    ]
    assert is_active_human_back_and_forth(
        thread_root_id="",
        recent_messages=unthreaded,
        thread_messages=[],
        activity_messages=unthreaded,
        actors_by_id=actors,
        cooldown_secs=120.0,
        now_unix=now,
    )

    # Cooldown = 0 disables the check.
    assert not is_active_human_back_and_forth(
        thread_root_id="msg_1",
        recent_messages=single,
        thread_messages=thread_replies,
        activity_messages=thread_replies,
        actors_by_id=actors,
        cooldown_secs=0.0,
        now_unix=now,
    )


def test_suggest_mode_exposes_create_suggestion_and_withholds_reply_tools() -> None:
    specs = build_exposed_tools({"allowed_tools": None}, proactive_mode="suggest")
    names = {s.name for s in specs}
    assert "create_suggestion" in names
    assert "reply_in_thread" not in names
    assert "post_message" not in names
    assert "create_draft" not in names
    assert "start_jam" not in names

    # Opt-in start_jam is also withheld in suggest mode.
    jam_specs = build_exposed_tools(
        {"allowed_tools": ["read_messages", "start_jam"]},
        proactive_mode="suggest",
    )
    jam_names = {s.name for s in jam_specs}
    assert "start_jam" not in jam_names
    assert "read_messages" in jam_names
    assert "create_suggestion" in jam_names

    # An allowlist containing only reply tools still grants create_suggestion in suggest mode,
    # whereas an explicit empty allowlist [] grants no tools.
    reply_only = {
        s.name
        for s in build_exposed_tools({"allowed_tools": ["reply_in_thread"]}, proactive_mode="suggest")
    }
    assert reply_only == {"create_suggestion"}
    assert build_exposed_tools({"allowed_tools": []}, proactive_mode="suggest") == []


@pytest.mark.asyncio
async def test_proactive_autonomy_api_error_fails_closed() -> None:
    class _FailingAutonomyClient:
        def __init__(self) -> None:
            self.acked: list[tuple[str, str, str]] = []

        async def get_profile(self, agent_id: str) -> dict[str, Any]:
            return {
                "enabled": True,
                "runtime": "hosted",
                "autonomy": "act",
                "send_mode": "direct",
                "model": "fake/should-not-run",
            }

        async def get_channel_autonomy(self, agent_id: str, channel_id: str) -> dict[str, Any]:
            raise RuntimeError("autonomy endpoint unavailable")

        async def ack_trigger(self, agent_id: str, trigger_id: str, result: str) -> None:
            self.acked.append((agent_id, trigger_id, result))

        async def set_status(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {}

    fake = FakeProvider(
        scripts={
            "rel-never": [make_text_response(json.dumps({"relevant": True, "reason": "yes"}))],
            "should-not-run": [make_text_response("MUST NOT RUN")],
        }
    )
    cfg = RuntimeConfig(
        awen_url="http://127.0.0.1:1",
        runtime_secret=RUNTIME_SECRET,
        relevance_model="fake/rel-never",
        retry_base_delay_secs=0.0,
    )
    registry = ProviderRegistry(cfg, overrides={"fake": fake})
    client = _FailingAutonomyClient()
    delivery = {
        "trigger": {
            "id": "trg_fail_closed",
            "kind": "channel_activity",
            "agent_actor_id": "agt_1",
            "workspace_id": "ws_1",
            "channel_id": "ch_1",
        },
        "context": {
            "channel_id": "ch_1",
            "channel_name": "general",
            "effective_autonomy": "",
        },
    }

    res = await handle_trigger(
        client=client,  # type: ignore[arg-type]
        providers=registry,
        config=cfg,
        actor={"id": "agt_1", "workspace_id": "ws_1", "handle": "helper"},
        delivery=delivery,
    )
    assert res.outcome == "skipped"
    assert res.ack_result == "done"
    assert client.acked == [("agt_1", "trg_fail_closed", "done")]
    assert len(fake.calls) == 0


# --- End-to-end tests against real build/awen-server with FakeProvider ---


@pytest.mark.asyncio
async def test_proactive_relevance_no_posts_nothing_and_skips_main_model(
    proactive_server: RunningProactiveServer,
) -> None:
    async with httpx.AsyncClient(timeout=10.0) as http:
        boot = await _bootstrap(http, proactive_server.base_url, "rel-no")
        ws_id = boot["workspace"]["id"]
        ch_id = boot["default_channel"]["id"]
        tok = boot["token"]

        agent = await _spawn_agent(
            http,
            proactive_server.base_url,
            ws_id,
            tok,
            {
                "handle": "helper",
                "display_name": "Helper",
                "autonomy": "suggest",
                "send_mode": "direct",
                "model": "fake/main-should-not-run",
                "runtime": "hosted",
            },
        )
        await _add_member(http, proactive_server.base_url, ch_id, tok, agent["actor"]["id"])
        await _post_message(http, proactive_server.base_url, ch_id, tok, "Good morning everyone!")

        fake = FakeProvider(
            scripts={
                "rel-no": [
                    make_text_response(json.dumps({"relevant": False, "reason": "Casual greeting"})),
                ],
                "main-should-not-run": [
                    make_text_response("SHOULD NOT BE CALLED"),
                ],
            }
        )
        cfg = RuntimeConfig(
            awen_url=proactive_server.base_url,
            runtime_secret=RUNTIME_SECRET,
            relevance_model="fake/rel-no",
            active_thread_cooldown_secs=120.0,
            retry_base_delay_secs=0.0,
        )
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(proactive_server.base_url, RUNTIME_SECRET) as rt_client:
            delivery = await rt_client.poll_trigger(agent["actor"]["id"], wait_secs=4)
            assert delivery.get("trigger") is not None
            assert delivery["trigger"]["kind"] == "channel_activity"

            res = await handle_trigger(
                client=rt_client,
                providers=registry,
                config=cfg,
                actor=agent["actor"],
                delivery=delivery,
            )

            assert res.outcome == "skipped_irrelevant"
            assert res.ack_result == "done"
            assert res.relevance_relevant is False
            assert "greeting" in res.relevance_reason.lower()
            assert res.created_suggestion_id == ""
            assert res.posted_message_id == ""
            # Only the cheap relevance model was called — never the main model!
            assert len(fake.calls) == 1
            assert fake.calls[0].model == "rel-no"

            # Verify no suggestions or agent replies were created.
            sugs = (
                await http.get(
                    f"{proactive_server.base_url}/v1/channels/{ch_id}/suggestions",
                    headers={"Authorization": f"Bearer {tok}"},
                )
            ).json()["suggestions"]
            assert sugs == []


@pytest.mark.asyncio
async def test_proactive_suggest_creates_suggestion_and_accept_triggers_followup_turn(
    proactive_server: RunningProactiveServer,
) -> None:
    async with httpx.AsyncClient(timeout=10.0) as http:
        boot = await _bootstrap(http, proactive_server.base_url, "suggest-flow")
        ws_id = boot["workspace"]["id"]
        general_id = boot["default_channel"]["id"]
        tok = boot["token"]
        support_ch = await _create_channel(http, proactive_server.base_url, ws_id, tok, "support")
        support_id = support_ch["id"]

        # Profile default is on_request; per-channel override enables suggest ONLY in #support!
        agent = await _spawn_agent(
            http,
            proactive_server.base_url,
            ws_id,
            tok,
            {
                "handle": "triage",
                "display_name": "Triage",
                "autonomy": "on_request",
                "send_mode": "direct",
                "model": "fake/triage-main",
                "runtime": "hosted",
            },
        )
        agent_id = agent["actor"]["id"]
        await _add_member(http, proactive_server.base_url, general_id, tok, agent_id)
        await _add_member(http, proactive_server.base_url, support_id, tok, agent_id)

        ov_resp = await http.put(
            f"{proactive_server.base_url}/v1/agents/{agent_id}/channels/{support_id}/autonomy",
            headers={"Authorization": f"Bearer {tok}"},
            json={"autonomy": "suggest"},
        )
        assert ov_resp.status_code == 200, ov_resp.text
        assert ov_resp.json()["effective_autonomy"] == "suggest"

        # Post in #general (on_request -> must NOT trigger) AND in #support (suggest -> triggers!).
        await _post_message(http, proactive_server.base_url, general_id, tok, "General chatter")
        question = await _post_message(
            http,
            proactive_server.base_url,
            support_id,
            tok,
            "Customer asks: how do I export monthly invoices?",
        )

        fake = FakeProvider(
            scripts={
                "rel-yes": [
                    make_text_response(json.dumps({"relevant": True, "reason": "Unanswered customer question"})),
                ],
                "triage-main": [
                    # Suggest turn: calls create_suggestion tool.
                    make_thinking_tool_use_response(
                        [
                            ToolUseBlock(
                                id="tu_sug_1",
                                name="create_suggestion",
                                input={
                                    "channel_id": support_id,
                                    "thread_root_id": question["id"],
                                    "summary": "Draft an invoice export answer",
                                    "proposed_action": "Reply with CSV invoice export steps in Billing Settings.",
                                },
                            )
                        ],
                        thinking_text="I should propose drafting the invoice export guide.",
                    ),
                    make_text_response("Suggestion created."),
                    # Follow-up turn after human clicks Accept (`suggestion_accepted`).
                    lambda call: make_text_response(
                        "To export monthly invoices, open Billing Settings -> Invoices -> Export CSV."
                        if "CSV invoice export steps" in str(call["messages"][0])
                        else "Missing proposed action!"
                    ),
                ],
            }
        )
        cfg = RuntimeConfig(
            awen_url=proactive_server.base_url,
            runtime_secret=RUNTIME_SECRET,
            relevance_model="fake/rel-yes",
            active_thread_cooldown_secs=120.0,
            retry_base_delay_secs=0.0,
        )
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(proactive_server.base_url, RUNTIME_SECRET) as rt_client:
            delivery = await rt_client.poll_trigger(agent_id, wait_secs=4)
            assert delivery.get("trigger") is not None
            assert delivery["trigger"]["kind"] == "channel_activity"
            assert delivery["trigger"]["channel_id"] == support_id

            sug_turn = await handle_trigger(
                client=rt_client,
                providers=registry,
                config=cfg,
                actor=agent["actor"],
                delivery=delivery,
            )
            assert sug_turn.outcome == "done"
            assert sug_turn.ack_result == "done"
            assert sug_turn.relevance_relevant is True
            assert sug_turn.created_suggestion_id != ""
            assert sug_turn.posted_message_id == ""

            # Verify no direct reply was posted in suggest mode, and suggestion is pending.
            replies = (
                await http.get(
                    f"{proactive_server.base_url}/v1/channels/{support_id}/messages",
                    headers={"Authorization": f"Bearer {tok}"},
                    params={"thread_root_id": question["id"]},
                )
            ).json()["messages"]
            assert replies == []

            sugs = (
                await http.get(
                    f"{proactive_server.base_url}/v1/channels/{support_id}/suggestions",
                    headers={"Authorization": f"Bearer {tok}"},
                )
            ).json()["suggestions"]
            assert len(sugs) == 1
            sug_id = sugs[0]["id"]
            assert sug_id == sug_turn.created_suggestion_id

            # Human clicks Accept -> enqueues `suggestion_accepted` trigger.
            acc = await http.post(
                f"{proactive_server.base_url}/v1/suggestions/{sug_id}/accept",
                headers={"Authorization": f"Bearer {tok}"},
                json={},
            )
            assert acc.status_code == 200, acc.text

            acc_delivery = await rt_client.poll_trigger(agent_id, wait_secs=2)
            assert acc_delivery.get("trigger") is not None
            assert acc_delivery["trigger"]["kind"] == "suggestion_accepted"
            assert acc_delivery["context"]["prompt"] == "Reply with CSV invoice export steps in Billing Settings."

            followup_turn = await handle_trigger(
                client=rt_client,
                providers=registry,
                config=cfg,
                actor=agent["actor"],
                delivery=acc_delivery,
            )
            assert followup_turn.outcome == "done"
            assert followup_turn.ack_result == "done"
            assert followup_turn.posted_message_id != ""

            # Verify the follow-up reply landed in the customer's thread!
            replies_after = (
                await http.get(
                    f"{proactive_server.base_url}/v1/channels/{support_id}/messages",
                    headers={"Authorization": f"Bearer {tok}"},
                    params={"thread_root_id": question["id"]},
                )
            ).json()["messages"]
            assert len(replies_after) == 1
            assert "Export CSV" in replies_after[0]["body"]


@pytest.mark.asyncio
async def test_proactive_dismiss_suppresses_further_suggestions_in_thread(
    proactive_server: RunningProactiveServer,
) -> None:
    async with httpx.AsyncClient(timeout=10.0) as http:
        boot = await _bootstrap(http, proactive_server.base_url, "dismiss-sup")
        ws_id = boot["workspace"]["id"]
        ch_id = boot["default_channel"]["id"]
        tok = boot["token"]

        agent = await _spawn_agent(
            http,
            proactive_server.base_url,
            ws_id,
            tok,
            {
                "handle": "suggester",
                "display_name": "Suggester",
                "autonomy": "suggest",
                "model": "fake/sug-dismiss",
                "runtime": "hosted",
            },
        )
        agent_id = agent["actor"]["id"]
        await _add_member(http, proactive_server.base_url, ch_id, tok, agent_id)

        root = await _post_message(http, proactive_server.base_url, ch_id, tok, "Should we update the release notes?")

        fake = FakeProvider(
            scripts={
                "rel-yes": [make_text_response(json.dumps({"relevant": True, "reason": "Can draft notes"}))],
                "sug-dismiss": [
                    make_thinking_tool_use_response(
                        [
                            ToolUseBlock(
                                id="tu_1",
                                name="create_suggestion",
                                input={
                                    "channel_id": ch_id,
                                    "thread_root_id": root["id"],
                                    "summary": "Draft release notes",
                                    "proposed_action": "Write release notes for v1.2",
                                },
                            )
                        ]
                    ),
                    make_text_response("Done."),
                ],
            }
        )
        cfg = RuntimeConfig(
            awen_url=proactive_server.base_url,
            runtime_secret=RUNTIME_SECRET,
            relevance_model="fake/rel-yes",
            active_thread_cooldown_secs=0.0,
            retry_base_delay_secs=0.0,
        )
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(proactive_server.base_url, RUNTIME_SECRET) as rt_client:
            delivery = await rt_client.poll_trigger(agent_id, wait_secs=4)
            assert delivery.get("trigger") is not None
            turn1 = await handle_trigger(
                client=rt_client, providers=registry, config=cfg, actor=agent["actor"], delivery=delivery
            )
            assert turn1.created_suggestion_id != ""

            # Human dismisses the suggestion.
            dis = await http.post(
                f"{proactive_server.base_url}/v1/suggestions/{turn1.created_suggestion_id}/dismiss",
                headers={"Authorization": f"Bearer {tok}"},
                json={},
            )
            assert dis.status_code == 200

            # Another message in the same dismissed thread produces NO new channel_activity trigger!
            await _post_message(
                http,
                proactive_server.base_url,
                ch_id,
                tok,
                "Let's wait until Friday for release notes.",
                thread_root_id=root["id"],
            )
            delivery2 = await rt_client.poll_trigger(agent_id, wait_secs=2)
            assert delivery2.get("trigger") is None


@pytest.mark.asyncio
async def test_proactive_act_mode_replies_respects_send_mode_and_noise_budget(
    proactive_server: RunningProactiveServer,
) -> None:
    async with httpx.AsyncClient(timeout=10.0) as http:
        boot = await _bootstrap(http, proactive_server.base_url, "act-mode")
        ws_id = boot["workspace"]["id"]
        ch_id = boot["default_channel"]["id"]
        tok = boot["token"]

        # 1. Direct act-mode agent (noise budget on server fixture = 2).
        direct_ag = await _spawn_agent(
            http,
            proactive_server.base_url,
            ws_id,
            tok,
            {
                "handle": "actor_direct",
                "display_name": "Actor Direct",
                "autonomy": "act",
                "send_mode": "direct",
                "model": "fake/act-reply",
                "runtime": "hosted",
            },
        )
        # 2. Draft act-mode agent.
        draft_ag = await _spawn_agent(
            http,
            proactive_server.base_url,
            ws_id,
            tok,
            {
                "handle": "actor_draft",
                "display_name": "Actor Draft",
                "autonomy": "act",
                "send_mode": "draft",
                "model": "fake/act-draft",
                "runtime": "hosted",
            },
        )
        # 3. on_request agent (must NEVER get channel_activity).
        quiet_ag = await _spawn_agent(
            http,
            proactive_server.base_url,
            ws_id,
            tok,
            {
                "handle": "quiet_agent",
                "display_name": "Quiet Agent",
                "autonomy": "on_request",
                "model": "fake/never-called",
                "runtime": "hosted",
            },
        )
        for ag in (direct_ag, draft_ag, quiet_ag):
            await _add_member(http, proactive_server.base_url, ch_id, tok, ag["actor"]["id"])

        fake = FakeProvider(
            scripts={
                "rel-yes": [
                    make_text_response(json.dumps({"relevant": True, "reason": "Helpful"})),
                ],
                "act-reply": [
                    make_text_response("Proactive direct answer."),
                ],
                "act-draft": [
                    make_text_response("Proactive draft answer."),
                ],
            }
        )
        cfg = RuntimeConfig(
            awen_url=proactive_server.base_url,
            runtime_secret=RUNTIME_SECRET,
            relevance_model="fake/rel-yes",
            active_thread_cooldown_secs=0.0,
            retry_base_delay_secs=0.0,
        )
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(proactive_server.base_url, RUNTIME_SECRET) as rt_client:
            # Question 1 -> direct_ag replies directly, draft_ag creates draft, quiet_ag gets nothing.
            q1 = await _post_message(http, proactive_server.base_url, ch_id, tok, "Question 1: what port is Postgres on?")
            d_direct1 = await rt_client.poll_trigger(direct_ag["actor"]["id"], wait_secs=4)
            d_draft1 = await rt_client.poll_trigger(draft_ag["actor"]["id"], wait_secs=2)
            d_quiet1 = await rt_client.poll_trigger(quiet_ag["actor"]["id"], wait_secs=1)

            assert d_direct1.get("trigger") is not None and d_direct1["trigger"]["kind"] == "channel_activity"
            assert d_draft1.get("trigger") is not None and d_draft1["trigger"]["kind"] == "channel_activity"
            assert d_quiet1.get("trigger") is None  # on_request never proactive!

            t_direct1 = await handle_trigger(
                client=rt_client, providers=registry, config=cfg, actor=direct_ag["actor"], delivery=d_direct1
            )
            t_draft1 = await handle_trigger(
                client=rt_client, providers=registry, config=cfg, actor=draft_ag["actor"], delivery=d_draft1
            )
            assert t_direct1.outcome == "done" and t_direct1.posted_message_id != ""
            assert t_draft1.outcome == "done" and t_draft1.created_draft_id != "" and t_draft1.posted_message_id == ""

            # Verify draft exists on server.
            drafts = (
                await http.get(
                    f"{proactive_server.base_url}/v1/channels/{ch_id}/drafts",
                    headers={"Authorization": f"Bearer {tok}"},
                )
            ).json()["drafts"]
            assert any(d["id"] == t_draft1.created_draft_id for d in drafts)

            # Question 2 -> uses 2nd (final) noise budget slot for direct_ag!
            await _post_message(http, proactive_server.base_url, ch_id, tok, "Question 2: where are deploy docs?")
            d_direct2 = await rt_client.poll_trigger(direct_ag["actor"]["id"], wait_secs=4)
            assert d_direct2.get("trigger") is not None
            t_direct2 = await handle_trigger(
                client=rt_client, providers=registry, config=cfg, actor=direct_ag["actor"], delivery=d_direct2
            )
            assert t_direct2.outcome == "done" and t_direct2.posted_message_id != ""

            # Question 3 -> noise budget (2) is now exhausted for direct_ag in ch_id!
            await _post_message(http, proactive_server.base_url, ch_id, tok, "Question 3: should be suppressed by noise budget")
            d_direct3 = await rt_client.poll_trigger(direct_ag["actor"]["id"], wait_secs=2)
            assert d_direct3.get("trigger") is None

            # Even a direct proactive post attempt is rejected by server with 429!
            with pytest.raises(Exception) as exc_info:
                await rt_client.post_message(
                    direct_ag["actor"]["id"],
                    ch_id,
                    "Trying to exceed budget",
                    proactive=True,
                )
            assert "429" in str(exc_info.value)


@pytest.mark.asyncio
async def test_proactive_skips_active_human_back_and_forth_within_cooldown(
    proactive_server: RunningProactiveServer,
) -> None:
    async with httpx.AsyncClient(timeout=10.0) as http:
        boot = await _bootstrap(http, proactive_server.base_url, "active-thread")
        ws_id = boot["workspace"]["id"]
        ch_id = boot["default_channel"]["id"]
        tok = boot["token"]

        agent = await _spawn_agent(
            http,
            proactive_server.base_url,
            ws_id,
            tok,
            {
                "handle": "polite",
                "display_name": "Polite",
                "autonomy": "act",
                "send_mode": "direct",
                "model": "fake/should-not-run",
                "runtime": "hosted",
            },
        )
        agent_id = agent["actor"]["id"]
        await _add_member(http, proactive_server.base_url, ch_id, tok, agent_id)

        # Human starts a thread AND posts a follow-up reply in the thread within seconds (active back-and-forth).
        root = await _post_message(http, proactive_server.base_url, ch_id, tok, "Let's debug this deploy issue")
        await _post_message(
            http,
            proactive_server.base_url,
            ch_id,
            tok,
            "Looking at logs right now",
            thread_root_id=root["id"],
        )

        fake = FakeProvider(
            scripts={
                "rel-never": [make_text_response(json.dumps({"relevant": True, "reason": "yes"}))],
                "should-not-run": [make_text_response("SHOULD NOT INTERRUPT")],
            }
        )
        cfg = RuntimeConfig(
            awen_url=proactive_server.base_url,
            runtime_secret=RUNTIME_SECRET,
            relevance_model="fake/rel-never",
            active_thread_cooldown_secs=120.0,
            retry_base_delay_secs=0.0,
        )
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(proactive_server.base_url, RUNTIME_SECRET) as rt_client:
            delivery = await rt_client.poll_trigger(agent_id, wait_secs=4)
            assert delivery.get("trigger") is not None
            assert delivery["trigger"]["kind"] == "channel_activity"

            res = await handle_trigger(
                client=rt_client,
                providers=registry,
                config=cfg,
                actor=agent["actor"],
                delivery=delivery,
            )
            assert res.outcome == "skipped_active_thread"
            assert res.ack_result == "done"
            assert res.posted_message_id == ""
            assert len(fake.calls) == 0  # Neither relevance nor main model called!


@pytest.mark.asyncio
async def test_proactive_cli_and_mcp_create_suggestion_e2e(
    proactive_server: RunningProactiveServer,
) -> None:
    if not AWEN_CLI_BIN.exists():
        pytest.skip(f"Missing CLI binary at {AWEN_CLI_BIN}")

    async with httpx.AsyncClient(timeout=10.0) as http:
        boot = await _bootstrap(http, proactive_server.base_url, "cli-mcp-sug")
        ws_id = boot["workspace"]["id"]
        ch_id = boot["default_channel"]["id"]
        human_tok = boot["token"]

        agent = await _spawn_agent(
            http,
            proactive_server.base_url,
            ws_id,
            human_tok,
            {
                "handle": "ext_sug",
                "display_name": "External Suggester",
                "autonomy": "on_request",
                "runtime": "external",
            },
        )
        agent_id = agent["actor"]["id"]
        agent_tok = agent["token"]
        await _add_member(http, proactive_server.base_url, ch_id, human_tok, agent_id)

        def _run_cli(token: str, *cli_args: str) -> dict[str, Any]:
            env = {**os.environ, "AWEN_URL": proactive_server.base_url, "AWEN_TOKEN": token}
            proc = subprocess.run(
                [str(AWEN_CLI_BIN), *cli_args],
                env=env,
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            assert proc.returncode == 0, f"CLI failed ({proc.returncode}): stdout={proc.stdout} stderr={proc.stderr}"
            return json.loads(proc.stdout)

        # 1. CLI sets per-channel autonomy override to "suggest" and reads it back.
        set_out = _run_cli(human_tok, "agents", "autonomy", "set", agent_id, ch_id, "suggest")
        assert set_out["effective_autonomy"] == "suggest"
        get_out = _run_cli(human_tok, "agents", "autonomy", "get", agent_id, ch_id)
        assert get_out["override"] == "suggest"

        # 2. External agent calls `awen_create_suggestion` over stdio MCP.
        mcp_env = {**os.environ, "AWEN_URL": proactive_server.base_url, "AWEN_TOKEN": agent_tok}
        mcp_requests = "\n".join(
            [
                json.dumps(
                    {
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "initialize",
                        "params": {
                            "protocolVersion": "2024-11-05",
                            "capabilities": {},
                            "clientInfo": {"name": "TestMCP", "version": "1.0"},
                        },
                    }
                ),
                json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}),
                json.dumps(
                    {
                        "jsonrpc": "2.0",
                        "id": 3,
                        "method": "tools/call",
                        "params": {
                            "name": "awen_create_suggestion",
                            "arguments": {
                                "channel_id": ch_id,
                                "summary": "Summarize recent messages",
                                "proposed_action": "Post a 3-bullet summary in #general",
                            },
                        },
                    }
                ),
            ]
        ) + "\n"
        mcp_proc = subprocess.run(
            [str(AWEN_CLI_BIN), "mcp"],
            input=mcp_requests,
            env=mcp_env,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        assert mcp_proc.returncode == 0, mcp_proc.stderr
        responses = {json.loads(line)["id"]: json.loads(line) for line in mcp_proc.stdout.strip().splitlines()}
        tool_names = {t["name"] for t in responses[2]["result"]["tools"]}
        assert "awen_create_suggestion" in tool_names
        assert responses[3]["result"]["isError"] is False
        created_sug = json.loads(responses[3]["result"]["content"][0]["text"])
        sug_id = created_sug["id"]
        assert created_sug["state"] == "pending"

        # 3. CLI lists and accepts the suggestion.
        listed = _run_cli(human_tok, "suggestions", "list", ch_id)
        assert len(listed["suggestions"]) == 1 and listed["suggestions"][0]["id"] == sug_id
        accepted = _run_cli(human_tok, "suggestions", "accept", sug_id)
        assert accepted["suggestion"]["state"] == "accepted"
        assert accepted["trigger"]["kind"] == "suggestion_accepted"

        # 4. CLI clears per-channel autonomy override.
        cleared = _run_cli(human_tok, "agents", "autonomy", "clear", agent_id, ch_id)
        assert cleared["effective_autonomy"] == "on_request"

