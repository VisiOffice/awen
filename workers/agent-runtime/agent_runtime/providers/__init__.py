"""Provider registry resolving provider-prefixed model strings."""

from __future__ import annotations

from ..config import RuntimeConfig
from .anthropic_provider import AnthropicProvider
from .base import (
    FatalProviderError,
    ModelProvider,
    ModelTurnResponse,
    ProviderError,
    ToolResultBlock,
    ToolSpec,
    ToolUseBlock,
    TransientProviderError,
    parse_model_id,
)
from .fake_provider import FakeProvider
from .openai_provider import OpenAIProvider


class ProviderRegistry:
    """Lazily instantiates and caches model providers by prefix."""

    def __init__(
        self,
        config: RuntimeConfig,
        *,
        overrides: dict[str, ModelProvider] | None = None,
    ) -> None:
        self._config = config
        self._providers: dict[str, ModelProvider] = dict(overrides or {})

    def get(self, provider_name: str) -> ModelProvider:
        key = provider_name.strip().lower()
        if key in self._providers:
            return self._providers[key]

        if key == "anthropic":
            inst: ModelProvider = AnthropicProvider(
                effort=self._config.effort,
                server_side_fallback=self._config.anthropic_server_side_fallback,
            )
        elif key in ("openai", "openai-compatible"):
            inst = OpenAIProvider(base_url=self._config.openai_base_url)
        elif key == "fake":
            inst = FakeProvider()
        else:
            raise FatalProviderError(f"Unknown model provider: {provider_name!r}")

        self._providers[key] = inst
        return inst

    async def aclose(self) -> None:
        """Close all instantiated providers cleanly."""
        for provider in list(self._providers.values()):
            await provider.aclose()


__all__ = [
    "AnthropicProvider",
    "FakeProvider",
    "FatalProviderError",
    "ModelProvider",
    "ModelTurnResponse",
    "OpenAIProvider",
    "ProviderError",
    "ProviderRegistry",
    "ToolResultBlock",
    "ToolSpec",
    "ToolUseBlock",
    "TransientProviderError",
    "parse_model_id",
]
