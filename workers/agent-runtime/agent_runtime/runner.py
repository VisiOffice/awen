"""Per-trigger context assembly, manual tool loop, and turn execution."""

from __future__ import annotations

import asyncio
import json
import logging
import time
from collections import deque
from dataclasses import dataclass, field
from typing import Any

from .awen_client import AwenAPIError, AwenClient
from .config import RuntimeConfig
from .memory_pages import (
    PageSummaryCache,
    agent_notes_folder,
    append_daily_log_entry,
)
from .nightly_summary import is_nightly_summary_trigger, run_nightly_summary
from .proactive import is_active_human_back_and_forth, run_relevance_check
from .providers import (
    FatalProviderError,
    ModelProvider,
    ModelTurnResponse,
    ProviderRegistry,
    ToolResultBlock,
    TransientProviderError,
    parse_model_id,
)
from .tools import build_exposed_tools, effective_allowed_tools, execute_tool_call
from .write_client import WriteClient, WriteTokenProvider
from .write_tools import build_trigger_sources

logger = logging.getLogger("awen.agent_runtime.runner")

# Appended to the byte-stable (cached) system prompt section per #60.
SYNC_GUIDANCE_PROMPT = (
    "## Live Syncs\n"
    "- When triggered by `sync_mention` (or a typed `@mention` during an active Sync), you are "
    "listening to a live Sync call. Answer concisely in text in the channel (or Sync thread if "
    "one exists), grounded in what was spoken and any tool lookups you perform.\n"
    "- When triggered by `sync_ended`, write a concise summary of the Sync covering key points, "
    "Decisions, and Action Items (with owners where clear). Call `read_sync_transcript` if you "
    "need earlier transcript segments beyond the excerpt provided."
)

# Appended to the byte-stable (cached) system prompt section per #78 and #76.
EDITORIAL_RULES_PROMPT = (
    "## Editorial Rules (VisiWrite Pages & Glossary)\n"
    "When working with VisiWrite pages, follow these rules:\n"
    "- make small edits, and read before writing\n"
    "- keep sources\n"
    "- separate decisions from proposals; never turn one person's opinion into policy\n"
    "- never move private content into a wider audience\n"
    "- say what's unresolved\n"
    "- read back after saving\n"
    "- When a teammate asks you to remember that X means Y (or defines a team codename, abbreviation, "
    "address, or owner), call `save_glossary_term` with that message's `source_message_id`.\n"
    "- Only call `delete_glossary_term` when a person explicitly says a glossary term is wrong or obsolete."
)


async def _workspace_slug(client: Any, agent_id: str, actor: dict[str, Any] | None) -> str:
    """Best-effort workspace slug for the agent, cached on `client._workspace_slugs` ("" if unavailable)."""
    cache: dict[str, str] | None = getattr(client, "_workspace_slugs", None)
    if cache is None:
        try:
            cache = {}
            setattr(client, "_workspace_slugs", cache)
        except Exception:
            cache = None

    ws_id = str((actor or {}).get("workspace_id") or "")
    if cache is not None and ws_id and ws_id in cache:
        return cache[ws_id]
    try:
        me = await client.get_me(agent_id)
    except Exception:  # noqa: BLE001 - links are optional; never fail a turn over them
        return ""
    ws = me.get("workspace") if isinstance(me, dict) else None
    slug = str((ws or {}).get("slug") or "")
    key = ws_id or str((ws or {}).get("id") or "")
    if cache is not None and slug and key:
        cache[key] = slug
    return slug


@dataclass
class TurnResult:
    trigger_id: str
    agent_id: str
    channel_id: str
    model: str
    outcome: str  # "done" | "refusal" | "failed" | "iteration_cap" | "skipped" | "rate_limited"
    ack_result: str  # "done" | "failed" | ""
    send_mode: str = ""
    iterations: int = 0
    tool_calls: list[str] = field(default_factory=list)
    rejected_tools: list[str] = field(default_factory=list)
    posted_message_id: str = ""
    created_draft_id: str = ""
    created_suggestion_id: str = ""
    relevance_relevant: bool | None = None
    relevance_reason: str = ""
    usage: dict[str, int] = field(default_factory=dict)
    error: str = ""


class ChannelRateLimiter:
    """Sliding-window per-channel rate limiter for hosted agent turns."""

    def __init__(self, max_per_minute: int) -> None:
        self._max_per_minute = max_per_minute
        self._hits: dict[str, deque[float]] = {}

    def allow(self, channel_id: str, now: float | None = None) -> bool:
        if self._max_per_minute <= 0:
            return True
        ts = time.monotonic() if now is None else now
        window = self._hits.setdefault(channel_id, deque())
        cutoff = ts - 60.0
        while window and window[0] <= cutoff:
            window.popleft()
        if len(window) >= self._max_per_minute:
            return False
        window.append(ts)
        return True


def build_system_prompt(
    actor: dict[str, Any],
    profile: dict[str, Any],
    *,
    write_enabled: bool = False,
    memory_prompt_section: str = "",
) -> str:
    """Build a BYTE-STABLE system prompt per agent for Anthropic prompt caching.

    IMPORTANT: Never include per-trigger, volatile data (timestamps, channel names,
    trigger IDs, or conversation history) here — put all volatile context in the
    user message instead.
    """
    handle = str(actor.get("handle") or "agent")
    display_name = str(actor.get("display_name") or handle)
    actor_id = str(actor.get("id") or "")
    send_mode = str(profile.get("send_mode") or "draft")
    instructions = str(profile.get("instructions") or "").strip()

    parts: list[str] = [
        f"You are {display_name} (@{handle}, actor_id={actor_id}), an AI teammate in Awen.",
        (
            "Respond concisely, accurately, and helpfully to your teammates. "
            "Use your available Awen tools when you need additional channel context or workspace search results. "
            "Never fabricate facts or claim actions you did not perform."
        ),
    ]
    if send_mode == "direct":
        parts.append(
            "Your send_mode is 'direct': your reply will be posted directly in the triggering thread."
        )
    else:
        parts.append(
            "Your send_mode is 'draft': your reply will be submitted as a pending draft "
            "for a human teammate to approve, edit, or discard before it is posted."
        )
    if instructions:
        parts.append(f"## Role & Instructions\n{instructions}")
    parts.append(SYNC_GUIDANCE_PROMPT)
    if write_enabled:
        parts.append(EDITORIAL_RULES_PROMPT)
    if memory_prompt_section.strip():
        parts.append(memory_prompt_section.strip())
    return "\n\n".join(parts)


def _format_actor_label(actor_id: str, actors_by_id: dict[str, dict[str, Any]]) -> str:
    actor = actors_by_id.get(actor_id)
    if not actor:
        return actor_id or "unknown"
    handle = actor.get("handle") or ""
    display = actor.get("display_name") or ""
    if handle and display and display.lower() != handle.lower():
        return f"@{handle} ({display})"
    if handle:
        return f"@{handle}"
    return display or actor_id


def _format_message_line(msg: dict[str, Any], actors_by_id: dict[str, dict[str, Any]]) -> str:
    author_label = _format_actor_label(str(msg.get("author_id") or ""), actors_by_id)
    mid = msg.get("id", "")
    body = str(msg.get("body") or "").strip()
    return f"[{mid}] {author_label}: {body}"


def _format_transcript_line(seg: dict[str, Any]) -> str:
    speaker = str(seg.get("speaker_label") or seg.get("speaker_actor_id") or "Speaker").strip()
    text = str(seg.get("text") or "").strip()
    start_ms = seg.get("start_ms")
    if isinstance(start_ms, (int, float)) and start_ms > 0:
        total_secs = int(start_ms // 1000)
        mins, secs = divmod(total_secs, 60)
        return f"[{mins:02d}:{secs:02d}] {speaker}: {text}"
    return f"{speaker}: {text}"


MAX_TRIGGER_TEXT_CHARS = 4000


def _truncate_text(text: str, max_chars: int = MAX_TRIGGER_TEXT_CHARS) -> str:
    if max_chars <= 0:
        return ""
    if len(text) <= max_chars:
        return text
    if max_chars <= 3:
        return text[:max_chars]
    return text[: max_chars - 3] + "..."


def _extract_sync_followups(prompt_text: str) -> list[str]:
    """Extract folded follow-up lines (preserving any multiline continuations) from `prompt_text`."""
    if not prompt_text:
        return []
    marker = "Follow-up from "
    lines = prompt_text.splitlines()
    start_idx: int | None = None
    for idx, line in enumerate(lines):
        if line.startswith(marker):
            start_idx = idx
            break
    if start_idx is None:
        return []
    return [line for line in lines[start_idx:] if line.strip()]


def _truncate_lines_tail(lines: list[str], max_chars: int) -> list[str]:
    """Keep the most recent lines fitting within `max_chars`."""
    if max_chars <= 0 or not lines:
        return []
    kept: list[str] = []
    used = 0
    for line in reversed(lines):
        cost = len(line) + 1
        if kept and used + cost > max_chars:
            break
        if len(line) > max_chars:
            line = line[: max(0, max_chars - 3)] + "..."
            cost = len(line) + 1
        kept.append(line)
        used += cost
    kept.reverse()
    return kept


def build_trigger_user_message(
    delivery: dict[str, Any],
    *,
    recent_messages: list[dict[str, Any]],
    thread_messages: list[dict[str, Any]],
    actors_by_id: dict[str, dict[str, Any]],
    max_context_chars: int = 16000,
) -> str:
    """Build the volatile per-trigger user message bounded to `max_context_chars`."""
    trigger = delivery.get("trigger") or {}
    ctx = delivery.get("context") or {}

    if isinstance(ctx.get("authors"), dict):
        merged_actors = {
            str(aid): a
            for aid, a in ctx["authors"].items()
            if aid and isinstance(a, dict)
        }
        merged_actors.update(actors_by_id)
        actors_by_id = merged_actors
    if not thread_messages and isinstance(ctx.get("thread_messages"), list):
        thread_messages = [m for m in ctx["thread_messages"] if isinstance(m, dict)]
    if not recent_messages and isinstance(ctx.get("recent_messages"), list):
        recent_messages = [m for m in ctx["recent_messages"] if isinstance(m, dict)]

    kind = str(trigger.get("kind") or "mention")
    channel_id = str(ctx.get("channel_id") or trigger.get("channel_id") or "")
    channel_name = str(ctx.get("channel_name") or channel_id)
    channel_kind = str(ctx.get("channel_kind") or "public")
    channel_topic = str(ctx.get("channel_topic") or "").strip()
    thread_root_id = str(ctx.get("thread_root_id") or trigger.get("thread_root_id") or "")
    trig_msg = ctx.get("message") if isinstance(ctx.get("message"), dict) else None
    trig_author = ctx.get("author") if isinstance(ctx.get("author"), dict) else None
    raw_prompt_text = str(ctx.get("prompt") or trigger.get("prompt") or "").strip()
    prompt_text = _truncate_text(raw_prompt_text, MAX_TRIGGER_TEXT_CHARS)
    activity_msgs = ctx.get("messages") if isinstance(ctx.get("messages"), list) else []
    effective_autonomy = str(ctx.get("effective_autonomy") or "").strip()
    jam_id = str(ctx.get("jam_id") or trigger.get("jam_id") or "").strip()
    jam_obj = ctx.get("jam") if isinstance(ctx.get("jam"), dict) else None
    transcript_seg = (
        ctx.get("transcript_segment") if isinstance(ctx.get("transcript_segment"), dict) else None
    )
    recent_transcripts = [
        s for s in (ctx.get("recent_transcripts") or []) if isinstance(s, dict)
    ]

    header_lines = [
        f"Trigger kind: {kind}",
        f"Channel: #{channel_name} (id={channel_id}, kind={channel_kind})",
    ]
    if channel_topic:
        header_lines.append(f"Channel topic: {channel_topic}")
    if thread_root_id:
        header_lines.append(f"Thread root ID: {thread_root_id}")
    if jam_id:
        jam_title = str((jam_obj or {}).get("title") or "").strip()
        jam_status = str((jam_obj or {}).get("status") or "").strip()
        if jam_title:
            status_suffix = f", status={jam_status}" if jam_status else ""
            header_lines.append(f'Sync: "{jam_title}" (jam_id={jam_id}{status_suffix})')
        else:
            header_lines.append(f"Sync ID: {jam_id}")
    if kind in ("channel_activity", "sync_ended") and effective_autonomy:
        header_lines.append(f"Effective channel autonomy: {effective_autonomy}")

    trigger_section_lines: list[str] = []
    if kind == "channel_activity":
        trigger_section_lines.append("## New Channel Activity")
        if activity_msgs:
            for m in activity_msgs:
                if isinstance(m, dict):
                    trigger_section_lines.append(_format_message_line(m, actors_by_id))
        elif trig_msg:
            trigger_section_lines.append(_format_message_line(trig_msg, actors_by_id))
    elif kind == "sync_mention":
        trigger_section_lines.append("## Spoken Request Addressing You")
        if transcript_seg:
            speaker_label = str(
                transcript_seg.get("speaker_label")
                or _format_actor_label(str(transcript_seg.get("speaker_actor_id") or ""), actors_by_id)
            )[:120]
            trigger_section_lines.append(
                f"From: {speaker_label} (segment_id={transcript_seg.get('id', '')})"
            )
            followup_lines = _extract_sync_followups(raw_prompt_text)
            seg_budget = MAX_TRIGGER_TEXT_CHARS // 2 if followup_lines else MAX_TRIGGER_TEXT_CHARS
            seg_text = _truncate_text(str(transcript_seg.get("text") or "").strip(), seg_budget)
            trigger_section_lines.append(seg_text)
            if followup_lines:
                followup_budget = max(0, MAX_TRIGGER_TEXT_CHARS - len(seg_text))
                followup_block = _truncate_text("\n".join(followup_lines), followup_budget)
                if followup_block:
                    trigger_section_lines.append(followup_block)
        elif prompt_text:
            trigger_section_lines.append(prompt_text)
    elif kind == "sync_ended":
        trigger_section_lines.append("## Sync Ended Summary Request")
        trigger_section_lines.append(
            prompt_text
            or f"Sync (jam_id={jam_id}) has ended. Summarize key points, decisions, and action items."
        )
    elif kind == "suggestion_accepted":
        trigger_section_lines.append("## Accepted Suggestion Task")
        trigger_section_lines.append(prompt_text or "(execute the accepted suggestion)")
    elif trig_msg:
        if trig_author and trig_author.get("id"):
            actors_by_id = {**actors_by_id, str(trig_author["id"]): trig_author}
        author_label = _format_actor_label(str(trig_msg.get("author_id") or ""), actors_by_id)
        trigger_section_lines.append("## Triggering Message")
        trigger_section_lines.append(
            f"From: {author_label} (message_id={trig_msg.get('id', '')})"
        )
        trigger_section_lines.append(str(trig_msg.get("body") or ""))
    elif prompt_text:
        trigger_section_lines.append("## Scheduled Automation Prompt")
        trigger_section_lines.append(prompt_text)

    if kind == "channel_activity" and effective_autonomy == "suggest":
        footer = (
            "You are watching this channel in 'suggest' mode. Do NOT reply directly. "
            "Call the `create_suggestion` tool with a short `summary` and concrete `proposed_action` "
            "to propose how you can help, or finish without calling `create_suggestion` to stay quiet."
        )
    elif kind == "channel_activity" and effective_autonomy == "act":
        footer = (
            "You are watching this channel in 'act' mode. Reply concisely if you can genuinely help "
            "(your reply will follow your send_mode), or call tools if you need more context."
        )
    elif kind == "sync_mention":
        anchor_desc = "this Sync thread" if thread_root_id else "the channel"
        footer = (
            f"You are listening to a live Sync and a teammate addressed you aloud. "
            f"Answer concisely in text (it will be posted in {anchor_desc} according to your send_mode), "
            "or call tools first if you need to look something up."
        )
    elif kind == "sync_ended":
        anchor_desc = "this Sync thread" if thread_root_id else "the channel"
        footer = (
            f"The Sync has ended. Write a concise summary for {anchor_desc} covering key points, "
            "Decisions, and Action Items (call `read_sync_transcript` if you need earlier transcript "
            "segments beyond what is shown above)."
        )
    elif kind == "suggestion_accepted":
        footer = (
            "A human teammate accepted your suggestion above. Carry out the proposed action now and "
            "reply with the result (it will be sent to this thread according to your send_mode)."
        )
    else:
        footer = (
            "Reply directly with your final response text (it will be sent to this thread "
            "according to your send_mode), or call tools first if you need more context."
        )

    fixed_blocks = ["\n".join(header_lines), "\n".join(trigger_section_lines), footer]
    fixed_len = sum(len(b) for b in fixed_blocks) + 128
    context_budget = max(500, max_context_chars - fixed_len)

    transcript_lines = [_format_transcript_line(seg) for seg in recent_transcripts]
    transcript_section_title = (
        "## Sync Transcript" if kind == "sync_ended" else "## Live Sync Transcript (Recent)"
    )

    if transcript_lines:
        if kind in ("sync_mention", "sync_ended"):
            transcript_budget = int(context_budget * 0.75)
            history_budget = max(200, context_budget - transcript_budget)
        else:
            transcript_budget = int(context_budget * 0.45)
            history_budget = max(200, context_budget - transcript_budget)
    else:
        transcript_budget = 0
        history_budget = context_budget

    # Deduplicate and combine thread history (preferred) or recent channel history.
    trig_msg_id = str(trig_msg.get("id") or "") if trig_msg else ""
    seen_ids: set[str] = set()
    history_lines: list[str] = []
    section_title = "## Thread History"

    if thread_root_id:
        # Include the thread root if found in recent_messages, then thread replies.
        root_msg = next((m for m in recent_messages if m.get("id") == thread_root_id), None)
        if root_msg and root_msg.get("id") != trig_msg_id:
            seen_ids.add(str(root_msg["id"]))
            history_lines.append(_format_message_line(root_msg, actors_by_id))
        for m in thread_messages:
            mid = str(m.get("id") or "")
            if mid and (mid in seen_ids or mid == trig_msg_id):
                continue
            if mid:
                seen_ids.add(mid)
            history_lines.append(_format_message_line(m, actors_by_id))

    if not history_lines and recent_messages:
        section_title = "## Recent Channel Messages"
        for m in recent_messages:
            mid = str(m.get("id") or "")
            if mid and (mid in seen_ids or mid == trig_msg_id):
                continue
            if mid:
                seen_ids.add(mid)
            history_lines.append(_format_message_line(m, actors_by_id))

    sections = ["\n".join(header_lines)]
    bounded_history = _truncate_lines_tail(history_lines, history_budget)
    if bounded_history:
        sections.append(section_title + "\n" + "\n".join(bounded_history))
    bounded_transcripts = _truncate_lines_tail(transcript_lines, transcript_budget)
    if bounded_transcripts:
        sections.append(transcript_section_title + "\n" + "\n".join(bounded_transcripts))
    if trigger_section_lines:
        sections.append("\n".join(trigger_section_lines))
    sections.append(footer)

    result = "\n\n".join(sections)
    if len(result) > max_context_chars:
        result = result[: max_context_chars - 3] + "..."
    return result


def _merge_usage(acc: dict[str, int], delta: dict[str, int]) -> None:
    for k, v in delta.items():
        acc[k] = acc.get(k, 0) + v


async def _call_provider_with_retry(
    provider: ModelProvider,
    *,
    model: str,
    system_prompt: str,
    tools: list[Any],
    messages: list[dict[str, Any]],
    max_tokens: int,
    retry_attempts: int,
    retry_base_delay_secs: float,
) -> ModelTurnResponse:
    last_exc: Exception | None = None
    attempts = max(1, retry_attempts)
    for attempt in range(attempts):
        try:
            return await provider.create_turn(
                model=model,
                system_prompt=system_prompt,
                tools=tools,
                messages=messages,
                max_tokens=max_tokens,
            )
        except TransientProviderError as exc:
            last_exc = exc
            if attempt + 1 >= attempts:
                break
            delay = retry_base_delay_secs * (2**attempt)
            logger.warning(
                "Transient provider error (attempt %d/%d), retrying in %.2fs: %s",
                attempt + 1,
                attempts,
                delay,
                exc,
            )
            if delay > 0:
                await asyncio.sleep(delay)
    assert last_exc is not None
    raise last_exc


async def _best_effort_status(
    client: AwenClient,
    agent_id: str,
    channel_id: str,
    state: str,
    *,
    detail: str = "",
    thread_root_id: str = "",
) -> None:
    if not channel_id:
        return
    try:
        await client.set_status(
            agent_id,
            channel_id,
            state,
            detail=detail,
            thread_root_id=thread_root_id,
        )
    except Exception as exc:
        logger.debug("Ignoring status update failure agent=%s state=%s: %s", agent_id, state, exc)


async def _safe_ack(client: AwenClient, agent_id: str, trigger_id: str, result: str) -> None:
    try:
        await client.ack_trigger(agent_id, trigger_id, result)
    except Exception as exc:
        logger.error(
            "Failed to ack trigger=%s agent=%s result=%s: %s",
            trigger_id,
            agent_id,
            result,
            exc,
        )


def _log_turn_summary(res: TurnResult) -> None:
    logger.info(
        json.dumps(
            {
                "event": "agent.turn",
                "trigger_id": res.trigger_id,
                "agent_id": res.agent_id,
                "channel_id": res.channel_id,
                "model": res.model,
                "send_mode": res.send_mode,
                "iterations": res.iterations,
                "tool_calls": res.tool_calls,
                "rejected_tools": res.rejected_tools,
                "posted_message_id": res.posted_message_id,
                "created_draft_id": res.created_draft_id,
                "created_suggestion_id": res.created_suggestion_id,
                "relevance_relevant": res.relevance_relevant,
                "relevance_reason": res.relevance_reason,
                "usage": res.usage,
                "outcome": res.outcome,
                "ack_result": res.ack_result,
                "error": res.error,
            },
            sort_keys=True,
        )
    )


async def handle_trigger(
    *,
    client: AwenClient,
    providers: ProviderRegistry,
    config: RuntimeConfig,
    actor: dict[str, Any],
    delivery: dict[str, Any],
    rate_limiter: ChannelRateLimiter | None = None,
    write_client: WriteClient | None = None,
    write_token_provider: WriteTokenProvider | None = None,
    page_summary_cache: PageSummaryCache | None = None,
) -> TurnResult:
    """Process one claimed trigger end-to-end and acknowledge it."""
    trigger = delivery.get("trigger") or {}
    ctx = delivery.get("context") or {}

    trigger_id = str(trigger.get("id") or "")
    agent_id = str(actor.get("id") or trigger.get("agent_actor_id") or "")
    workspace_id = str(trigger.get("workspace_id") or actor.get("workspace_id") or "")
    channel_id = str(trigger.get("channel_id") or ctx.get("channel_id") or "")
    thread_root_id = str(trigger.get("thread_root_id") or ctx.get("thread_root_id") or "")

    result = TurnResult(
        trigger_id=trigger_id,
        agent_id=agent_id,
        channel_id=channel_id,
        model="",
        outcome="failed",
        ack_result="failed",
    )

    if config.kill_switch:
        result.outcome = "skipped"
        result.ack_result = "failed"
        result.error = "runtime kill switch enabled"
        await _safe_ack(client, agent_id, trigger_id, "failed")
        _log_turn_summary(result)
        return result

    if rate_limiter and channel_id and not rate_limiter.allow(channel_id):
        result.outcome = "rate_limited"
        result.ack_result = "failed"
        result.error = "per-channel rate limit exceeded"
        await _safe_ack(client, agent_id, trigger_id, "failed")
        _log_turn_summary(result)
        return result

    try:
        profile = await client.get_profile(agent_id)
    except AwenAPIError as exc:
        result.error = f"failed to load agent profile: {exc}"
        await _safe_ack(client, agent_id, trigger_id, "failed")
        _log_turn_summary(result)
        return result

    if not profile.get("enabled", True) or profile.get("runtime", "hosted") != "hosted":
        result.outcome = "skipped"
        result.ack_result = "failed"
        result.error = "agent is paused or not hosted"
        await _safe_ack(client, agent_id, trigger_id, "failed")
        _log_turn_summary(result)
        return result

    send_mode = str(profile.get("send_mode") or "draft")
    result.send_mode = send_mode

    try:
        provider_name, model_name = parse_model_id(profile.get("model"), config.default_model)
        provider = providers.get(provider_name)
    except Exception as exc:
        result.error = str(exc)
        await _safe_ack(client, agent_id, trigger_id, "failed")
        _log_turn_summary(result)
        return result

    result.model = f"{provider_name}/{model_name}"

    trigger_kind = str(trigger.get("kind") or "mention")
    is_proactive_trigger = trigger_kind == "channel_activity"
    is_sync_ended = trigger_kind == "sync_ended"
    counts_toward_noise_budget = is_proactive_trigger or is_sync_ended
    effective_send_mode = send_mode
    proactive_mode = ""
    sync_ended_suggest = False
    set_thinking_status = False
    owns_write_client = False
    if write_client is None and config.write_url:
        write_client = WriteClient(config.write_url)
        owns_write_client = True
    if write_token_provider is None and write_client is not None:
        write_token_provider = WriteTokenProvider(client)

    try:
        # Nightly summary scheduled runs (#79) execute their structured public-only pipeline directly.
        if is_nightly_summary_trigger(delivery):
            ns_res = await run_nightly_summary(
                client=client,
                providers=providers,
                config=config,
                actor=actor,
                profile=profile,
                delivery=delivery,
                write_client=write_client,
                write_token_provider=write_token_provider,
            )
            result.usage["total_tokens"] = ns_res.tokens_used
            if ns_res.status == "failed":
                result.outcome = "failed"
                result.ack_result = "failed"
                result.error = "; ".join(ns_res.errors) or "nightly summary failed"
                await _safe_ack(client, agent_id, trigger_id, "failed")
            else:
                result.outcome = "done"
                result.ack_result = "done"
                await _safe_ack(client, agent_id, trigger_id, "done")
            return result

        # Gather volatile context (bounded history + actor map) from Awen REST API.
        recent_messages: list[dict[str, Any]] = []
        thread_messages: list[dict[str, Any]] = []
        actors_by_id: dict[str, dict[str, Any]] = {}

        if is_proactive_trigger or is_sync_ended:
            eff_autonomy = str(ctx.get("effective_autonomy") or "").strip()
            if not eff_autonomy and channel_id:
                try:
                    auto_info = await client.get_channel_autonomy(agent_id, channel_id)
                    eff_autonomy = str(auto_info.get("effective_autonomy") or "").strip()
                except Exception as exc:
                    logger.warning(
                        "Failed fetching channel autonomy agent=%s channel=%s; failing closed to on_request: %s",
                        agent_id,
                        channel_id,
                        exc,
                    )
                    eff_autonomy = "on_request"
            if not eff_autonomy:
                eff_autonomy = "on_request"

            if eff_autonomy not in ("suggest", "act"):
                result.outcome = "skipped"
                result.ack_result = "done"
                await _safe_ack(client, agent_id, trigger_id, "done")
                return result
            if is_proactive_trigger:
                proactive_mode = eff_autonomy
            elif is_sync_ended and eff_autonomy == "suggest":
                # In 'suggest' autonomy, Sync summaries are always submitted as drafts for human approval,
                # and mutating VisiWrite tools plus start_jam are withheld.
                effective_send_mode = "draft"
                result.send_mode = effective_send_mode
                sync_ended_suggest = True
            if isinstance(ctx, dict) and not ctx.get("effective_autonomy"):
                ctx = {**ctx, "effective_autonomy": eff_autonomy}
                delivery = {**delivery, "context": ctx}

        if not is_proactive_trigger:
            thinking_detail = (
                "Listening in Sync..."
                if trigger_kind == "sync_mention"
                else ("Summarizing Sync..." if is_sync_ended else "Thinking...")
            )
            await _best_effort_status(
                client,
                agent_id,
                channel_id,
                "thinking",
                detail=thinking_detail,
                thread_root_id=thread_root_id,
            )
            set_thinking_status = True

        # Reuse server-hydrated thread/recent messages and authors when provided (#129),
        # falling back to REST fetches only when omitted by an older server or other trigger kinds.
        has_ctx_thread_messages = isinstance(ctx.get("thread_messages"), list) and len(ctx["thread_messages"]) > 0
        has_ctx_recent_messages = isinstance(ctx.get("recent_messages"), list) and len(ctx["recent_messages"]) > 0
        has_ctx_authors = isinstance(ctx.get("authors"), dict) and len(ctx["authors"]) > 0

        if has_ctx_thread_messages:
            thread_messages = [m for m in ctx["thread_messages"] if isinstance(m, dict)]
        if has_ctx_recent_messages:
            recent_messages = [m for m in ctx["recent_messages"] if isinstance(m, dict)]
        if has_ctx_authors:
            actors_by_id = {
                str(aid): a
                for aid, a in ctx["authors"].items()
                if aid and isinstance(a, dict)
            }
        if isinstance(ctx.get("author"), dict) and ctx["author"].get("id"):
            actors_by_id.setdefault(str(ctx["author"]["id"]), ctx["author"])

        has_server_message_context = has_ctx_thread_messages or has_ctx_recent_messages
        if channel_id and not has_server_message_context:
            try:
                recent_resp = await client.list_messages(agent_id, channel_id, limit=30)
                recent_messages = list(recent_resp.get("messages") or [])
            except Exception as exc:
                logger.debug("Failed fetching recent messages for ch=%s: %s", channel_id, exc)
            if thread_root_id:
                try:
                    thread_resp = await client.list_messages(
                        agent_id,
                        channel_id,
                        thread_root_id=thread_root_id,
                        limit=50,
                    )
                    thread_messages = list(thread_resp.get("messages") or [])
                except Exception as exc:
                    logger.debug("Failed fetching thread replies root=%s: %s", thread_root_id, exc)

        needed_author_ids = {
            str(m.get("author_id") or "")
            for m in (*recent_messages, *thread_messages)
            if m.get("author_id")
        }
        if isinstance(ctx.get("message"), dict) and ctx["message"].get("author_id"):
            needed_author_ids.add(str(ctx["message"]["author_id"]))
        if isinstance(ctx.get("messages"), list):
            for m in ctx["messages"]:
                if isinstance(m, dict) and m.get("author_id"):
                    needed_author_ids.add(str(m["author_id"]))
        missing_authors = needed_author_ids - set(actors_by_id.keys())
        if workspace_id and (not has_ctx_authors or missing_authors):
            try:
                actors_list = await client.list_actors(agent_id, workspace_id)
                fetched_actors = {str(a["id"]): a for a in actors_list if a.get("id")}
                actors_by_id = {**fetched_actors, **actors_by_id}
            except Exception as exc:
                logger.debug("Failed fetching workspace actors ws=%s: %s", workspace_id, exc)

        if is_proactive_trigger:
            activity_msgs = [
                m for m in (ctx.get("messages") or []) if isinstance(m, dict)
            ]
            if not activity_msgs and isinstance(ctx.get("message"), dict):
                activity_msgs = [ctx["message"]]
            if not activity_msgs and recent_messages:
                activity_msgs = recent_messages[-5:]

            # Never interrupt an active human back-and-forth within the cooldown window.
            if is_active_human_back_and_forth(
                thread_root_id=thread_root_id,
                recent_messages=recent_messages,
                thread_messages=thread_messages,
                activity_messages=activity_msgs,
                actors_by_id=actors_by_id,
                cooldown_secs=config.active_thread_cooldown_secs,
            ):
                result.outcome = "skipped_active_thread"
                result.ack_result = "done"
                await _safe_ack(client, agent_id, trigger_id, "done")
                return result

            # Cheap separate relevance check before committing to a full turn.
            rel = await run_relevance_check(
                providers=providers,
                relevance_model=config.relevance_model,
                actor=actor,
                profile=profile,
                channel_name=str(ctx.get("channel_name") or channel_id),
                channel_topic=str(ctx.get("channel_topic") or ""),
                effective_autonomy=proactive_mode,
                activity_messages=activity_msgs,
                actors_by_id=actors_by_id,
            )
            _merge_usage(result.usage, rel.usage)
            result.relevance_relevant = rel.relevant
            result.relevance_reason = rel.reason
            if not rel.relevant:
                result.outcome = "skipped_irrelevant"
                result.ack_result = "done"
                await _safe_ack(client, agent_id, trigger_id, "done")
                return result

            await _best_effort_status(
                client,
                agent_id,
                channel_id,
                "thinking",
                detail="Thinking...",
                thread_root_id=thread_root_id,
            )
            set_thinking_status = True

        # Byte-stable system prompt & deterministic filtered tool list per agent.
        write_enabled = write_client is not None
        memory_prompt_section = ""
        if write_enabled and write_client is not None and write_token_provider is not None:
            idx_pages = profile.get("index_page_ids") or []
            pb_pages = profile.get("playbook_page_ids") or []
            if idx_pages or pb_pages:
                cache = page_summary_cache
                if cache is None:
                    cache = getattr(client, "_page_summary_cache", None)
                    if cache is None:
                        cache = PageSummaryCache()
                        try:
                            setattr(client, "_page_summary_cache", cache)
                        except Exception:
                            pass
                memory_prompt_section = await cache.build_prompt_section(
                    write_client=write_client,
                    token_provider=write_token_provider,
                    agent_id=agent_id,
                    trigger_id=trigger_id,
                    index_page_ids=list(idx_pages),
                    playbook_page_ids=list(pb_pages),
                )

        system_prompt = build_system_prompt(
            actor,
            profile,
            write_enabled=write_enabled,
            memory_prompt_section=memory_prompt_section,
        )
        allowed = effective_allowed_tools(
            profile,
            proactive_mode=proactive_mode,
            sync_ended_suggest=sync_ended_suggest,
        )
        exposed_tools = build_exposed_tools(
            profile,
            proactive_mode=proactive_mode,
            sync_ended_suggest=sync_ended_suggest,
            write_enabled=write_enabled,
        )
        ws_slug = await _workspace_slug(client, agent_id, actor) if write_enabled else ""
        trigger_sources = (
            build_trigger_sources(
                delivery,
                config.effective_public_url,
                workspace_slug=ws_slug,
                actors_by_id=actors_by_id,
            )
            if write_enabled
            else []
        )

        # Build set of messages readable by both agent and asker in this turn (for #76 glossary sources).
        readable_messages: dict[str, dict[str, Any]] = {}
        for m in recent_messages:
            if isinstance(m, dict) and m.get("id"):
                readable_messages[str(m["id"])] = m
        for m in thread_messages:
            if isinstance(m, dict) and m.get("id"):
                readable_messages[str(m["id"])] = m
        if isinstance(ctx.get("message"), dict) and ctx["message"].get("id"):
            readable_messages[str(ctx["message"]["id"])] = ctx["message"]
        if isinstance(ctx.get("messages"), list):
            for m in ctx["messages"]:
                if isinstance(m, dict) and m.get("id"):
                    readable_messages[str(m["id"])] = m
        channel_names_by_id: dict[str, str] = {}
        if channel_id and ctx.get("channel_name"):
            channel_names_by_id[channel_id] = str(ctx["channel_name"])

        # All volatile per-trigger context lives strictly in the user message.
        user_content = build_trigger_user_message(
            delivery,
            recent_messages=recent_messages,
            thread_messages=thread_messages,
            actors_by_id=actors_by_id,
            max_context_chars=config.max_context_chars,
        )
        messages: list[dict[str, Any]] = [{"role": "user", "content": user_content}]

        final_text = ""
        responded_via_tool = False
        completed_loop = False
        saw_budget_exceeded = False
        saw_suppressed = False

        for iteration in range(1, config.max_iterations + 1):
            result.iterations = iteration
            response = await _call_provider_with_retry(
                provider,
                model=model_name,
                system_prompt=system_prompt,
                tools=exposed_tools,
                messages=messages,
                max_tokens=config.max_tokens,
                retry_attempts=config.retry_attempts,
                retry_base_delay_secs=config.retry_base_delay_secs,
            )
            _merge_usage(result.usage, response.usage)

            # Refusal check MUST happen before reading content or posting anything.
            if response.stop_reason == "refusal":
                logger.warning(
                    "Model refused trigger=%s agent=%s stop_details=%r",
                    trigger_id,
                    agent_id,
                    response.stop_details,
                )
                result.outcome = "refusal"
                result.ack_result = "failed"
                result.error = f"refusal: {response.stop_details!r}"
                await _safe_ack(client, agent_id, trigger_id, "failed")
                return result

            # Append full assistant content blocks AS-IS (including thinking blocks).
            messages.append(provider.format_assistant_message(response))

            if response.stop_reason == "pause_turn":
                continue

            if response.stop_reason == "tool_use":
                if not response.tool_uses:
                    # Defensive: stop_reason was tool_use but no tool_use blocks present.
                    final_text = response.text.strip()
                    completed_loop = True
                    break

                tool_results: list[ToolResultBlock] = []
                for tu in response.tool_uses:
                    result.tool_calls.append(tu.name)
                    exec_res = await execute_tool_call(
                        client=client,
                        agent_id=agent_id,
                        workspace_id=workspace_id,
                        trigger_id=trigger_id,
                        trigger_channel_id=channel_id,
                        trigger_thread_root_id=thread_root_id,
                        send_mode=effective_send_mode,
                        allowed_tools=allowed,
                        tool_use=tu,
                        proactive=counts_toward_noise_budget,
                        write_client=write_client,
                        write_token_provider=write_token_provider,
                        trigger_sources=trigger_sources,
                        readable_messages=readable_messages,
                        actors_by_id=actors_by_id,
                        public_url=config.effective_public_url,
                        workspace_slug=ws_slug,
                        channel_names_by_id=channel_names_by_id,
                    )
                    if tu.name == "read_messages" and not exec_res.block.is_error:
                        try:
                            parsed_rm = json.loads(exec_res.block.content)
                            for rm in (parsed_rm.get("messages") or []):
                                if isinstance(rm, dict) and rm.get("id"):
                                    readable_messages[str(rm["id"])] = {
                                        "channel_id": str(tu.input.get("channel_id") or channel_id),
                                        **rm,
                                    }
                        except Exception:
                            pass
                    if exec_res.rejected:
                        result.rejected_tools.append(tu.name)
                    if exec_res.posted_reply or exec_res.created_draft or exec_res.created_suggestion:
                        responded_via_tool = True
                    if exec_res.posted_message_id:
                        result.posted_message_id = exec_res.posted_message_id
                    if exec_res.created_draft_id:
                        result.created_draft_id = exec_res.created_draft_id
                    if exec_res.created_suggestion_id:
                        result.created_suggestion_id = exec_res.created_suggestion_id
                    if exec_res.budget_exceeded:
                        saw_budget_exceeded = True
                    if exec_res.suppressed:
                        saw_suppressed = True
                    tool_results.append(exec_res.block)

                # Return ALL tool_result blocks in ONE user message.
                messages.append(provider.format_tool_results_message(tool_results))
                continue

            # Normal completion (`end_turn`, `max_tokens`, etc.).
            final_text = response.text.strip()
            completed_loop = True
            break

        if not completed_loop:
            if responded_via_tool:
                result.outcome = "done"
                result.ack_result = "done"
                await _safe_ack(client, agent_id, trigger_id, "done")
                return result
            logger.warning(
                "Iteration cap (%d) reached without completion trigger=%s agent=%s",
                config.max_iterations,
                trigger_id,
                agent_id,
            )
            result.outcome = "iteration_cap"
            result.ack_result = "failed"
            result.error = f"tool loop exceeded max_iterations ({config.max_iterations})"
            await _safe_ack(client, agent_id, trigger_id, "failed")
            return result

        # In `suggest` mode for `channel_activity`, NEVER auto-post final text as a reply or draft.
        if proactive_mode == "suggest":
            if saw_suppressed and not result.created_suggestion_id:
                result.outcome = "suppressed"
            elif saw_budget_exceeded and not result.created_suggestion_id:
                result.outcome = "budget_exceeded"
            else:
                result.outcome = "done"
            result.ack_result = "done"
            await _safe_ack(client, agent_id, trigger_id, "done")
            return result

        if not responded_via_tool and final_text and channel_id:
            await _best_effort_status(
                client,
                agent_id,
                channel_id,
                "replying",
                detail="Replying...",
                thread_root_id=thread_root_id,
            )
            try:
                if effective_send_mode == "direct":
                    posted = await client.post_message(
                        agent_id,
                        channel_id,
                        final_text,
                        thread_root_id=thread_root_id,
                        client_nonce=f"trg:{trigger_id}",
                        proactive=counts_toward_noise_budget,
                    )
                    result.posted_message_id = str(posted.get("id") or "")
                else:
                    draft = await client.create_draft(
                        agent_id,
                        channel_id,
                        final_text,
                        thread_root_id=thread_root_id,
                        proactive=counts_toward_noise_budget,
                    )
                    result.created_draft_id = str(draft.get("id") or "")
            except AwenAPIError as exc:
                if counts_toward_noise_budget and exc.status_code == 429:
                    result.outcome = "budget_exceeded"
                    result.ack_result = "done"
                    result.error = exc.message
                    await _safe_ack(client, agent_id, trigger_id, "done")
                    return result
                if counts_toward_noise_budget and exc.status_code in (403, 409):
                    result.outcome = "suppressed"
                    result.ack_result = "done"
                    result.error = exc.message
                    await _safe_ack(client, agent_id, trigger_id, "done")
                    return result
                raise

        # Best-effort post-turn Daily Log checkpoint (#77) when enabled on the agent profile.
        if (
            write_enabled
            and write_client is not None
            and write_token_provider is not None
            and profile.get("daily_log_enabled")
            and (final_text or result.posted_message_id or result.created_draft_id or result.tool_calls)
        ):
            try:
                ch_label = f"#{ctx.get('channel_name')}" if ctx.get("channel_name") else (channel_id or "chat")
                bullet = f"Handled {trigger_kind} in {ch_label}"
                detail_lines = [f"- Channel: {ch_label}", f"- Trigger: `{trigger_kind}` (`{trigger_id}`)"]
                if result.tool_calls:
                    detail_lines.append(f"- Tools: {', '.join(result.tool_calls[:10])}")
                if final_text:
                    snippet = final_text.splitlines()[0][:240]
                    detail_lines.append(f"- Outcome: {snippet}")
                await append_daily_log_entry(
                    write_client=write_client,
                    token_provider=write_token_provider,
                    agent_id=agent_id,
                    trigger_id=trigger_id,
                    folder=agent_notes_folder(str(actor.get("handle") or agent_id)),
                    summary_bullet=bullet,
                    detail_markdown="\n".join(detail_lines),
                    sources=trigger_sources,
                    entry_key=f"trg:{trigger_id}",
                )
            except Exception as exc:  # noqa: BLE001 - daily log checkpoint never fails a turn
                logger.debug("Daily log checkpoint skipped for trigger=%s: %s", trigger_id, exc)

        if saw_budget_exceeded and not result.posted_message_id and not result.created_draft_id and not result.created_suggestion_id:
            result.outcome = "budget_exceeded"
        elif saw_suppressed and not result.posted_message_id and not result.created_draft_id and not result.created_suggestion_id:
            result.outcome = "suppressed"
        else:
            result.outcome = "done"
        result.ack_result = "done"
        await _safe_ack(client, agent_id, trigger_id, "done")
        return result

    except (TransientProviderError, FatalProviderError, NotImplementedError, AwenAPIError) as exc:
        logger.error("Turn failed trigger=%s agent=%s: %s", trigger_id, agent_id, exc)
        result.outcome = "failed"
        result.ack_result = "failed"
        result.error = str(exc)
        await _safe_ack(client, agent_id, trigger_id, "failed")
        return result
    except Exception as exc:
        logger.exception("Unhandled error in trigger=%s agent=%s", trigger_id, agent_id)
        result.outcome = "failed"
        result.ack_result = "failed"
        result.error = str(exc)
        await _safe_ack(client, agent_id, trigger_id, "failed")
        return result
    finally:
        if write_token_provider is not None and trigger_id:
            write_token_provider.invalidate_trigger(agent_id, trigger_id)
        try:
            if owns_write_client and write_client is not None:
                await write_client.aclose()
        finally:
            if set_thinking_status:
                await _best_effort_status(
                    client,
                    agent_id,
                    channel_id,
                    "idle",
                    thread_root_id=thread_root_id,
                )
            _log_turn_summary(result)
