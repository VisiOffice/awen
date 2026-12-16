"""End-to-end tests running the Python worker against a real `build/awen-server` binary."""

from __future__ import annotations

import asyncio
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
from agent_runtime.providers import (
    FakeProvider,
    ProviderRegistry,
    ToolUseBlock,
    TransientProviderError,
)
from agent_runtime.providers.fake_provider import (
    make_refusal_response,
    make_text_response,
    make_thinking_tool_use_response,
)
from agent_runtime.runner import handle_trigger
from agent_runtime.worker import AgentRuntimeWorker

REPO_ROOT = Path(__file__).resolve().parents[3]
AWEN_SERVER_BIN = REPO_ROOT / "build" / "awen-server"
RUNTIME_SECRET = "test_runtime_secret_for_pytest_e2e_12345"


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


async def _bootstrap_workspace(http: httpx.AsyncClient, base_url: str, slug: str = "acme") -> dict[str, Any]:
    r = await http.post(
        f"{base_url}/v1/auth/bootstrap",
        json={"slug": slug, "workspace_name": "Acme", "handle": "alice", "display_name": "Alice"},
    )
    assert r.status_code == 201, r.text
    return r.json()


async def _spawn_agent(
    http: httpx.AsyncClient,
    base_url: str,
    ws_id: str,
    human_token: str,
    payload: dict[str, Any],
) -> dict[str, Any]:
    r = await http.post(
        f"{base_url}/v1/workspaces/{ws_id}/agents",
        headers={"Authorization": f"Bearer {human_token}"},
        json=payload,
    )
    assert r.status_code == 201, r.text
    return r.json()


async def _add_member(
    http: httpx.AsyncClient,
    base_url: str,
    channel_id: str,
    human_token: str,
    actor_id: str,
) -> None:
    r = await http.post(
        f"{base_url}/v1/channels/{channel_id}/members",
        headers={"Authorization": f"Bearer {human_token}"},
        json={"actor_id": actor_id, "role": "member"},
    )
    assert r.status_code == 200, r.text


async def _post_human_message(
    http: httpx.AsyncClient,
    base_url: str,
    channel_id: str,
    human_token: str,
    body: str,
    *,
    thread_root_id: str = "",
) -> dict[str, Any]:
    payload: dict[str, Any] = {"body": body}
    if thread_root_id:
        payload["thread_root_id"] = thread_root_id
    r = await http.post(
        f"{base_url}/v1/channels/{channel_id}/messages",
        headers={"Authorization": f"Bearer {human_token}"},
        json=payload,
    )
    assert r.status_code == 201, r.text
    return r.json()


@pytest.mark.asyncio
async def test_e2e_tool_loop_search_direct_reply_thinking_and_audit(awen_server: RunningAwenServer) -> None:
    async with httpx.AsyncClient(timeout=10.0) as http:
        boot = await _bootstrap_workspace(http, awen_server.base_url, slug="direct-co")
        ws_id = boot["workspace"]["id"]
        ch_id = boot["default_channel"]["id"]
        human_tok = boot["token"]

        # Seed a message about pricing so `search` finds it.
        seed = await _post_human_message(
            http,
            awen_server.base_url,
            ch_id,
            human_tok,
            "Decision: Pro tier pricing is $29/seat/month.",
        )

        # Spawn @scout with send_mode="direct" and model="fake/search-pricing".
        scout = await _spawn_agent(
            http,
            awen_server.base_url,
            ws_id,
            human_tok,
            {
                "handle": "scout",
                "display_name": "Scout",
                "instructions": "Search workspace history before answering pricing questions.",
                "model": "fake/search-pricing",
                "send_mode": "direct",
                "runtime": "hosted",
                "enabled": True,
            },
        )
        await _add_member(http, awen_server.base_url, ch_id, human_tok, scout["actor"]["id"])

        # Alice @mentions @scout.
        mention = await _post_human_message(
            http,
            awen_server.base_url,
            ch_id,
            human_tok,
            "@scout what did we decide about pricing?",
        )

        fake = FakeProvider(
            scripts={
                "search-pricing": [
                    # Turn 1: thinking block + TWO tool calls (search + react) in one turn.
                    make_thinking_tool_use_response(
                        [
                            ToolUseBlock(id="tu_search", name="search", input={"query": "pricing"}),
                            ToolUseBlock(id="tu_react", name="react", input={"message_id": mention["id"], "emoji": "eyes"}),
                        ],
                        thinking_text="I should search for pricing decisions and acknowledge the message.",
                    ),
                    # Turn 2: inspect tool results and answer.
                    lambda call: make_text_response(
                        "We decided Pro tier pricing is $29/seat/month."
                        if "$29/seat/month" in str(call["messages"][-1])
                        else "Pricing not found."
                    ),
                ]
            }
        )

        cfg = RuntimeConfig(
            awen_url=awen_server.base_url,
            runtime_secret=RUNTIME_SECRET,
            poll_wait_secs=1,
            retry_base_delay_secs=0.0,
        )
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(awen_server.base_url, RUNTIME_SECRET) as rt_client:
            delivery = await rt_client.poll_trigger(scout["actor"]["id"], wait_secs=1)
            assert delivery.get("trigger") is not None

            turn = await handle_trigger(
                client=rt_client,
                providers=registry,
                config=cfg,
                actor=scout["actor"],
                delivery=delivery,
            )

            assert turn.outcome == "done"
            assert turn.ack_result == "done"
            assert turn.iterations == 2
            assert turn.tool_calls == ["search", "react"]
            assert turn.rejected_tools == []
            assert turn.posted_message_id != ""

            # Verify prompt caching invariant: system prompt + tools identical across iterations.
            assert len(fake.calls) == 2
            assert fake.calls[0].system_prompt == fake.calls[1].system_prompt
            assert fake.calls[0].tools == fake.calls[1].tools

            # Verify assistant content preserved AS-IS (including thinking block) AND
            # BOTH tool_result blocks returned in ONE user message with matching IDs.
            second_msgs = fake.calls[1].messages
            assert second_msgs[1]["role"] == "assistant"
            assert any(b.get("type") == "thinking" for b in second_msgs[1]["content"])
            assert second_msgs[2]["role"] == "user"
            tr_blocks = second_msgs[2]["content"]
            assert len(tr_blocks) == 2
            assert [b["tool_use_id"] for b in tr_blocks] == ["tu_search", "tu_react"]
            assert all("is_error" not in b for b in tr_blocks)

            # Verify threaded reply was actually posted on awen-server as @scout.
            replies_resp = await http.get(
                f"{awen_server.base_url}/v1/channels/{ch_id}/messages",
                headers={"Authorization": f"Bearer {human_tok}"},
                params={"thread_root_id": mention["id"]},
            )
            assert replies_resp.status_code == 200
            replies = replies_resp.json()["messages"]
            assert len(replies) == 1
            assert replies[0]["author_id"] == scout["actor"]["id"]
            assert "$29/seat/month" in replies[0]["body"]

            # Verify agent status returned to idle (no active statuses remaining).
            st_resp = await http.get(
                f"{awen_server.base_url}/v1/channels/{ch_id}/agent-statuses",
                headers={"Authorization": f"Bearer {human_tok}"},
            )
            assert st_resp.status_code == 200
            assert st_resp.json()["statuses"] == []

            # Verify audit log recorded "via hosted runtime".
            aud_resp = await http.get(
                f"{awen_server.base_url}/v1/workspaces/{ws_id}/audit-logs",
                headers={"Authorization": f"Bearer {human_tok}"},
            )
            assert aud_resp.status_code == 200
            entries = aud_resp.json()["audit_logs"]
            assert any(
                e["actor_id"] == scout["actor"]["id"]
                and e["action"] == "message.created"
                and e["target_id"] == turn.posted_message_id
                and "via hosted runtime" in e["detail"]
                for e in entries
            )

            # Trigger is acked done: re-polling returns no pending trigger.
            empty = await rt_client.poll_trigger(scout["actor"]["id"], wait_secs=0)
            assert empty.get("trigger") is None


@pytest.mark.asyncio
async def test_e2e_draft_mode_and_disallowed_tool_rejection(awen_server: RunningAwenServer) -> None:
    async with httpx.AsyncClient(timeout=10.0) as http:
        boot = await _bootstrap_workspace(http, awen_server.base_url, slug="draft-co")
        ws_id = boot["workspace"]["id"]
        ch_id = boot["default_channel"]["id"]
        human_tok = boot["token"]

        # Spawn @drafter with send_mode="draft" and default allowed_tools (excludes post_message & start_jam).
        drafter = await _spawn_agent(
            http,
            awen_server.base_url,
            ws_id,
            human_tok,
            {
                "handle": "drafter",
                "display_name": "Drafter",
                "model": "fake/draft-and-reject",
                "send_mode": "draft",
                "runtime": "hosted",
                "enabled": True,
            },
        )
        await _add_member(http, awen_server.base_url, ch_id, human_tok, drafter["actor"]["id"])

        mention = await _post_human_message(
            http,
            awen_server.base_url,
            ch_id,
            human_tok,
            "@drafter please draft a customer update",
        )

        fake = FakeProvider(
            scripts={
                "draft-and-reject": [
                    # Model tries to call disallowed opt-in tool `post_message`!
                    make_thinking_tool_use_response(
                        [ToolUseBlock(id="tu_bad", name="post_message", input={"channel_id": ch_id, "body": "bypass"})]
                    ),
                    # After seeing `is_error: True`, model returns final text for draft submission.
                    make_text_response("Here is the proposed customer update for your review."),
                ]
            }
        )
        cfg = RuntimeConfig(awen_url=awen_server.base_url, runtime_secret=RUNTIME_SECRET, retry_base_delay_secs=0.0)
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(awen_server.base_url, RUNTIME_SECRET) as rt_client:
            delivery = await rt_client.poll_trigger(drafter["actor"]["id"], wait_secs=1)
            turn = await handle_trigger(
                client=rt_client,
                providers=registry,
                config=cfg,
                actor=drafter["actor"],
                delivery=delivery,
            )

            assert turn.outcome == "done"
            assert turn.ack_result == "done"
            assert turn.rejected_tools == ["post_message"]
            assert turn.posted_message_id == ""
            assert turn.created_draft_id != ""

            # Verify tool_result sent back to model had is_error=True and did NOT post a message.
            tool_res_msg = fake.calls[1].messages[2]
            assert tool_res_msg["content"][0]["tool_use_id"] == "tu_bad"
            assert tool_res_msg["content"][0]["is_error"] is True

            # Verify NO direct message reply was posted, and exactly 1 pending draft exists in thread.
            replies = (
                await http.get(
                    f"{awen_server.base_url}/v1/channels/{ch_id}/messages",
                    headers={"Authorization": f"Bearer {human_tok}"},
                    params={"thread_root_id": mention["id"]},
                )
            ).json()["messages"]
            assert replies == []

            drafts = (
                await http.get(
                    f"{awen_server.base_url}/v1/channels/{ch_id}/drafts",
                    headers={"Authorization": f"Bearer {human_tok}"},
                )
            ).json()["drafts"]
            assert len(drafts) == 1
            assert drafts[0]["id"] == turn.created_draft_id
            assert drafts[0]["thread_root_id"] == mention["id"]
            assert "proposed customer update" in drafts[0]["body"]


@pytest.mark.asyncio
async def test_e2e_refusal_pause_turn_iteration_cap_and_retries(awen_server: RunningAwenServer) -> None:
    async with httpx.AsyncClient(timeout=10.0) as http:
        boot = await _bootstrap_workspace(http, awen_server.base_url, slug="edge-co")
        ws_id = boot["workspace"]["id"]
        ch_id = boot["default_channel"]["id"]
        human_tok = boot["token"]

        async def make_agent(handle: str, model: str) -> dict[str, Any]:
            ag = await _spawn_agent(
                http,
                awen_server.base_url,
                ws_id,
                human_tok,
                {
                    "handle": handle,
                    "display_name": handle.title(),
                    "model": model,
                    "send_mode": "direct",
                    "runtime": "hosted",
                    "enabled": True,
                },
            )
            await _add_member(http, awen_server.base_url, ch_id, human_tok, ag["actor"]["id"])
            return ag

        ag_refuse = await make_agent("refuser", "fake/refuse")
        ag_pause = await make_agent("pauser", "fake/pause")
        ag_loop = await make_agent("looper", "fake/loop")
        ag_retry = await make_agent("retrier", "fake/retry-ok")
        ag_fail = await make_agent("failer", "fake/retry-fail")

        fake = FakeProvider(
            scripts={
                "refuse": [make_refusal_response({"category": "safety", "code": "refused"})],
                "pause": [
                    make_text_response("Part 1...", stop_reason="pause_turn"),
                    make_text_response("Completed after pause."),
                ],
                "loop": [
                    make_thinking_tool_use_response(
                        [ToolUseBlock(id="tu_loop", name="read_messages", input={"channel_id": ch_id})]
                    )
                ],
                "retry-ok": [
                    TransientProviderError("rate limited"),
                    TransientProviderError("overloaded"),
                    make_text_response("Recovered on third attempt."),
                ],
                "retry-fail": [
                    TransientProviderError("still down"),
                    TransientProviderError("still down"),
                    TransientProviderError("still down"),
                ],
            }
        )

        cfg = RuntimeConfig(
            awen_url=awen_server.base_url,
            runtime_secret=RUNTIME_SECRET,
            max_iterations=3,
            retry_attempts=3,
            retry_base_delay_secs=0.0,
        )
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(awen_server.base_url, RUNTIME_SECRET) as rt_client:
            # 1. Refusal: posts nothing, acks failed.
            m1 = await _post_human_message(http, awen_server.base_url, ch_id, human_tok, "@refuser do something bad")
            d1 = await rt_client.poll_trigger(ag_refuse["actor"]["id"], wait_secs=1)
            t1 = await handle_trigger(client=rt_client, providers=registry, config=cfg, actor=ag_refuse["actor"], delivery=d1)
            assert t1.outcome == "refusal"
            assert t1.ack_result == "failed"
            assert t1.posted_message_id == ""
            r1 = (
                await http.get(
                    f"{awen_server.base_url}/v1/channels/{ch_id}/messages",
                    headers={"Authorization": f"Bearer {human_tok}"},
                    params={"thread_root_id": m1["id"]},
                )
            ).json()["messages"]
            assert r1 == []

            # 2. pause_turn: appends content and re-sends, then posts final reply and acks done.
            m2 = await _post_human_message(http, awen_server.base_url, ch_id, human_tok, "@pauser continue please")
            d2 = await rt_client.poll_trigger(ag_pause["actor"]["id"], wait_secs=1)
            t2 = await handle_trigger(client=rt_client, providers=registry, config=cfg, actor=ag_pause["actor"], delivery=d2)
            assert t2.outcome == "done"
            assert t2.ack_result == "done"
            assert t2.iterations == 2
            assert t2.posted_message_id != ""
            r2 = (
                await http.get(
                    f"{awen_server.base_url}/v1/channels/{ch_id}/messages",
                    headers={"Authorization": f"Bearer {human_tok}"},
                    params={"thread_root_id": m2["id"]},
                )
            ).json()["messages"]
            assert len(r2) == 1
            assert r2[0]["body"] == "Completed after pause."

            # 3. Iteration cap: stops after max_iterations=3, posts nothing, acks failed.
            m3 = await _post_human_message(http, awen_server.base_url, ch_id, human_tok, "@looper keep looping")
            d3 = await rt_client.poll_trigger(ag_loop["actor"]["id"], wait_secs=1)
            t3 = await handle_trigger(client=rt_client, providers=registry, config=cfg, actor=ag_loop["actor"], delivery=d3)
            assert t3.outcome == "iteration_cap"
            assert t3.ack_result == "failed"
            assert t3.iterations == 3
            assert t3.posted_message_id == ""
            r3 = (
                await http.get(
                    f"{awen_server.base_url}/v1/channels/{ch_id}/messages",
                    headers={"Authorization": f"Bearer {human_tok}"},
                    params={"thread_root_id": m3["id"]},
                )
            ).json()["messages"]
            assert r3 == []

            # 4. Transient errors recover within retry_attempts -> acks done.
            m4 = await _post_human_message(http, awen_server.base_url, ch_id, human_tok, "@retrier try again")
            d4 = await rt_client.poll_trigger(ag_retry["actor"]["id"], wait_secs=1)
            t4 = await handle_trigger(client=rt_client, providers=registry, config=cfg, actor=ag_retry["actor"], delivery=d4)
            assert t4.outcome == "done"
            assert t4.ack_result == "done"
            assert t4.posted_message_id != ""

            # 5. Persistent transient errors exhaust retries -> posts nothing, acks failed.
            m5 = await _post_human_message(http, awen_server.base_url, ch_id, human_tok, "@failer doomed")
            d5 = await rt_client.poll_trigger(ag_fail["actor"]["id"], wait_secs=1)
            t5 = await handle_trigger(client=rt_client, providers=registry, config=cfg, actor=ag_fail["actor"], delivery=d5)
            assert t5.outcome == "failed"
            assert t5.ack_result == "failed"
            assert t5.posted_message_id == ""
            r5 = (
                await http.get(
                    f"{awen_server.base_url}/v1/channels/{ch_id}/messages",
                    headers={"Authorization": f"Bearer {human_tok}"},
                    params={"thread_root_id": m5["id"]},
                )
            ).json()["messages"]
            assert r5 == []


@pytest.mark.asyncio
async def test_e2e_worker_discovery_dm_and_thread_reply_concurrent(awen_server: RunningAwenServer) -> None:
    """Runs the full AgentRuntimeWorker loop against awen-server for mention, DM, and thread_reply."""
    async with httpx.AsyncClient(timeout=10.0) as http:
        boot = await _bootstrap_workspace(http, awen_server.base_url, slug="worker-co")
        ws_id = boot["workspace"]["id"]
        ch_id = boot["default_channel"]["id"]
        human_tok = boot["token"]

        ag_a = await _spawn_agent(
            http,
            awen_server.base_url,
            ws_id,
            human_tok,
            {
                "handle": "alpha",
                "display_name": "Alpha",
                "model": "fake/echo",
                "send_mode": "direct",
                "runtime": "hosted",
                "enabled": True,
            },
        )
        ag_b = await _spawn_agent(
            http,
            awen_server.base_url,
            ws_id,
            human_tok,
            {
                "handle": "beta",
                "display_name": "Beta",
                "model": "fake/echo",
                "send_mode": "direct",
                "runtime": "hosted",
                "enabled": True,
            },
        )
        # External agent should NOT be discovered/polled by the hosted worker.
        ag_ext = await _spawn_agent(
            http,
            awen_server.base_url,
            ws_id,
            human_tok,
            {
                "handle": "extbot",
                "display_name": "External Bot",
                "model": "fake/echo",
                "send_mode": "direct",
                "runtime": "external",
                "enabled": True,
            },
        )
        await _add_member(http, awen_server.base_url, ch_id, human_tok, ag_a["actor"]["id"])
        await _add_member(http, awen_server.base_url, ch_id, human_tok, ag_b["actor"]["id"])
        await _add_member(http, awen_server.base_url, ch_id, human_tok, ag_ext["actor"]["id"])

        # Create a DM with @beta.
        dm_resp = await http.post(
            f"{awen_server.base_url}/v1/workspaces/{ws_id}/dms",
            headers={"Authorization": f"Bearer {human_tok}"},
            json={"participant_actor_ids": [ag_b["actor"]["id"]]},
        )
        assert dm_resp.status_code in (200, 201), dm_resp.text
        dm_ch_id = dm_resp.json()["id"]

        cfg = RuntimeConfig(
            awen_url=awen_server.base_url,
            runtime_secret=RUNTIME_SECRET,
            concurrency=2,
            poll_wait_secs=1,
            discovery_interval_secs=0.5,
            retry_base_delay_secs=0.0,
        )
        fake = FakeProvider()
        worker = AgentRuntimeWorker(cfg, providers=ProviderRegistry(cfg, overrides={"fake": fake}))

        discovered = await worker.sync_agents_once()
        assert discovered == {ag_a["actor"]["id"], ag_b["actor"]["id"]}
        assert ag_ext["actor"]["id"] not in discovered

        worker_task = asyncio.create_task(worker.run())
        try:
            # 1. Mention @alpha in #general AND DM @beta concurrently.
            mention_msg = await _post_human_message(
                http, awen_server.base_url, ch_id, human_tok, "@alpha hello from channel"
            )
            dm_msg = await _post_human_message(
                http, awen_server.base_url, dm_ch_id, human_tok, "Hey beta in DM"
            )

            deadline = time.monotonic() + 8.0
            while len(worker.completed_turns) < 2 and time.monotonic() < deadline:
                await asyncio.sleep(0.05)
            assert len(worker.completed_turns) == 2
            assert all(t.outcome == "done" for t in worker.completed_turns)

            # 2. Thread reply in @alpha's thread (no @mention needed!) triggers @alpha again.
            await _post_human_message(
                http,
                awen_server.base_url,
                ch_id,
                human_tok,
                "Follow-up question in thread",
                thread_root_id=mention_msg["id"],
            )
            deadline = time.monotonic() + 8.0
            while len(worker.completed_turns) < 3 and time.monotonic() < deadline:
                await asyncio.sleep(0.05)
            assert len(worker.completed_turns) == 3
            assert worker.completed_turns[2].agent_id == ag_a["actor"]["id"]
            assert worker.completed_turns[2].outcome == "done"

            # Verify DM got a reply from @beta.
            dm_replies = (
                await http.get(
                    f"{awen_server.base_url}/v1/channels/{dm_ch_id}/messages",
                    headers={"Authorization": f"Bearer {human_tok}"},
                    params={"thread_root_id": dm_msg["id"]},
                )
            ).json()["messages"]
            assert len(dm_replies) == 1
            assert dm_replies[0]["author_id"] == ag_b["actor"]["id"]

            # 3. Pausing @beta dynamically removes its poller on the next discovery sync.
            patch_resp = await http.patch(
                f"{awen_server.base_url}/v1/agents/{ag_b['actor']['id']}/profile",
                headers={"Authorization": f"Bearer {human_tok}"},
                json={"enabled": False},
            )
            assert patch_resp.status_code == 200
            discovered_after = await worker.sync_agents_once()
            assert discovered_after == {ag_a["actor"]["id"]}
        finally:
            worker.request_stop()
            await asyncio.wait_for(worker_task, timeout=10.0)


@pytest.mark.asyncio
async def test_e2e_draft_mode_blocks_reply_in_thread_bypass_and_empty_allowed_tools(
    awen_server: RunningAwenServer,
) -> None:
    async with httpx.AsyncClient(timeout=10.0) as http:
        boot = await _bootstrap_workspace(http, awen_server.base_url, slug="policy-co")
        ws_id = boot["workspace"]["id"]
        ch_id = boot["default_channel"]["id"]
        human_tok = boot["token"]

        # 1. Agent with send_mode="draft" calling reply_in_thread tool: must create draft (no direct post, no double draft).
        ag_draft = await _spawn_agent(
            http,
            awen_server.base_url,
            ws_id,
            human_tok,
            {
                "handle": "careful",
                "display_name": "Careful",
                "model": "fake/draft-tool",
                "send_mode": "draft",
                "runtime": "hosted",
                "enabled": True,
            },
        )
        await _add_member(http, awen_server.base_url, ch_id, human_tok, ag_draft["actor"]["id"])

        # 2. Agent with allowed_tools=[] (deny all): rejects even `search`.
        ag_locked = await _spawn_agent(
            http,
            awen_server.base_url,
            ws_id,
            human_tok,
            {
                "handle": "locked",
                "display_name": "Locked",
                "model": "fake/deny-all",
                "send_mode": "direct",
                "runtime": "hosted",
                "enabled": True,
                "allowed_tools": [],
            },
        )
        await _add_member(http, awen_server.base_url, ch_id, human_tok, ag_locked["actor"]["id"])

        m1 = await _post_human_message(http, awen_server.base_url, ch_id, human_tok, "@careful send a reply")
        m2 = await _post_human_message(http, awen_server.base_url, ch_id, human_tok, "@locked search something")

        fake = FakeProvider(
            scripts={
                "draft-tool": [
                    make_thinking_tool_use_response(
                        [
                            ToolUseBlock(
                                id="tu_reply",
                                name="reply_in_thread",
                                input={"channel_id": ch_id, "thread_root_id": m1["id"], "body": "Drafted via tool"},
                            )
                        ]
                    ),
                    make_text_response("Done, I created a draft."),
                ],
                "deny-all": [
                    make_thinking_tool_use_response(
                        [ToolUseBlock(id="tu_s", name="search", input={"query": "secret"})]
                    ),
                    make_text_response("I have no tools enabled."),
                ],
            }
        )
        cfg = RuntimeConfig(awen_url=awen_server.base_url, runtime_secret=RUNTIME_SECRET, retry_base_delay_secs=0.0)
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(awen_server.base_url, RUNTIME_SECRET) as rt_client:
            d1 = await rt_client.poll_trigger(ag_draft["actor"]["id"], wait_secs=1)
            t1 = await handle_trigger(client=rt_client, providers=registry, config=cfg, actor=ag_draft["actor"], delivery=d1)
            assert t1.outcome == "done"
            assert t1.ack_result == "done"

            # Must have 0 direct replies and exactly 1 draft (no double-draft from final text!).
            replies = (
                await http.get(
                    f"{awen_server.base_url}/v1/channels/{ch_id}/messages",
                    headers={"Authorization": f"Bearer {human_tok}"},
                    params={"thread_root_id": m1["id"]},
                )
            ).json()["messages"]
            assert replies == []

            drafts = (
                await http.get(
                    f"{awen_server.base_url}/v1/channels/{ch_id}/drafts",
                    headers={"Authorization": f"Bearer {human_tok}"},
                )
            ).json()["drafts"]
            assert len(drafts) == 1
            assert drafts[0]["body"] == "Drafted via tool"
            assert t1.created_draft_id == drafts[0]["id"]

            # Denied-all agent gets `search` rejected and receives empty tools list.
            d2 = await rt_client.poll_trigger(ag_locked["actor"]["id"], wait_secs=1)
            t2 = await handle_trigger(client=rt_client, providers=registry, config=cfg, actor=ag_locked["actor"], delivery=d2)
            assert t2.outcome == "done"
            assert t2.rejected_tools == ["search"]
            # The call for `deny-all` received zero exposed tools.
            deny_calls = [c for c in fake.calls if c.model == "deny-all"]
            assert deny_calls and deny_calls[0].tools == []

