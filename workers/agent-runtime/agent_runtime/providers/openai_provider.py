"""OpenAI / OpenAI-compatible provider stub for future v2 expansion."""

from __future__ import annotations

from typing import Any

from .base import ModelProvider, ModelTurnResponse, ToolSpec


class OpenAIProvider(ModelProvider):
    """Stub adapter for `openai/<model>` and `openai-compatible/<model>`."""

    def __init__(self, *, base_url: str = "") -> None:
        self._base_url = base_url

    async def create_turn(
        self,
        *,
        model: str,
        system_prompt: str,
        tools: list[ToolSpec],
        messages: list[dict[str, Any]],
        max_tokens: int,
    ) -> ModelTurnResponse:
        raise NotImplementedError(
            f"OpenAI / OpenAI-compatible provider is not implemented yet in v1 (requested model={model!r}). "
            "Configure an 'anthropic/<model>' (e.g. 'anthropic/claude-opus-5-5') or 'fake/<scenario>' model."
        )
