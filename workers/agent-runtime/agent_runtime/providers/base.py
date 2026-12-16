"""Provider-neutral interfaces and message/tool types for the agent runtime."""

from __future__ import annotations

from abc import ABC, abstractmethod
from dataclasses import dataclass, field
from typing import Any


@dataclass(frozen=True)
class ToolSpec:
    """Provider-neutral definition of a callable tool."""

    name: str
    description: str
    input_schema: dict[str, Any]


@dataclass(frozen=True)
class ToolUseBlock:
    """Normalized representation of a single tool invocation requested by the model."""

    id: str
    name: str
    input: dict[str, Any]


@dataclass(frozen=True)
class ToolResultBlock:
    """Normalized representation of a single tool execution result."""

    tool_use_id: str
    content: str
    is_error: bool = False


@dataclass
class ModelTurnResponse:
    """Normalized model turn output preserving opaque provider content blocks."""

    stop_reason: str
    text: str = ""
    tool_uses: list[ToolUseBlock] = field(default_factory=list)
    raw_assistant_content: Any = None
    stop_details: Any = None
    usage: dict[str, int] = field(default_factory=dict)
    model: str = ""


class ProviderError(Exception):
    """Base error for model provider failures."""


class TransientProviderError(ProviderError):
    """Retriable model provider error (rate limit, timeout, connection, 5xx)."""


class FatalProviderError(ProviderError):
    """Non-retriable model provider error (invalid request, auth error, etc.)."""


def parse_model_id(profile_model: str | None, default_model: str) -> tuple[str, str]:
    """Resolve a provider-prefixed model string `(provider, model_name)`.

    Examples:
        "anthropic/claude-opus-5-5" -> ("anthropic", "claude-opus-5-5")
        "openai/gpt-4o"             -> ("openai", "gpt-4o")
        "fake/echo"                 -> ("fake", "echo")
        "" with default "claude-opus-5-5" -> ("anthropic", "claude-opus-5-5")
    """
    raw = (profile_model or "").strip() or (default_model or "").strip()
    if not raw:
        return "anthropic", "claude-opus-5-5"
    if "/" not in raw:
        return "anthropic", raw
    provider, model_name = raw.split("/", 1)
    provider = provider.strip().lower()
    model_name = model_name.strip()
    if not provider or not model_name:
        raise FatalProviderError(f"Invalid model identifier: {raw!r}")
    return provider, model_name


class ModelProvider(ABC):
    """Abstract interface implemented by every model provider adapter."""

    @abstractmethod
    async def create_turn(
        self,
        *,
        model: str,
        system_prompt: str,
        tools: list[ToolSpec],
        messages: list[dict[str, Any]],
        max_tokens: int,
    ) -> ModelTurnResponse:
        """Execute a single model turn and return a normalized response."""

    async def aclose(self) -> None:
        """Close any underlying network clients held by this provider."""
        return None

    def format_assistant_message(self, response: ModelTurnResponse) -> dict[str, Any]:
        """Build the assistant message to append AS-IS to the conversation history."""
        return {"role": "assistant", "content": response.raw_assistant_content}

    def format_tool_results_message(self, results: list[ToolResultBlock]) -> dict[str, Any]:
        """Build ONE user message containing ALL tool_result blocks for the turn."""
        blocks: list[dict[str, Any]] = []
        for res in results:
            blk: dict[str, Any] = {
                "type": "tool_result",
                "tool_use_id": res.tool_use_id,
                "content": res.content,
            }
            if res.is_error:
                blk["is_error"] = True
            blocks.append(blk)
        return {"role": "user", "content": blocks}
