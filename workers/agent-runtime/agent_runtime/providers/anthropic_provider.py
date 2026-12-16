"""Anthropic Messages API provider adapter using the official anthropic Python SDK."""

from __future__ import annotations

import inspect
from typing import Any

import anthropic

from .base import (
    FatalProviderError,
    ModelProvider,
    ModelTurnResponse,
    ToolSpec,
    ToolUseBlock,
    TransientProviderError,
)

SERVER_SIDE_FALLBACK_BETA = "server-side-fallback-2026-07-01"
SERVER_SIDE_FALLBACK_MODELS: tuple[str, ...] = ("claude-opus-5-5",)
TRANSIENT_HTTP_STATUSES = frozenset({408, 409, 429, 500, 502, 503, 504, 529})


def supports_server_side_fallback(model: str) -> bool:
    """Return True when `model` is known to support Anthropic server-side fallbacks."""
    m = model.strip().lower()
    return any(m == prefix or m.startswith(f"{prefix}-") for prefix in SERVER_SIDE_FALLBACK_MODELS)


def _extract_usage(usage_obj: Any) -> dict[str, int]:
    if usage_obj is None:
        return {}
    out: dict[str, int] = {}
    for key in (
        "input_tokens",
        "output_tokens",
        "cache_read_input_tokens",
        "cache_creation_input_tokens",
    ):
        val = getattr(usage_obj, key, None)
        if val is None and isinstance(usage_obj, dict):
            val = usage_obj.get(key)
        if isinstance(val, int):
            out[key] = val
    return out


class AnthropicProvider(ModelProvider):
    """Adapter for Anthropic Claude models (e.g. `anthropic/claude-opus-5-5`).

    Follows current Claude API requirements:
    - Uses `client.beta.messages.create` with `betas=["server-side-fallback-2026-07-01"]`
      and `extra_body={"fallbacks": "default"}` ONLY for models known to support
      server-side fallbacks (`claude-opus-5-5` / `claude-opus-5-5-*`) or when explicitly
      opted in.
    - Disables SDK-level retries (`max_retries=0`) so the runner owns retry budgets.
    - Marks the byte-stable system prompt with `cache_control={"type": "ephemeral"}`.
    - Sets `output_config={"effort": effort}` (default `"medium"`).
    - Never sends `tool_choice`, `temperature`, `top_p`, `top_k`, `budget_tokens`,
      `thinking: {"type": "disabled"}`, or assistant prefill.
    - Checks `response.stop_reason == "refusal"` BEFORE reading `response.content`.
    - Preserves full `response.content` blocks (including thinking blocks) AS-IS.
    """

    def __init__(
        self,
        *,
        client: anthropic.AsyncAnthropic | None = None,
        effort: str = "medium",
        server_side_fallback: bool | None = None,
    ) -> None:
        self._client = client if client is not None else anthropic.AsyncAnthropic(max_retries=0)
        self._effort = effort or "medium"
        self._server_side_fallback = server_side_fallback

    def _use_server_side_fallback(self, model: str) -> bool:
        if self._server_side_fallback is not None:
            return self._server_side_fallback
        return supports_server_side_fallback(model)

    async def aclose(self) -> None:
        if self._client is None:
            return
        close_fn = getattr(self._client, "close", None) or getattr(self._client, "aclose", None)
        if callable(close_fn):
            res = close_fn()
            if inspect.isawaitable(res):
                await res

    async def create_turn(
        self,
        *,
        model: str,
        system_prompt: str,
        tools: list[ToolSpec],
        messages: list[dict[str, Any]],
        max_tokens: int,
    ) -> ModelTurnResponse:
        kwargs: dict[str, Any] = {
            "model": model,
            "max_tokens": max_tokens,
            "system": [
                {
                    "type": "text",
                    "text": system_prompt,
                    "cache_control": {"type": "ephemeral"},
                }
            ],
            "messages": messages,
            "output_config": {"effort": self._effort},
        }
        if self._use_server_side_fallback(model):
            kwargs["betas"] = [SERVER_SIDE_FALLBACK_BETA]
            kwargs["extra_body"] = {"fallbacks": "default"}
        if tools:
            kwargs["tools"] = [
                {
                    "name": t.name,
                    "description": t.description,
                    "input_schema": t.input_schema,
                }
                for t in tools
            ]

        try:
            response = await self._client.beta.messages.create(**kwargs)
        except anthropic.RateLimitError as exc:
            raise TransientProviderError(f"Anthropic rate limit exceeded: {exc}") from exc
        except anthropic.APIStatusError as exc:
            status = getattr(exc, "status_code", 0)
            if status in TRANSIENT_HTTP_STATUSES:
                raise TransientProviderError(f"Anthropic transient status {status}: {exc}") from exc
            raise FatalProviderError(f"Anthropic API error {status}: {exc}") from exc
        except anthropic.APIConnectionError as exc:
            raise TransientProviderError(f"Anthropic connection error: {exc}") from exc

        usage = _extract_usage(getattr(response, "usage", None))
        resp_model = str(getattr(response, "model", "") or model)
        stop_reason = str(getattr(response, "stop_reason", "") or "")

        # Always inspect refusal BEFORE reading content blocks.
        if stop_reason == "refusal":
            return ModelTurnResponse(
                stop_reason="refusal",
                text="",
                tool_uses=[],
                raw_assistant_content=None,
                stop_details=getattr(response, "stop_details", None),
                usage=usage,
                model=resp_model,
            )

        raw_content = list(getattr(response, "content", None) or [])
        text_parts: list[str] = []
        tool_uses: list[ToolUseBlock] = []

        for block in raw_content:
            btype = getattr(block, "type", None)
            if btype is None and isinstance(block, dict):
                btype = block.get("type")

            if btype == "text":
                btext = getattr(block, "text", None)
                if btext is None and isinstance(block, dict):
                    btext = block.get("text", "")
                if btext:
                    text_parts.append(str(btext))
            elif btype == "tool_use":
                bid = getattr(block, "id", None) if not isinstance(block, dict) else block.get("id")
                bname = getattr(block, "name", None) if not isinstance(block, dict) else block.get("name")
                binput = getattr(block, "input", None) if not isinstance(block, dict) else block.get("input")
                tool_uses.append(
                    ToolUseBlock(
                        id=str(bid or ""),
                        name=str(bname or ""),
                        input=dict(binput) if isinstance(binput, dict) else {},
                    )
                )

        return ModelTurnResponse(
            stop_reason=stop_reason,
            text="\n".join(text_parts).strip(),
            tool_uses=tool_uses,
            raw_assistant_content=raw_content,
            stop_details=getattr(response, "stop_details", None),
            usage=usage,
            model=resp_model,
        )
