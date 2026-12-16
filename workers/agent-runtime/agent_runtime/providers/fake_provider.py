"""Deterministic fake model provider for zero-cost automated tests."""

from __future__ import annotations

import copy
from dataclasses import dataclass, field
from typing import Any, Callable

from .base import (
    ModelProvider,
    ModelTurnResponse,
    ToolSpec,
    ToolUseBlock,
)

TurnScriptEntry = ModelTurnResponse | Exception | Callable[[dict[str, Any]], ModelTurnResponse]


@dataclass
class RecordedCall:
    model: str
    system_prompt: str
    tools: list[ToolSpec]
    messages: list[dict[str, Any]]
    max_tokens: int


class FakeProvider(ModelProvider):
    """Scriptable test provider for `fake/<scenario>` model IDs.

    Built-in scenario:
      - `echo`: replies immediately with `"Echo: <trigger body>"` (or a default line).
    Custom scenarios can be registered via `register_script(scenario, turns)` where each
    entry in `turns` is a `ModelTurnResponse`, an `Exception` to raise, or a callable
    receiving the call payload dict and returning a `ModelTurnResponse`.
    """

    def __init__(self, scripts: dict[str, list[TurnScriptEntry]] | None = None) -> None:
        self._scripts: dict[str, list[TurnScriptEntry]] = {}
        self._cursors: dict[str, int] = {}
        self.calls: list[RecordedCall] = []
        if scripts:
            for name, turns in scripts.items():
                self.register_script(name, turns)

    def register_script(self, scenario: str, turns: list[TurnScriptEntry]) -> None:
        self._scripts[scenario] = list(turns)
        self._cursors[scenario] = 0

    async def create_turn(
        self,
        *,
        model: str,
        system_prompt: str,
        tools: list[ToolSpec],
        messages: list[dict[str, Any]],
        max_tokens: int,
    ) -> ModelTurnResponse:
        # Snapshot inputs so tests can assert exact per-turn messages & system prompt stability.
        snapshot = RecordedCall(
            model=model,
            system_prompt=system_prompt,
            tools=list(tools),
            messages=copy.deepcopy(messages),
            max_tokens=max_tokens,
        )
        self.calls.append(snapshot)

        if model in self._scripts:
            script = self._scripts[model]
            idx = self._cursors.get(model, 0)
            if idx >= len(script):
                # Repeat final turn if loop keeps calling (useful for iteration-cap tests).
                entry = script[-1]
            else:
                entry = script[idx]
                self._cursors[model] = idx + 1

            if isinstance(entry, Exception):
                raise entry
            if callable(entry):
                return entry(
                    {
                        "model": model,
                        "system_prompt": system_prompt,
                        "tools": list(tools),
                        "messages": snapshot.messages,
                        "max_tokens": max_tokens,
                    }
                )
            return entry

        # Default built-in `fake/echo` behavior.
        first_user = ""
        for m in messages:
            if m.get("role") == "user" and isinstance(m.get("content"), str):
                first_user = m["content"]
                break
        summary = first_user.splitlines()[-1].strip() if first_user else "ok"
        reply = f"Echo ({model}): {summary[:160]}"
        return ModelTurnResponse(
            stop_reason="end_turn",
            text=reply,
            tool_uses=[],
            raw_assistant_content=[{"type": "text", "text": reply}],
            usage={"input_tokens": 10, "output_tokens": 5},
            model=f"fake/{model}",
        )


def make_thinking_tool_use_response(
    tool_uses: list[ToolUseBlock],
    *,
    thinking_text: str = "Let me check that.",
    text: str = "",
) -> ModelTurnResponse:
    """Helper for tests to simulate Claude extended thinking + tool_use blocks."""
    raw: list[dict[str, Any]] = [
        {"type": "thinking", "thinking": thinking_text, "signature": "sig_fake_123"},
    ]
    if text:
        raw.append({"type": "text", "text": text})
    for tu in tool_uses:
        raw.append({"type": "tool_use", "id": tu.id, "name": tu.name, "input": dict(tu.input)})
    return ModelTurnResponse(
        stop_reason="tool_use",
        text=text,
        tool_uses=list(tool_uses),
        raw_assistant_content=raw,
        usage={"input_tokens": 50, "output_tokens": 25},
        model="fake/scripted",
    )


def make_text_response(text: str, *, stop_reason: str = "end_turn") -> ModelTurnResponse:
    return ModelTurnResponse(
        stop_reason=stop_reason,
        text=text,
        tool_uses=[],
        raw_assistant_content=[{"type": "text", "text": text}],
        usage={"input_tokens": 40, "output_tokens": 20},
        model="fake/scripted",
    )


def make_refusal_response(stop_details: dict[str, Any] | None = None) -> ModelTurnResponse:
    return ModelTurnResponse(
        stop_reason="refusal",
        text="",
        tool_uses=[],
        raw_assistant_content=None,
        stop_details=stop_details or {"category": "safety", "explanation": "Refused by model policy"},
        usage={"input_tokens": 30, "output_tokens": 0},
        model="fake/scripted",
    )
