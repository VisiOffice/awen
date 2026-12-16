"""Unit tests for providers, config, prompt caching stability, and tool filtering."""

from __future__ import annotations

from types import SimpleNamespace
from typing import Any

import anthropic
import httpx
import pytest

from agent_runtime.config import DEFAULT_MODEL, RuntimeConfig
from agent_runtime.providers import (
    AnthropicProvider,
    FatalProviderError,
    OpenAIProvider,
    ProviderRegistry,
    ToolSpec,
    ToolUseBlock,
    TransientProviderError,
    parse_model_id,
)
from agent_runtime.providers.anthropic_provider import SERVER_SIDE_FALLBACK_BETA
from agent_runtime.runner import (
    ChannelRateLimiter,
    build_system_prompt,
    build_trigger_user_message,
)
from agent_runtime.tools import DEFAULT_ALLOWED_TOOLS, build_exposed_tools, effective_allowed_tools


def test_parse_model_id_defaults_and_prefixes() -> None:
    assert parse_model_id("", DEFAULT_MODEL) == ("anthropic", "claude-opus-5-5")
    assert parse_model_id(None, "claude-opus-5-5") == ("anthropic", "claude-opus-5-5")
    assert parse_model_id("anthropic/claude-opus-5-5", DEFAULT_MODEL) == ("anthropic", "claude-opus-5-5")
    assert parse_model_id("openai/gpt-4o", DEFAULT_MODEL) == ("openai", "gpt-4o")
    assert parse_model_id("openai-compatible/llama-3.3", DEFAULT_MODEL) == ("openai-compatible", "llama-3.3")
    assert parse_model_id("fake/echo", DEFAULT_MODEL) == ("fake", "echo")


def test_effective_allowed_tools_and_deterministic_order() -> None:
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
    assert kw["fallbacks"] == "default"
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
