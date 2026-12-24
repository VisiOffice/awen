"""Unit tests for providers, config, prompt caching stability, and tool filtering."""

from __future__ import annotations

import asyncio
from collections import deque
import logging
from types import SimpleNamespace
from typing import Any

import anthropic
import httpx
import pytest

from agent_runtime.awen_client import AwenClient
from agent_runtime.config import DEFAULT_MODEL, RuntimeConfig
from agent_runtime.providers import (
    AnthropicProvider,
    FakeProvider,
    FatalProviderError,
    OpenAIProvider,
    ProviderRegistry,
    ToolSpec,
    ToolUseBlock,
    TransientProviderError,
    parse_model_id,
)
from agent_runtime.providers.anthropic_provider import (
    SERVER_SIDE_FALLBACK_BETA,
    supports_server_side_fallback,
)
from agent_runtime.providers.fake_provider import make_text_response, make_thinking_tool_use_response
from agent_runtime.runner import (
    ChannelRateLimiter,
    TurnResult,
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
from agent_runtime.worker import AgentRuntimeWorker, _configure_logging


def test_parse_model_id_defaults_and_prefixes() -> None:
    assert parse_model_id("", DEFAULT_MODEL) == ("anthropic", "claude-opus-5-5")
    assert parse_model_id(None, "claude-opus-5-5") == ("anthropic", "claude-opus-5-5")
    assert parse_model_id("anthropic/claude-opus-5-5", DEFAULT_MODEL) == ("anthropic", "claude-opus-5-5")
    assert parse_model_id("openai/gpt-4o", DEFAULT_MODEL) == ("openai", "gpt-4o")
    assert parse_model_id("openai-compatible/llama-3.3", DEFAULT_MODEL) == ("openai-compatible", "llama-3.3")
    assert parse_model_id("fake/echo", DEFAULT_MODEL) == ("fake", "echo")


def test_effective_allowed_tools_and_deterministic_order() -> None:
    assert len(DEFAULT_ALLOWED_TOOLS) == 11
    assert "search_glossary" in DEFAULT_ALLOWED_TOOLS
    assert "read_sync_transcript" in DEFAULT_ALLOWED_TOOLS
    assert "search_pages" in DEFAULT_ALLOWED_TOOLS
    assert "read_page" in DEFAULT_ALLOWED_TOOLS
    assert effective_allowed_tools({"allowed_tools": None}) == frozenset(DEFAULT_ALLOWED_TOOLS)
    assert effective_allowed_tools({}) == frozenset(DEFAULT_ALLOWED_TOOLS)
    assert effective_allowed_tools({"allowed_tools": []}) == frozenset()
    assert effective_allowed_tools({"allowed_tools": ["search", "post_message"]}) == frozenset(
        {"search", "post_message"}
    )

    # Exposed tools are sorted deterministically regardless of input order.
    specs_a = build_exposed_tools({"allowed_tools": ["search", "react", "read_messages"]})
    specs_b = build_exposed_tools({"allowed_tools": ["read_messages", "search", "react"]})
    assert [s.name for s in specs_a] == ["react", "read_messages", "search"]
    assert [s.name for s in specs_a] == [s.name for s in specs_b]
    assert build_exposed_tools({"allowed_tools": []}) == []


def test_system_prompt_is_byte_stable_and_history_is_bounded() -> None:
    actor = {"id": "agt_1", "handle": "scout", "display_name": "Scout"}
    profile = {"instructions": "Be concise and cite channels.", "send_mode": "direct"}
    s1 = build_system_prompt(actor, profile)
    s2 = build_system_prompt(actor, profile)
    assert s1 == s2
    assert "Be concise and cite channels." in s1

    # Volatile context goes in user message and respects max_context_chars.
    long_msgs = [
        {"id": f"msg_{i}", "author_id": "act_alice", "body": f"Historical line {i} " + ("x" * 200)}
        for i in range(40)
    ]
    delivery = {
        "trigger": {"id": "trg_1", "kind": "mention", "channel_id": "ch_1", "thread_root_id": "msg_99"},
        "context": {
            "channel_id": "ch_1",
            "channel_name": "eng",
            "channel_kind": "public",
            "channel_topic": "Engineering",
            "thread_root_id": "msg_99",
            "message": {"id": "msg_99", "author_id": "act_alice", "body": "@scout what is pricing?"},
            "author": {"id": "act_alice", "handle": "alice", "display_name": "Alice"},
        },
    }
    user_msg = build_trigger_user_message(
        delivery,
        recent_messages=long_msgs,
        thread_messages=[],
        actors_by_id={"act_alice": {"id": "act_alice", "handle": "alice", "display_name": "Alice"}},
        max_context_chars=1800,
    )
    assert len(user_msg) <= 1800
    assert "@scout what is pricing?" in user_msg
    assert "Channel: #eng" in user_msg
    assert "Channel topic: Engineering" in user_msg


def test_channel_rate_limiter() -> None:
    rl = ChannelRateLimiter(2)
    assert rl.allow("ch_1", now=100.0)
    assert rl.allow("ch_1", now=110.0)
    assert not rl.allow("ch_1", now=120.0)
    assert rl.allow("ch_2", now=120.0)
    assert rl.allow("ch_1", now=161.0)


@pytest.mark.asyncio
async def test_anthropic_provider_request_shape_thinking_blocks_and_refusal() -> None:
    captured_kwargs: list[dict[str, Any]] = []

    class FakeBetaMessages:
        def __init__(self, responses: list[Any]) -> None:
            self._responses = list(responses)

        async def create(self, **kwargs: Any) -> Any:
            captured_kwargs.append(kwargs)
            nxt = self._responses.pop(0)
            if isinstance(nxt, Exception):
                raise nxt
            return nxt

    thinking_block = SimpleNamespace(type="thinking", thinking="Checking pricing...", signature="sig_abc")
    tool_block = SimpleNamespace(
        type="tool_use",
        id="toolu_1",
        name="search",
        input={"query": "pricing"},
    )
    tool_resp = SimpleNamespace(
        stop_reason="tool_use",
        content=[thinking_block, tool_block],
        usage=SimpleNamespace(
            input_tokens=100,
            output_tokens=40,
            cache_read_input_tokens=80,
            cache_creation_input_tokens=0,
        ),
        model="claude-opus-5-5",
        stop_details=None,
    )

    # Refusal response whose `.content` MUST NOT be accessed!
    class RefusalResponse:
        stop_reason = "refusal"
        stop_details = {"category": "policy", "reason": "disallowed"}
        usage = SimpleNamespace(input_tokens=20, output_tokens=0)
        model = "claude-opus-5-5"

        @property
        def content(self) -> Any:
            raise AssertionError("Refusal response.content must NOT be accessed before checking stop_reason!")

    fake_client = SimpleNamespace(
        beta=SimpleNamespace(messages=FakeBetaMessages([tool_resp, RefusalResponse()]))
    )
    provider = AnthropicProvider(client=fake_client, effort="medium")
    tool_spec = ToolSpec(
        name="search",
        description="Search workspace",
        input_schema={"type": "object", "properties": {"query": {"type": "string"}}, "required": ["query"]},
    )

    res1 = await provider.create_turn(
        model="claude-opus-5-5",
        system_prompt="Stable prompt",
        tools=[tool_spec],
        messages=[{"role": "user", "content": "Find pricing"}],
        max_tokens=16000,
    )

    # Assert exact required kwargs and absence of forbidden kwargs.
    kw = captured_kwargs[0]
    assert kw["model"] == "claude-opus-5-5"
    assert kw["max_tokens"] == 16000
    assert kw["system"] == [{"type": "text", "text": "Stable prompt", "cache_control": {"type": "ephemeral"}}]
    assert kw["output_config"] == {"effort": "medium"}
    assert kw["betas"] == [SERVER_SIDE_FALLBACK_BETA]
    assert kw["extra_body"] == {"fallbacks": "default"}
    assert "fallbacks" not in kw
    for forbidden in ("tool_choice", "temperature", "top_p", "top_k", "budget_tokens", "thinking"):
        assert forbidden not in kw

    # Thinking block preserved AS-IS in raw_assistant_content, tool input parsed as dict.
    assert res1.stop_reason == "tool_use"
    assert res1.raw_assistant_content == [thinking_block, tool_block]
    assert res1.tool_uses == [ToolUseBlock(id="toolu_1", name="search", input={"query": "pricing"})]
    assert res1.usage["cache_read_input_tokens"] == 80

    # Refusal handled before reading .content.
    res2 = await provider.create_turn(
        model="claude-opus-5-5",
        system_prompt="Stable prompt",
        tools=[tool_spec],
        messages=[{"role": "user", "content": "bad request"}],
        max_tokens=16000,
    )
    assert res2.stop_reason == "refusal"
    assert res2.stop_details == {"category": "policy", "reason": "disallowed"}


@pytest.mark.asyncio
async def test_anthropic_provider_typed_error_classification() -> None:
    req = httpx.Request("POST", "https://api.anthropic.com/v1/messages")

    def _status_err(cls: type[anthropic.APIStatusError], code: int) -> anthropic.APIStatusError:
        resp = httpx.Response(code, request=req, json={"error": {"message": f"err {code}"}})
        return cls(f"HTTP {code}", response=resp, body={"error": {"message": f"err {code}"}})

    errors: list[tuple[Exception, type[Exception]]] = [
        (_status_err(anthropic.RateLimitError, 429), TransientProviderError),
        (_status_err(anthropic.InternalServerError, 500), TransientProviderError),
        (_status_err(anthropic.BadRequestError, 400), FatalProviderError),
        (anthropic.APIConnectionError(request=req), TransientProviderError),
    ]

    for raised, expected in errors:
        async def _create(**kwargs: Any) -> Any:
            raise raised

        fake_client = SimpleNamespace(beta=SimpleNamespace(messages=SimpleNamespace(create=_create)))
        provider = AnthropicProvider(client=fake_client)
        with pytest.raises(expected):
            await provider.create_turn(
                model="claude-opus-5-5",
                system_prompt="sys",
                tools=[],
                messages=[{"role": "user", "content": "hi"}],
                max_tokens=16000,
            )


@pytest.mark.asyncio
async def test_openai_provider_stub_raises_not_implemented() -> None:
    registry = ProviderRegistry(RuntimeConfig())
    provider = registry.get("openai")
    assert isinstance(provider, OpenAIProvider)
    with pytest.raises(NotImplementedError):
        await provider.create_turn(
            model="gpt-4o",
            system_prompt="sys",
            tools=[],
            messages=[{"role": "user", "content": "hi"}],
            max_tokens=1000,
        )


@pytest.mark.asyncio
async def test_anthropic_provider_fallbacks_gated_by_model_and_opt_in() -> None:
    assert supports_server_side_fallback("claude-opus-5-5")
    assert supports_server_side_fallback("claude-opus-5-5-20260701")
    assert not supports_server_side_fallback("claude-sonnet-4-6")
    assert not supports_server_side_fallback("claude-haiku-4-5")

    captured: list[dict[str, Any]] = []

    async def _create(**kwargs: Any) -> Any:
        captured.append(kwargs)
        return SimpleNamespace(
            stop_reason="end_turn",
            content=[SimpleNamespace(type="text", text="ok")],
            usage=SimpleNamespace(input_tokens=10, output_tokens=5),
            model=kwargs["model"],
            stop_details=None,
        )

    fake_client = SimpleNamespace(beta=SimpleNamespace(messages=SimpleNamespace(create=_create)))
    provider = AnthropicProvider(client=fake_client)

    # Supported model receives beta header + extra_body.fallbacks.
    await provider.create_turn(
        model="claude-opus-5-5",
        system_prompt="sys",
        tools=[],
        messages=[{"role": "user", "content": "hi"}],
        max_tokens=1000,
    )
    assert captured[-1]["betas"] == [SERVER_SIDE_FALLBACK_BETA]
    assert captured[-1]["extra_body"] == {"fallbacks": "default"}

    # Unsupported model omits betas and extra_body so Anthropic does not 400.
    await provider.create_turn(
        model="claude-sonnet-4-6",
        system_prompt="sys",
        tools=[],
        messages=[{"role": "user", "content": "hi"}],
        max_tokens=1000,
    )
    assert "betas" not in captured[-1]
    assert "extra_body" not in captured[-1]
    assert "fallbacks" not in captured[-1]

    # Explicit opt-in enables fallbacks even for other models.
    opt_in_provider = AnthropicProvider(client=fake_client, server_side_fallback=True)
    await opt_in_provider.create_turn(
        model="claude-sonnet-4-6",
        system_prompt="sys",
        tools=[],
        messages=[{"role": "user", "content": "hi"}],
        max_tokens=1000,
    )
    assert captured[-1]["betas"] == [SERVER_SIDE_FALLBACK_BETA]
    assert captured[-1]["extra_body"] == {"fallbacks": "default"}

    # Explicit opt-out disables fallbacks even for claude-opus-5-5.
    opt_out_provider = AnthropicProvider(client=fake_client, server_side_fallback=False)
    await opt_out_provider.create_turn(
        model="claude-opus-5-5",
        system_prompt="sys",
        tools=[],
        messages=[{"role": "user", "content": "hi"}],
        max_tokens=1000,
    )
    assert "betas" not in captured[-1]
    assert "extra_body" not in captured[-1]


@pytest.mark.asyncio
async def test_anthropic_provider_max_retries_zero_and_aclose(monkeypatch: pytest.MonkeyPatch) -> None:
    init_kwargs: list[dict[str, Any]] = []
    closed_count = 0

    class StubAsyncAnthropic:
        def __init__(self, **kwargs: Any) -> None:
            init_kwargs.append(kwargs)

        async def close(self) -> None:
            nonlocal closed_count
            closed_count += 1

    monkeypatch.setattr(anthropic, "AsyncAnthropic", StubAsyncAnthropic)

    cfg = RuntimeConfig(awen_url="http://127.0.0.1:8080", runtime_secret="sec")
    registry = ProviderRegistry(cfg)
    provider = registry.get("anthropic")
    assert isinstance(provider, AnthropicProvider)
    assert init_kwargs == [{"max_retries": 0}]

    worker = AgentRuntimeWorker(cfg, providers=registry)
    await worker.aclose()
    assert closed_count == 1


@pytest.mark.asyncio
async def test_tools_send_mode_fail_closed_to_draft() -> None:
    calls: list[tuple[str, dict[str, Any]]] = []

    class FakeAwenClient:
        async def create_draft(
            self, agent_id: str, channel_id: str, body: str, *, thread_root_id: str = "", proactive: bool = False
        ) -> dict[str, Any]:
            calls.append(("create_draft", {"channel_id": channel_id, "body": body, "thread_root_id": thread_root_id}))
            return {"id": f"drf_{len(calls)}"}

        async def post_message(
            self,
            agent_id: str,
            channel_id: str,
            body: str,
            *,
            thread_root_id: str = "",
            client_nonce: str = "",
            proactive: bool = False,
        ) -> dict[str, Any]:
            calls.append(("post_message", {"channel_id": channel_id, "body": body, "thread_root_id": thread_root_id}))
            return {"id": f"msg_{len(calls)}"}

    fake_client = FakeAwenClient()
    allowed = frozenset({"reply_in_thread", "post_message", "create_draft"})

    # Any non-"direct" send_mode (empty, "draft", or unexpected string) must fail-closed to draft.
    for bad_mode in ("", "draft", "DIRECT", "unknown_mode"):
        res_reply = await execute_tool_call(
            client=fake_client,  # type: ignore[arg-type]
            agent_id="agt_1",
            workspace_id="ws_1",
            trigger_id="trg_1",
            trigger_channel_id="ch_1",
            trigger_thread_root_id="msg_root",
            send_mode=bad_mode,
            allowed_tools=allowed,
            tool_use=ToolUseBlock(
                id="tu_r",
                name="reply_in_thread",
                input={"channel_id": "ch_1", "thread_root_id": "msg_root", "body": "hello"},
            ),
        )
        assert res_reply.created_draft is True
        assert res_reply.posted_reply is False
        assert res_reply.created_draft_id.startswith("drf_")
        assert res_reply.posted_message_id == ""

        res_post = await execute_tool_call(
            client=fake_client,  # type: ignore[arg-type]
            agent_id="agt_1",
            workspace_id="ws_1",
            trigger_id="trg_1",
            trigger_channel_id="ch_1",
            trigger_thread_root_id="msg_root",
            send_mode=bad_mode,
            allowed_tools=allowed,
            tool_use=ToolUseBlock(
                id="tu_p",
                name="post_message",
                input={"channel_id": "ch_1", "body": "broadcast"},
            ),
        )
        assert res_post.created_draft is True
        assert res_post.posted_reply is False
        assert res_post.created_draft_id.startswith("drf_")
        assert res_post.posted_message_id == ""

    assert all(kind == "create_draft" for kind, _ in calls)
    assert len(calls) == 8

    # Explicit "direct" posts directly and returns posted_message_id.
    res_direct = await execute_tool_call(
        client=fake_client,  # type: ignore[arg-type]
        agent_id="agt_1",
        workspace_id="ws_1",
        trigger_id="trg_1",
        trigger_channel_id="ch_1",
        trigger_thread_root_id="msg_root",
        send_mode="direct",
        allowed_tools=allowed,
        tool_use=ToolUseBlock(
            id="tu_d",
            name="reply_in_thread",
            input={"channel_id": "ch_1", "thread_root_id": "msg_root", "body": "direct"},
        ),
    )
    assert res_direct.posted_reply is True
    assert res_direct.created_draft is False
    assert res_direct.posted_message_id == "msg_9"

    # System prompt also fails closed to draft for unexpected send_mode.
    sp = build_system_prompt({"id": "agt_1", "handle": "bot"}, {"send_mode": "unexpected"})
    assert "send_mode is 'draft'" in sp


@pytest.mark.asyncio
async def test_runner_populates_ids_when_responding_via_tools() -> None:
    class StubClient:
        async def get_profile(self, agent_id: str) -> dict[str, Any]:
            return {
                "enabled": True,
                "runtime": "hosted",
                "send_mode": "direct",
                "model": "fake/tool-post",
                "allowed_tools": ["reply_in_thread", "post_message", "create_draft"],
            }

        async def list_messages(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {"messages": []}

        async def list_actors(self, *args: Any, **kwargs: Any) -> list[dict[str, Any]]:
            return []

        async def set_status(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {}

        async def ack_trigger(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {}

        async def post_message(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {"id": "msg_from_tool_123"}

        async def create_draft(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {"id": "drf_from_tool_456"}

    cfg = RuntimeConfig(retry_base_delay_secs=0.0)
    fake = FakeProvider(
        scripts={
            "tool-post": [
                make_thinking_tool_use_response(
                    [
                        ToolUseBlock(
                            id="tu_1",
                            name="reply_in_thread",
                            input={"channel_id": "ch_1", "thread_root_id": "msg_0", "body": "hi"},
                        ),
                        ToolUseBlock(
                            id="tu_2",
                            name="create_draft",
                            input={"channel_id": "ch_1", "body": "draft"},
                        ),
                    ]
                ),
                make_text_response("Done."),
            ]
        }
    )
    res = await handle_trigger(
        client=StubClient(),  # type: ignore[arg-type]
        providers=ProviderRegistry(cfg, overrides={"fake": fake}),
        config=cfg,
        actor={"id": "agt_1", "handle": "bot"},
        delivery={
            "trigger": {"id": "trg_1", "channel_id": "ch_1", "thread_root_id": "msg_0", "workspace_id": "ws_1"},
            "context": {},
        },
    )
    assert res.outcome == "done"
    assert res.posted_message_id == "msg_from_tool_123"
    assert res.created_draft_id == "drf_from_tool_456"


def test_completed_turns_bounded_deque() -> None:
    cfg = RuntimeConfig()
    worker = AgentRuntimeWorker(cfg, max_completed_turns=3)
    assert isinstance(worker.completed_turns, deque)
    assert worker.completed_turns.maxlen == 3

    for i in range(5):
        worker.completed_turns.append(
            TurnResult(
                trigger_id=f"trg_{i}",
                agent_id="agt_1",
                channel_id="ch_1",
                model="fake/echo",
                outcome="done",
                ack_result="done",
            )
        )

    assert len(worker.completed_turns) == 3
    assert [t.trigger_id for t in worker.completed_turns] == ["trg_2", "trg_3", "trg_4"]
    assert worker.completed_turns[0].trigger_id == "trg_2"
    assert worker.completed_turns[-1].trigger_id == "trg_4"


@pytest.mark.asyncio
async def test_worker_acquires_semaphore_before_polling_triggers() -> None:
    poll_started = asyncio.Event()
    turn_started = asyncio.Event()
    release_turn = asyncio.Event()
    poll_count = 0

    class GatedClient:
        async def poll_trigger(self, agent_id: str, *, wait_secs: int = 30) -> dict[str, Any]:
            nonlocal poll_count
            poll_count += 1
            poll_started.set()
            if poll_count == 1:
                return {
                    "trigger": {
                        "id": "trg_1",
                        "agent_actor_id": agent_id,
                        "channel_id": "ch_1",
                        "workspace_id": "ws_1",
                    },
                    "context": {},
                }
            # Block until cancelled on subsequent polls.
            await asyncio.sleep(60)
            return {}

        async def get_profile(self, agent_id: str) -> dict[str, Any]:
            return {"enabled": True, "runtime": "hosted", "send_mode": "direct", "model": "fake/slow"}

        async def list_messages(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {"messages": []}

        async def list_actors(self, *args: Any, **kwargs: Any) -> list[dict[str, Any]]:
            return []

        async def set_status(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {}

        async def post_message(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {"id": "msg_1"}

        async def ack_trigger(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {}

    class SlowProvider(FakeProvider):
        async def create_turn(self, **kwargs: Any) -> Any:
            turn_started.set()
            await release_turn.wait()
            return make_text_response("finished")

    cfg = RuntimeConfig(concurrency=1, poll_wait_secs=1, retry_base_delay_secs=0.0)
    worker = AgentRuntimeWorker(
        cfg,
        client=GatedClient(),  # type: ignore[arg-type]
        providers=ProviderRegistry(cfg, overrides={"fake": SlowProvider()}),
    )
    worker._actors["agt_1"] = {"id": "agt_1", "handle": "slow"}
    poll_task = asyncio.create_task(worker._poll_agent_loop("agt_1"))
    worker._poll_tasks["agt_1"] = poll_task

    try:
        await asyncio.wait_for(turn_started.wait(), timeout=2.0)
        # Let event loop spin; with concurrency=1 saturated, a second poll MUST NOT occur.
        await asyncio.sleep(0.05)
        assert poll_count == 1
        assert worker._semaphore.locked()

        # Unblock the in-flight turn -> semaphore frees -> second poll is now allowed.
        release_turn.set()
        deadline = asyncio.get_running_loop().time() + 2.0
        while poll_count < 2 and asyncio.get_running_loop().time() < deadline:
            await asyncio.sleep(0.01)
        assert poll_count == 2
    finally:
        await worker.aclose()

    # After clean shutdown & cancellation of poller, semaphore slot must not be leaked.
    assert not worker._semaphore.locked()


def test_awen_client_headers_include_workspace_on_impersonation_only() -> None:
    client_ws = AwenClient("http://127.0.0.1:8080", "secret", workspace_id="ws_123")
    base_hdrs = client_ws._headers()
    assert "X-Awen-Act-As" not in base_hdrs
    assert "X-Awen-Workspace" not in base_hdrs

    imp_hdrs = client_ws._headers(act_as="agt_1")
    assert imp_hdrs["X-Awen-Act-As"] == "agt_1"
    assert imp_hdrs["X-Awen-Workspace"] == "ws_123"

    client_no_ws = AwenClient("http://127.0.0.1:8080", "secret")
    imp_no_ws = client_no_ws._headers(act_as="agt_1")
    assert imp_no_ws["X-Awen-Act-As"] == "agt_1"
    assert "X-Awen-Workspace" not in imp_no_ws


def test_configure_logging_clamps_httpx_loggers() -> None:
    _configure_logging("DEBUG")
    assert logging.getLogger("httpx").level == logging.WARNING
    assert logging.getLogger("httpcore").level == logging.WARNING


@pytest.mark.asyncio
async def test_runner_reuses_server_hydrated_thread_and_recent_context() -> None:
    captured_prompts: list[str] = []

    class CapturingProvider(FakeProvider):
        async def create_turn(self, **kwargs: Any) -> Any:
            captured_prompts.append(str(kwargs["messages"][0]["content"]))
            return make_text_response("ack")

    class TrackingClient:
        def __init__(self) -> None:
            self.list_messages_calls = 0
            self.list_actors_calls = 0

        async def get_profile(self, agent_id: str) -> dict[str, Any]:
            return {"enabled": True, "runtime": "hosted", "send_mode": "direct", "model": "fake/cap"}

        async def list_messages(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            self.list_messages_calls += 1
            return {"messages": [{"id": "msg_rest", "author_id": "act_rest", "body": "From REST"}]}

        async def list_actors(self, *args: Any, **kwargs: Any) -> list[dict[str, Any]]:
            self.list_actors_calls += 1
            return [{"id": "act_rest", "handle": "restuser", "display_name": "Rest User"}]

        async def set_status(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {}

        async def post_message(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {"id": "msg_posted"}

        async def ack_trigger(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {}

    cfg = RuntimeConfig(retry_base_delay_secs=0.0)
    provider = CapturingProvider()
    registry = ProviderRegistry(cfg, overrides={"fake": provider})

    # 1. In-thread mention with server-provided thread_messages + authors skips REST fetches.
    c1 = TrackingClient()
    res1 = await handle_trigger(
        client=c1,  # type: ignore[arg-type]
        providers=registry,
        config=cfg,
        actor={"id": "agt_1", "handle": "scout"},
        delivery={
            "trigger": {
                "id": "trg_t1",
                "kind": "mention",
                "channel_id": "ch_1",
                "thread_root_id": "msg_root",
                "message_id": "msg_2",
                "workspace_id": "ws_1",
            },
            "context": {
                "channel_id": "ch_1",
                "channel_name": "eng",
                "channel_kind": "public",
                "thread_root_id": "msg_root",
                "message": {"id": "msg_2", "author_id": "act_bob", "body": "@scout thoughts?"},
                "author": {"id": "act_bob", "handle": "bob", "display_name": "Bob"},
                "thread_messages": [
                    {"id": "msg_root", "author_id": "act_alice", "body": "Original root topic"},
                    {"id": "msg_2", "author_id": "act_bob", "body": "@scout thoughts?"},
                ],
                "authors": {
                    "act_alice": {"id": "act_alice", "handle": "alice", "display_name": "Alice Smith"},
                    "act_bob": {"id": "act_bob", "handle": "bob", "display_name": "Bob Jones"},
                },
            },
        },
    )
    assert res1.outcome == "done"
    assert c1.list_messages_calls == 0
    assert c1.list_actors_calls == 0
    assert "## Thread History" in captured_prompts[-1]
    assert "@alice (Alice Smith): Original root topic" in captured_prompts[-1]
    assert "@scout thoughts?" in captured_prompts[-1]

    # 2. Top-level mention with server-provided recent_messages + authors skips REST fetches.
    c2 = TrackingClient()
    res2 = await handle_trigger(
        client=c2,  # type: ignore[arg-type]
        providers=registry,
        config=cfg,
        actor={"id": "agt_1", "handle": "scout"},
        delivery={
            "trigger": {
                "id": "trg_t2",
                "kind": "mention",
                "channel_id": "ch_1",
                "thread_root_id": "msg_m",
                "message_id": "msg_m",
                "workspace_id": "ws_1",
            },
            "context": {
                "channel_id": "ch_1",
                "channel_name": "eng",
                "channel_kind": "public",
                "thread_root_id": "msg_m",
                "message": {"id": "msg_m", "author_id": "act_bob", "body": "@scout summarize the above"},
                "author": {"id": "act_bob", "handle": "bob", "display_name": "Bob Jones"},
                "recent_messages": [
                    {"id": "msg_prev", "author_id": "act_alice", "body": "We shipped v2 today"},
                ],
                "authors": {
                    "act_alice": {"id": "act_alice", "handle": "alice", "display_name": "Alice Smith"},
                    "act_bob": {"id": "act_bob", "handle": "bob", "display_name": "Bob Jones"},
                },
            },
        },
    )
    assert res2.outcome == "done"
    assert c2.list_messages_calls == 0
    assert c2.list_actors_calls == 0
    assert "## Recent Channel Messages" in captured_prompts[-1]
    assert "@alice (Alice Smith): We shipped v2 today" in captured_prompts[-1]

    # 3. Older server omitting thread_messages/recent_messages/authors falls back to REST fetches.
    c3 = TrackingClient()
    res3 = await handle_trigger(
        client=c3,  # type: ignore[arg-type]
        providers=registry,
        config=cfg,
        actor={"id": "agt_1", "handle": "scout"},
        delivery={
            "trigger": {
                "id": "trg_t3",
                "kind": "mention",
                "channel_id": "ch_1",
                "thread_root_id": "msg_old",
                "message_id": "msg_old",
                "workspace_id": "ws_1",
            },
            "context": {
                "channel_id": "ch_1",
                "channel_name": "eng",
                "channel_kind": "public",
                "thread_root_id": "msg_old",
                "message": {"id": "msg_old", "author_id": "act_bob", "body": "@scout legacy"},
            },
        },
    )
    assert res3.outcome == "done"
    assert c3.list_messages_calls == 2
    assert c3.list_actors_calls == 1
    assert "@restuser (Rest User): From REST" in captured_prompts[-1]
