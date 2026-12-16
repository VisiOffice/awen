"""Proactive channel-watching helpers: relevance check and active-thread backoff (#56)."""

from __future__ import annotations

import json
import logging
import re
import time
from dataclasses import dataclass, field
from typing import Any

from .providers import (
    ModelProvider,
    ProviderRegistry,
    TransientProviderError,
    parse_model_id,
)

logger = logging.getLogger("awen.agent_runtime.proactive")

RELEVANCE_SYSTEM_PROMPT = (
    "You are a fast relevance classifier for an AI teammate watching a team chat channel. "
    "Decide whether the new channel messages warrant the agent proactively speaking up or offering a suggestion. "
    "Stay quiet for casual banter, acknowledgements, already-answered questions, or topics outside the agent's role. "
    'Respond with ONLY a JSON object matching {"relevant": true|false, "reason": "<short reason>"} and no extra text.'
)


@dataclass
class RelevanceDecision:
    relevant: bool
    reason: str
    model: str
    usage: dict[str, int] = field(default_factory=dict)
    raw_text: str = ""
    refused: bool = False


def parse_relevance_response(raw_text: str) -> tuple[bool, str]:
    """Parse structured `{"relevant": bool, "reason": str}` from model output.

    Fails closed (`relevant=False`) if the output cannot be parsed as valid JSON.
    """
    text = (raw_text or "").strip()
    if not text:
        return False, "empty relevance response"

    # Strip optional markdown code fences (```json ... ```).
    if text.startswith("```"):
        text = re.sub(r"^```(?:json)?\s*", "", text, flags=re.IGNORECASE)
        text = re.sub(r"\s*```$", "", text).strip()

    obj: Any = None
    try:
        obj = json.loads(text)
    except Exception:
        # Fallback: try extracting the first JSON object span.
        start = text.find("{")
        end = text.rfind("}")
        if start != -1 and end > start:
            try:
                obj = json.loads(text[start : end + 1])
            except Exception:
                obj = None

    if not isinstance(obj, dict):
        return False, "unparseable relevance response"

    raw_rel = obj.get("relevant")
    if isinstance(raw_rel, bool):
        relevant = raw_rel
    elif isinstance(raw_rel, str):
        relevant = raw_rel.strip().lower() in ("true", "yes", "1")
    else:
        return False, "missing boolean 'relevant' field"

    reason = str(obj.get("reason") or "").strip()[:300]
    return relevant, reason


def build_relevance_user_prompt(
    *,
    actor: dict[str, Any],
    profile: dict[str, Any],
    channel_name: str,
    channel_topic: str,
    effective_autonomy: str,
    activity_messages: list[dict[str, Any]],
    actors_by_id: dict[str, dict[str, Any]],
) -> str:
    """Build a compact prompt for the cheap relevance classifier."""
    handle = str(actor.get("handle") or "agent")
    instructions = str(profile.get("instructions") or "").strip()
    lines = [
        f"Agent: @{handle}",
        f"Autonomy in #{channel_name}: {effective_autonomy}",
    ]
    if channel_topic:
        lines.append(f"Channel topic: {channel_topic}")
    if instructions:
        lines.append(f"Agent instructions: {instructions[:800]}")

    lines.append("\nNew messages:")
    for msg in activity_messages[-12:]:
        aid = str(msg.get("author_id") or "")
        a = actors_by_id.get(aid) or {}
        author_label = f"@{a['handle']}" if a.get("handle") else (aid or "unknown")
        kind = str(a.get("kind") or "")
        if kind:
            author_label = f"{author_label} ({kind})"
        body = str(msg.get("body") or "").strip()[:400]
        lines.append(f"- {author_label}: {body}")

    lines.append('\nReturn JSON only: {"relevant": true|false, "reason": "..."}')
    return "\n".join(lines)


async def run_relevance_check(
    *,
    providers: ProviderRegistry,
    relevance_model: str,
    actor: dict[str, Any],
    profile: dict[str, Any],
    channel_name: str,
    channel_topic: str,
    effective_autonomy: str,
    activity_messages: list[dict[str, Any]],
    actors_by_id: dict[str, dict[str, Any]],
) -> RelevanceDecision:
    """Run the cheap separate relevance check before committing to a full proactive turn."""
    provider_name, model_name = parse_model_id(relevance_model, "anthropic/claude-haiku-5-5")
    provider: ModelProvider = providers.get(provider_name)
    full_model = f"{provider_name}/{model_name}"

    user_prompt = build_relevance_user_prompt(
        actor=actor,
        profile=profile,
        channel_name=channel_name,
        channel_topic=channel_topic,
        effective_autonomy=effective_autonomy,
        activity_messages=activity_messages,
        actors_by_id=actors_by_id,
    )

    try:
        response = await provider.create_turn(
            model=model_name,
            system_prompt=RELEVANCE_SYSTEM_PROMPT,
            tools=[],
            messages=[{"role": "user", "content": user_prompt}],
            max_tokens=256,
        )
    except TransientProviderError:
        raise

    if response.stop_reason == "refusal":
        return RelevanceDecision(
            relevant=False,
            reason="relevance model refused",
            model=full_model,
            usage=dict(response.usage),
            raw_text="",
            refused=True,
        )

    relevant, reason = parse_relevance_response(response.text)
    return RelevanceDecision(
        relevant=relevant,
        reason=reason,
        model=full_model,
        usage=dict(response.usage),
        raw_text=response.text,
    )


def is_active_human_back_and_forth(
    *,
    thread_root_id: str,
    recent_messages: list[dict[str, Any]],
    thread_messages: list[dict[str, Any]],
    activity_messages: list[dict[str, Any]],
    actors_by_id: dict[str, dict[str, Any]],
    cooldown_secs: float,
    now_unix: float | None = None,
) -> bool:
    """Return True if humans are in an active back-and-forth within `cooldown_secs`.

    Avoids interrupting live human conversations while still letting a single
    unanswered human question be evaluated promptly after the debounce window:
      - In a thread (`thread_root_id` set): True if the thread has >= 2 human messages
        (e.g., a root + reply, or multiple human replies) and the latest human message
        was posted less than `cooldown_secs` ago.
      - In a channel without a single thread: True if >= 2 distinct humans posted
        within the last `cooldown_secs`.
    """
    if cooldown_secs <= 0:
        return False

    now = time.time() if now_unix is None else float(now_unix)
    cutoff = now - float(cooldown_secs)

    def _is_human(msg: dict[str, Any]) -> bool:
        aid = str(msg.get("author_id") or "")
        actor = actors_by_id.get(aid)
        if actor is not None:
            return str(actor.get("kind") or "") == "human"
        # Heuristic fallback if actor list failed to load: agent IDs start with "agt_".
        return bool(aid) and not aid.startswith("agt_")

    def _dedup_msgs(items: list[dict[str, Any]]) -> list[dict[str, Any]]:
        seen: set[str] = set()
        out: list[dict[str, Any]] = []
        for m in items:
            mid = str(m.get("id") or "")
            if mid:
                if mid in seen:
                    continue
                seen.add(mid)
            out.append(m)
        return out

    if thread_root_id:
        scope_msgs: list[dict[str, Any]] = []
        for m in recent_messages:
            if str(m.get("id") or "") == thread_root_id:
                scope_msgs.append(m)
        scope_msgs.extend(thread_messages)
        for m in activity_messages:
            if str(m.get("id") or "") == thread_root_id or str(m.get("thread_root_id") or "") == thread_root_id:
                scope_msgs.append(m)

        human_msgs = [m for m in _dedup_msgs(scope_msgs) if _is_human(m)]
        if len(human_msgs) >= 2:
            latest_ts = max(float(m.get("created_at") or 0) for m in human_msgs)
            if latest_ts >= cutoff:
                return True
        return False

    # Unthreaded channel activity: check for >= 2 distinct humans actively posting within cooldown.
    combined = _dedup_msgs(list(recent_messages) + list(activity_messages))
    recent_human_authors = {
        str(m.get("author_id") or "")
        for m in combined
        if _is_human(m) and float(m.get("created_at") or 0) >= cutoff and m.get("author_id")
    }
    return len(recent_human_authors) >= 2
