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

logger = logging.getLogger("awen.agent_runtime.runner")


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


def build_system_prompt(actor: dict[str, Any], profile: dict[str, Any]) -> str:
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

    kind = str(trigger.get("kind") or "mention")
    channel_id = str(ctx.get("channel_id") or trigger.get("channel_id") or "")
    channel_name = str(ctx.get("channel_name") or channel_id)
    channel_kind = str(ctx.get("channel_kind") or "public")
    channel_topic = str(ctx.get("channel_topic") or "").strip()
    thread_root_id = str(ctx.get("thread_root_id") or trigger.get("thread_root_id") or "")
    trig_msg = ctx.get("message") if isinstance(ctx.get("message"), dict) else None
    trig_author = ctx.get("author") if isinstance(ctx.get("author"), dict) else None
    prompt_text = str(ctx.get("prompt") or trigger.get("prompt") or "").strip()

    header_lines = [
        f"Trigger kind: {kind}",
        f"Channel: #{channel_name} (id={channel_id}, kind={channel_kind})",
    ]
    if channel_topic:
        header_lines.append(f"Channel topic: {channel_topic}")
    if thread_root_id:
        header_lines.append(f"Thread root ID: {thread_root_id}")

    trigger_section_lines: list[str] = []
    if trig_msg:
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

    footer = (
        "Reply directly with your final response text (it will be sent to this thread "
        "according to your send_mode), or call tools first if you need more context."
    )

    fixed_blocks = ["\n".join(header_lines), "\n".join(trigger_section_lines), footer]
    fixed_len = sum(len(b) for b in fixed_blocks) + 128
    history_budget = max(500, max_context_chars - fixed_len)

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

    await _best_effort_status(
        client,
        agent_id,
        channel_id,
        "thinking",
        detail="Thinking...",
        thread_root_id=thread_root_id,
    )

    try:
        # Gather volatile context (bounded history + actor map) from Awen REST API.
        recent_messages: list[dict[str, Any]] = []
        thread_messages: list[dict[str, Any]] = []
        actors_by_id: dict[str, dict[str, Any]] = {}

        if channel_id:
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
        if workspace_id:
            try:
                actors_list = await client.list_actors(agent_id, workspace_id)
                actors_by_id = {str(a["id"]): a for a in actors_list if a.get("id")}
            except Exception as exc:
                logger.debug("Failed fetching workspace actors ws=%s: %s", workspace_id, exc)

        # Byte-stable system prompt & deterministic filtered tool list per agent.
        system_prompt = build_system_prompt(actor, profile)
        allowed = effective_allowed_tools(profile)
        exposed_tools = build_exposed_tools(profile)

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
                        send_mode=send_mode,
                        allowed_tools=allowed,
                        tool_use=tu,
                    )
                    if exec_res.rejected:
                        result.rejected_tools.append(tu.name)
                    if exec_res.posted_reply or exec_res.created_draft:
                        responded_via_tool = True
                    if exec_res.posted_message_id:
                        result.posted_message_id = exec_res.posted_message_id
                    if exec_res.created_draft_id:
                        result.created_draft_id = exec_res.created_draft_id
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

        if not responded_via_tool and final_text and channel_id:
            await _best_effort_status(
                client,
                agent_id,
                channel_id,
                "replying",
                detail="Replying...",
                thread_root_id=thread_root_id,
            )
            if send_mode == "direct":
                posted = await client.post_message(
                    agent_id,
                    channel_id,
                    final_text,
                    thread_root_id=thread_root_id,
                    client_nonce=f"trg:{trigger_id}",
                )
                result.posted_message_id = str(posted.get("id") or "")
            else:
                draft = await client.create_draft(
                    agent_id,
                    channel_id,
                    final_text,
                    thread_root_id=thread_root_id,
                )
                result.created_draft_id = str(draft.get("id") or "")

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
        await _best_effort_status(
            client,
            agent_id,
            channel_id,
            "idle",
            thread_root_id=thread_root_id,
        )
        _log_turn_summary(result)
