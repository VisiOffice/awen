"""Configuration loading for the Awen hosted agent runtime worker."""

from __future__ import annotations

import os
from dataclasses import dataclass

DEFAULT_MODEL = "anthropic/claude-opus-5-5"
DEFAULT_RELEVANCE_MODEL = "anthropic/claude-haiku-5-5"
DEFAULT_ACTIVE_THREAD_COOLDOWN_SECS = 120.0
DEFAULT_MAX_TOKENS = 16000
DEFAULT_EFFORT = "medium"


def _env_int(name: str, default: int, *, minimum: int | None = None, maximum: int | None = None) -> int:
    raw = os.environ.get(name, "").strip()
    if not raw:
        val = default
    else:
        try:
            val = int(raw)
        except ValueError:
            val = default
    if minimum is not None and val < minimum:
        val = minimum
    if maximum is not None and val > maximum:
        val = maximum
    return val


def _env_float(name: str, default: float, *, minimum: float | None = None) -> float:
    raw = os.environ.get(name, "").strip()
    if not raw:
        val = default
    else:
        try:
            val = float(raw)
        except ValueError:
            val = default
    if minimum is not None and val < minimum:
        val = minimum
    return val


def _env_bool(name: str, default: bool = False) -> bool:
    raw = os.environ.get(name, "").strip().lower()
    if raw in ("1", "true", "yes", "on"):
        return True
    if raw in ("0", "false", "no", "off"):
        return False
    return default


def _env_opt_bool(name: str) -> bool | None:
    raw = os.environ.get(name, "").strip().lower()
    if raw in ("1", "true", "yes", "on"):
        return True
    if raw in ("0", "false", "no", "off"):
        return False
    return None


@dataclass(frozen=True)
class RuntimeConfig:
    awen_url: str = "http://127.0.0.1:8080"
    public_url: str = ""
    write_url: str = ""
    runtime_secret: str = ""
    workspace_id: str = ""
    default_model: str = DEFAULT_MODEL
    relevance_model: str = DEFAULT_RELEVANCE_MODEL
    active_thread_cooldown_secs: float = DEFAULT_ACTIVE_THREAD_COOLDOWN_SECS
    concurrency: int = 4
    poll_wait_secs: int = 30
    discovery_interval_secs: float = 5.0
    max_iterations: int = 8
    max_tokens: int = DEFAULT_MAX_TOKENS
    max_context_chars: int = 16000
    effort: str = DEFAULT_EFFORT
    retry_attempts: int = 3
    retry_base_delay_secs: float = 1.0
    channel_rate_limit_per_min: int = 20
    kill_switch: bool = False
    anthropic_server_side_fallback: bool | None = None
    openai_base_url: str = ""
    log_level: str = "INFO"

    @property
    def effective_public_url(self) -> str:
        return self.public_url or self.awen_url

    @classmethod
    def from_env(cls) -> RuntimeConfig:
        default_model = os.environ.get("AWEN_DEFAULT_MODEL", "").strip() or DEFAULT_MODEL
        relevance_model = os.environ.get("AWEN_RUNTIME_RELEVANCE_MODEL", "").strip() or DEFAULT_RELEVANCE_MODEL
        effort = os.environ.get("AWEN_RUNTIME_EFFORT", "").strip() or DEFAULT_EFFORT
        return cls(
            awen_url=os.environ.get("AWEN_URL", "http://127.0.0.1:8080").strip().rstrip("/"),
            public_url=os.environ.get("AWEN_PUBLIC_URL", "").strip().rstrip("/"),
            write_url=os.environ.get("AWEN_WRITE_URL", "").strip().rstrip("/"),
            runtime_secret=os.environ.get("AWEN_RUNTIME_SECRET", "").strip(),
            workspace_id=os.environ.get("AWEN_WORKSPACE_ID", "").strip(),
            default_model=default_model,
            relevance_model=relevance_model,
            active_thread_cooldown_secs=_env_float(
                "AWEN_RUNTIME_ACTIVE_THREAD_COOLDOWN_SECS",
                DEFAULT_ACTIVE_THREAD_COOLDOWN_SECS,
                minimum=0.0,
            ),
            concurrency=_env_int("AWEN_RUNTIME_CONCURRENCY", 4, minimum=1, maximum=128),
            poll_wait_secs=_env_int("AWEN_RUNTIME_POLL_WAIT", 30, minimum=0, maximum=60),
            discovery_interval_secs=_env_float("AWEN_RUNTIME_DISCOVERY_INTERVAL", 5.0, minimum=0.2),
            max_iterations=_env_int("AWEN_RUNTIME_MAX_ITERATIONS", 8, minimum=1, maximum=32),
            max_tokens=_env_int("AWEN_RUNTIME_MAX_TOKENS", DEFAULT_MAX_TOKENS, minimum=256, maximum=64000),
            max_context_chars=_env_int("AWEN_RUNTIME_MAX_CONTEXT_CHARS", 16000, minimum=1000, maximum=200000),
            effort=effort,
            retry_attempts=_env_int("AWEN_RUNTIME_RETRY_ATTEMPTS", 3, minimum=1, maximum=10),
            retry_base_delay_secs=_env_float("AWEN_RUNTIME_RETRY_BASE_DELAY", 1.0, minimum=0.0),
            channel_rate_limit_per_min=_env_int("AWEN_RUNTIME_CHANNEL_RATE_LIMIT", 20, minimum=0, maximum=1000),
            kill_switch=_env_bool("AWEN_RUNTIME_KILL_SWITCH", False),
            anthropic_server_side_fallback=_env_opt_bool("AWEN_ANTHROPIC_SERVER_SIDE_FALLBACK"),
            openai_base_url=(
                os.environ.get("AWEN_OPENAI_BASE_URL", "").strip()
                or os.environ.get("OPENAI_BASE_URL", "").strip()
            ),
            log_level=os.environ.get("AWEN_RUNTIME_LOG_LEVEL", "INFO").strip().upper() or "INFO",
        )
