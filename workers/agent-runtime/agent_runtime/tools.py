"""Awen tool definitions, allowed_tools filtering, and HTTP execution."""

from __future__ import annotations

import json
import logging
import math
from dataclasses import dataclass
from typing import Any

from .awen_client import AwenAPIError, AwenClient
from .glossary_tools import (
    GLOSSARY_DEFAULT_ALLOWED_TOOLS,
    GLOSSARY_MUTATING_TOOLS,
    GLOSSARY_TOOL_SPECS,
    execute_glossary_tool_call,
)
from .providers.base import ToolResultBlock, ToolSpec, ToolUseBlock
from .write_client import WriteClient, WriteTokenProvider
from .write_tools import (
    WRITE_DEFAULT_ALLOWED_TOOLS,
    WRITE_MUTATING_TOOLS,
    WRITE_TOOL_SPECS,
    execute_write_tool_call,
)

logger = logging.getLogger("awen.agent_runtime.tools")

# Safe default tool set when profile.allowed_tools is None (includes read-only VisiWrite & Glossary tools).
DEFAULT_ALLOWED_TOOLS: tuple[str, ...] = (
    "read_messages",
    "read_sync_transcript",
    "search",
    "reply_in_thread",
    "react",
    "set_status",
    "create_draft",
    "create_suggestion",
    *WRITE_DEFAULT_ALLOWED_TOOLS,
    *GLOSSARY_DEFAULT_ALLOWED_TOOLS,
)

ALL_WRITE_DEPENDENT_TOOLS: frozenset[str] = frozenset(WRITE_TOOL_SPECS) | frozenset(GLOSSARY_TOOL_SPECS)

PROACTIVE_SUGGEST_BLOCKED_TOOLS: frozenset[str] = frozenset(
    {"reply_in_thread", "post_message", "create_draft", "start_jam"}
    | WRITE_MUTATING_TOOLS
    | GLOSSARY_MUTATING_TOOLS
)

SYNC_ENDED_SUGGEST_BLOCKED_TOOLS: frozenset[str] = frozenset(
    {"start_jam"} | WRITE_MUTATING_TOOLS | GLOSSARY_MUTATING_TOOLS
)

ALL_TOOL_SPECS: dict[str, ToolSpec] = {
    "read_messages": ToolSpec(
        name="read_messages",
        description=(
            "Read recent messages in an Awen channel the agent belongs to, "
            "or read replies in a specific thread by providing thread_root_id."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "channel_id": {
                    "type": "string",
                    "description": "The channel ID (e.g. ch_...) to read messages from.",
                },
                "thread_root_id": {
                    "type": "string",
                    "description": "Optional root message ID (msg_...) to fetch replies in that thread.",
                },
                "limit": {
                    "type": "integer",
                    "description": "Maximum number of messages to return (1-50, default 20).",
                },
            },
            "required": ["channel_id"],
        },
    ),
    "read_sync_transcript": ToolSpec(
        name="read_sync_transcript",
        description=(
            "Read spoken transcript segments from an Awen Sync (live audio/video call) "
            "in a channel the agent belongs to."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "jam_id": {
                    "type": "string",
                    "description": "The Sync ID (e.g. jam_...) whose transcript segments to read.",
                },
                "limit": {
                    "type": "integer",
                    "description": "Maximum number of most recent final transcript segments to return (1-200, default 100).",
                },
            },
            "required": ["jam_id"],
        },
    ),
    "search": ToolSpec(
        name="search",
        description=(
            "Full-text search across Awen messages and Sync transcripts in channels "
            "the agent is a member of."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "query": {
                    "type": "string",
                    "description": "Search query text (supports Awen search filters like in:#channel or from:@user).",
                },
                "channel_id": {
                    "type": "string",
                    "description": "Optional channel ID to restrict search results to a single channel.",
                },
            },
            "required": ["query"],
        },
    ),
    "reply_in_thread": ToolSpec(
        name="reply_in_thread",
        description=(
            "Post a reply inside a thread in a channel. When the agent's send_mode is 'draft', "
            "this creates a pending draft for human approval instead of posting directly."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "channel_id": {
                    "type": "string",
                    "description": "Target channel ID.",
                },
                "thread_root_id": {
                    "type": "string",
                    "description": "Root message ID of the thread to reply in.",
                },
                "body": {
                    "type": "string",
                    "description": "Reply text.",
                },
            },
            "required": ["channel_id", "thread_root_id", "body"],
        },
    ),
    "create_draft": ToolSpec(
        name="create_draft",
        description="Create a pending draft reply in a channel or thread for a human teammate to approve, edit, or discard.",
        input_schema={
            "type": "object",
            "properties": {
                "channel_id": {
                    "type": "string",
                    "description": "Target channel ID.",
                },
                "body": {
                    "type": "string",
                    "description": "Proposed message text.",
                },
                "thread_root_id": {
                    "type": "string",
                    "description": "Optional root message ID if replying in a thread.",
                },
            },
            "required": ["channel_id", "body"],
        },
    ),
    "create_suggestion": ToolSpec(
        name="create_suggestion",
        description=(
            "Create a pending proactive suggestion card in a channel or thread offering an action "
            "for a human teammate to accept or dismiss. Use this in 'suggest' mode instead of posting a reply."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "channel_id": {
                    "type": "string",
                    "description": "Target channel ID.",
                },
                "summary": {
                    "type": "string",
                    "description": "Short human-readable summary of what you offer to do.",
                },
                "proposed_action": {
                    "type": "string",
                    "description": "Concrete task/action you will execute if a human accepts the suggestion.",
                },
                "thread_root_id": {
                    "type": "string",
                    "description": "Optional root message ID if suggesting an action for a specific thread.",
                },
            },
            "required": ["channel_id", "summary", "proposed_action"],
        },
    ),
    "react": ToolSpec(
        name="react",
        description="Add an emoji reaction to a message.",
        input_schema={
            "type": "object",
            "properties": {
                "message_id": {
                    "type": "string",
                    "description": "Target message ID (msg_...).",
                },
                "emoji": {
                    "type": "string",
                    "description": "Emoji shortcode or unicode emoji (e.g. 'eyes', 'thumbsup', '✅').",
                },
            },
            "required": ["message_id", "emoji"],
        },
    ),
    "set_status": ToolSpec(
        name="set_status",
        description="Update the agent's ephemeral live status indicator in a channel.",
        input_schema={
            "type": "object",
            "properties": {
                "channel_id": {
                    "type": "string",
                    "description": "Channel ID where status is shown.",
                },
                "state": {
                    "type": "string",
                    "enum": ["thinking", "searching", "replying", "working", "idle"],
                    "description": "Live status state.",
                },
                "detail": {
                    "type": "string",
                    "description": "Optional short human-readable detail (e.g. \"Searching for 'pricing'...\").",
                },
                "thread_root_id": {
                    "type": "string",
                    "description": "Optional thread root message ID.",
                },
            },
            "required": ["channel_id", "state"],
        },
    ),
    # --- Opt-in tools (excluded from DEFAULT_ALLOWED_TOOLS) ---
    "post_message": ToolSpec(
        name="post_message",
        description=(
            "Post a top-level message in a channel (opt-in capability). "
            "When send_mode is 'draft', creates a pending draft instead of posting directly."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "channel_id": {
                    "type": "string",
                    "description": "Target channel ID.",
                },
                "body": {
                    "type": "string",
                    "description": "Message body.",
                },
            },
            "required": ["channel_id", "body"],
        },
    ),
    "start_jam": ToolSpec(
        name="start_jam",
        description="Start or join an active Sync (live audio/video call) in a channel (opt-in capability).",
        input_schema={
            "type": "object",
            "properties": {
                "channel_id": {
                    "type": "string",
                    "description": "Target channel ID.",
                },
                "title": {
                    "type": "string",
                    "description": "Optional Sync title.",
                },
            },
            "required": ["channel_id"],
        },
    ),
    **WRITE_TOOL_SPECS,
    **GLOSSARY_TOOL_SPECS,
}


def effective_allowed_tools(
    profile: dict[str, Any],
    *,
    proactive_mode: str = "",
    sync_ended_suggest: bool = False,
) -> frozenset[str]:
    """Return the effective set of allowed tool names for an agent profile.

    - `allowed_tools is None` (or omitted): safe default set.
    - `allowed_tools == []`: denies all tools.
    - Otherwise: explicit allowlist from profile.
    - When `proactive_mode == "suggest"`, direct reply tools are withheld and
      `create_suggestion` is enabled (unless `allowed_tools == []`).
    - When `sync_ended_suggest=True`, mutating VisiWrite tools and `start_jam` are
      withheld while read-only tools and draft submission stay allowed.
    """
    raw = profile.get("allowed_tools")
    if raw is None:
        allowed = set(DEFAULT_ALLOWED_TOOLS)
    else:
        allowed = {str(name) for name in raw if isinstance(name, str) and name.strip()}

    if proactive_mode == "suggest":
        had_tools = raw is None or len(allowed) > 0
        allowed.difference_update(PROACTIVE_SUGGEST_BLOCKED_TOOLS)
        if had_tools:
            allowed.add("create_suggestion")
    elif sync_ended_suggest:
        allowed.difference_update(SYNC_ENDED_SUGGEST_BLOCKED_TOOLS)
    return frozenset(allowed)


def build_exposed_tools(
    profile: dict[str, Any],
    *,
    proactive_mode: str = "",
    sync_ended_suggest: bool = False,
    write_enabled: bool = False,
) -> list[ToolSpec]:
    """Return deterministically sorted ToolSpecs filtered by `profile.allowed_tools`.

    VisiWrite tools are only included when `write_enabled=True` (i.e. `AWEN_WRITE_URL` is configured).
    Deterministic ordering keeps the system+tools prefix byte-stable for prompt caching.
    """
    allowed = effective_allowed_tools(
        profile,
        proactive_mode=proactive_mode,
        sync_ended_suggest=sync_ended_suggest,
    )
    specs = [
        spec
        for name, spec in ALL_TOOL_SPECS.items()
        if name in allowed and (write_enabled or name not in ALL_WRITE_DEPENDENT_TOOLS)
    ]
    specs.sort(key=lambda s: s.name)
    return specs


@dataclass
class ToolExecutionResult:
    block: ToolResultBlock
    rejected: bool = False
    posted_reply: bool = False
    created_draft: bool = False
    created_suggestion: bool = False
    posted_message_id: str = ""
    created_draft_id: str = ""
    created_suggestion_id: str = ""
    budget_exceeded: bool = False
    suppressed: bool = False


def _json_dumps(obj: Any) -> str:
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"))


async def execute_tool_call(
    *,
    client: AwenClient,
    agent_id: str,
    workspace_id: str,
    trigger_id: str,
    trigger_channel_id: str,
    trigger_thread_root_id: str,
    send_mode: str,
    allowed_tools: frozenset[str],
    tool_use: ToolUseBlock,
    proactive: bool = False,
    write_client: WriteClient | None = None,
    write_token_provider: WriteTokenProvider | None = None,
    trigger_sources: list[dict[str, str]] | None = None,
    readable_messages: dict[str, dict[str, Any]] | None = None,
    actors_by_id: dict[str, dict[str, Any]] | None = None,
    public_url: str = "",
    workspace_slug: str = "",
    channel_names_by_id: dict[str, str] | None = None,
) -> ToolExecutionResult:
    """Validate `tool_use` against `allowed_tools` and execute its Awen HTTP call."""
    name = tool_use.name
    inp = tool_use.input if isinstance(tool_use.input, dict) else {}

    if name not in allowed_tools:
        logger.warning(
            "Rejected disallowed tool call agent_id=%s trigger_id=%s tool=%s",
            agent_id,
            trigger_id,
            name,
        )
        return ToolExecutionResult(
            block=ToolResultBlock(
                tool_use_id=tool_use.id,
                content=_json_dumps(
                    {
                        "error": f"Tool '{name}' is not permitted by this agent's allowed_tools policy.",
                    }
                ),
                is_error=True,
            ),
            rejected=True,
        )

    if name not in ALL_TOOL_SPECS:
        logger.warning(
            "Rejected unknown tool call agent_id=%s trigger_id=%s tool=%s",
            agent_id,
            trigger_id,
            name,
        )
        return ToolExecutionResult(
            block=ToolResultBlock(
                tool_use_id=tool_use.id,
                content=_json_dumps({"error": f"Unknown tool '{name}'."}),
                is_error=True,
            ),
            rejected=True,
        )

    if name in WRITE_TOOL_SPECS:
        block = await execute_write_tool_call(
            write_client=write_client,
            token_provider=write_token_provider,
            agent_id=agent_id,
            trigger_id=trigger_id,
            trigger_sources=list(trigger_sources or []),
            tool_use=tool_use,
        )
        return ToolExecutionResult(block=block)

    if name in GLOSSARY_TOOL_SPECS:
        block = await execute_glossary_tool_call(
            write_client=write_client,
            token_provider=write_token_provider,
            agent_id=agent_id,
            workspace_id=workspace_id,
            trigger_id=trigger_id,
            trigger_sources=list(trigger_sources or []),
            readable_messages=dict(readable_messages or {}),
            actors_by_id=dict(actors_by_id or {}),
            public_url=public_url,
            workspace_slug=workspace_slug,
            channel_names_by_id=dict(channel_names_by_id or {}),
            tool_use=tool_use,
        )
        return ToolExecutionResult(block=block)

    try:
        if name == "read_messages":
            ch_id = str(inp.get("channel_id") or trigger_channel_id).strip()
            thread_root = str(inp.get("thread_root_id") or "").strip()
            raw_limit = inp.get("limit", 20)
            if (
                isinstance(raw_limit, (int, float))
                and not isinstance(raw_limit, bool)
                and math.isfinite(raw_limit)
            ):
                limit = int(raw_limit)
            else:
                limit = 20
            limit = max(1, min(50, limit))
            res = await client.list_messages(agent_id, ch_id, thread_root_id=thread_root, limit=limit)
            msgs = [
                {
                    "id": m.get("id", ""),
                    "author_id": m.get("author_id", ""),
                    "body": m.get("body", ""),
                    "thread_root_id": m.get("thread_root_id", ""),
                    "created_at": m.get("created_at", 0),
                }
                for m in (res.get("messages") or [])
            ]
            return ToolExecutionResult(
                block=ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"messages": msgs, "has_more": bool(res.get("has_more"))}),
                )
            )

        if name == "read_sync_transcript":
            jam_id = str(inp.get("jam_id") or "").strip()
            if (
                not jam_id
                or len(jam_id) > 128
                or ".." in jam_id
                or any(c in jam_id for c in ("/", "\\", "?", "#", "%"))
                or any(ord(c) <= 0x20 or ord(c) == 0x7F or c.isspace() for c in jam_id)
            ):
                return ToolExecutionResult(
                    block=ToolResultBlock(
                        tool_use_id=tool_use.id,
                        content=_json_dumps({"error": "valid jam_id is required"}),
                        is_error=True,
                    )
                )
            raw_limit = inp.get("limit", 100)
            if (
                isinstance(raw_limit, (int, float))
                and not isinstance(raw_limit, bool)
                and math.isfinite(raw_limit)
            ):
                limit = int(raw_limit)
            else:
                limit = 100
            limit = max(1, min(200, limit))
            raw_segs = await client.get_jam_transcripts(agent_id, jam_id)
            final_segs = [s for s in raw_segs if isinstance(s, dict) and s.get("is_final", True)]
            truncated = len(final_segs) > limit
            tail = final_segs[-limit:]
            out_segs: list[dict[str, Any]] = []
            char_budget = 20_000
            used_chars = 0
            for seg in reversed(tail):
                speaker_label = str(seg.get("speaker_label") or "").strip()[:120]
                text = str(seg.get("text") or "").strip()[:1000]
                entry = {
                    "id": seg.get("id", ""),
                    "speaker_actor_id": seg.get("speaker_actor_id", ""),
                    "speaker_label": speaker_label,
                    "text": text,
                    "start_ms": seg.get("start_ms", 0),
                    "end_ms": seg.get("end_ms", 0),
                    "created_at": seg.get("created_at", 0),
                }
                cost = len(text) + 120
                if out_segs and used_chars + cost > char_budget:
                    truncated = True
                    break
                out_segs.append(entry)
                used_chars += cost
            out_segs.reverse()
            return ToolExecutionResult(
                block=ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps(
                        {
                            "jam_id": jam_id,
                            "transcripts": out_segs,
                            "total": len(final_segs),
                            "truncated": truncated,
                        }
                    ),
                )
            )

        if name == "search":
            query = str(inp.get("query") or "").strip()
            if not query:
                return ToolExecutionResult(
                    block=ToolResultBlock(
                        tool_use_id=tool_use.id,
                        content=_json_dumps({"error": "query is required"}),
                        is_error=True,
                    )
                )
            ch_filter = str(inp.get("channel_id") or "").strip()
            try:
                await client.set_status(
                    agent_id,
                    trigger_channel_id,
                    "searching",
                    detail=f"Searching for {query!r}"[:120],
                    thread_root_id=trigger_thread_root_id,
                )
            except Exception:
                pass
            hits = await client.search(agent_id, workspace_id, query, channel_id=ch_filter)
            return ToolExecutionResult(
                block=ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"hits": hits[:25]}),
                )
            )

        if name == "reply_in_thread":
            ch_id = str(inp.get("channel_id") or trigger_channel_id).strip()
            thread_root = str(inp.get("thread_root_id") or trigger_thread_root_id).strip()
            body = str(inp.get("body") or "").strip()
            if not ch_id or not body:
                return ToolExecutionResult(
                    block=ToolResultBlock(
                        tool_use_id=tool_use.id,
                        content=_json_dumps({"error": "channel_id and body are required"}),
                        is_error=True,
                    )
                )
            if send_mode != "direct":
                draft = await client.create_draft(
                    agent_id,
                    ch_id,
                    body,
                    thread_root_id=thread_root,
                    proactive=proactive,
                )
                return ToolExecutionResult(
                    block=ToolResultBlock(
                        tool_use_id=tool_use.id,
                        content=_json_dumps({"mode": "draft", "draft": draft}),
                    ),
                    created_draft=(ch_id == trigger_channel_id),
                    created_draft_id=str(draft.get("id") or ""),
                )
            msg = await client.post_message(
                agent_id,
                ch_id,
                body,
                thread_root_id=thread_root,
                client_nonce=f"trg:{trigger_id}:{tool_use.id}",
                proactive=proactive,
            )
            return ToolExecutionResult(
                block=ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"mode": "direct", "message": msg}),
                ),
                posted_reply=(ch_id == trigger_channel_id),
                posted_message_id=str(msg.get("id") or ""),
            )

        if name == "create_draft":
            ch_id = str(inp.get("channel_id") or trigger_channel_id).strip()
            thread_root = str(inp.get("thread_root_id") or "").strip()
            body = str(inp.get("body") or "").strip()
            if not ch_id or not body:
                return ToolExecutionResult(
                    block=ToolResultBlock(
                        tool_use_id=tool_use.id,
                        content=_json_dumps({"error": "channel_id and body are required"}),
                        is_error=True,
                    )
                )
            draft = await client.create_draft(
                agent_id,
                ch_id,
                body,
                thread_root_id=thread_root,
                proactive=proactive,
            )
            return ToolExecutionResult(
                block=ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"draft": draft}),
                ),
                created_draft=(ch_id == trigger_channel_id),
                created_draft_id=str(draft.get("id") or ""),
            )

        if name == "create_suggestion":
            ch_id = str(inp.get("channel_id") or trigger_channel_id).strip()
            thread_root = str(inp.get("thread_root_id") or trigger_thread_root_id).strip()
            summary = str(inp.get("summary") or "").strip()
            proposed_action = str(inp.get("proposed_action") or "").strip()
            if not ch_id or not summary or not proposed_action:
                return ToolExecutionResult(
                    block=ToolResultBlock(
                        tool_use_id=tool_use.id,
                        content=_json_dumps({"error": "channel_id, summary, and proposed_action are required"}),
                        is_error=True,
                    )
                )
            sug = await client.create_suggestion(
                agent_id,
                ch_id,
                summary,
                proposed_action,
                thread_root_id=thread_root,
            )
            return ToolExecutionResult(
                block=ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"suggestion": sug}),
                ),
                created_suggestion=(ch_id == trigger_channel_id),
                created_suggestion_id=str(sug.get("id") or ""),
            )

        if name == "post_message":
            ch_id = str(inp.get("channel_id") or trigger_channel_id).strip()
            body = str(inp.get("body") or "").strip()
            if not ch_id or not body:
                return ToolExecutionResult(
                    block=ToolResultBlock(
                        tool_use_id=tool_use.id,
                        content=_json_dumps({"error": "channel_id and body are required"}),
                        is_error=True,
                    )
                )
            if send_mode != "direct":
                draft = await client.create_draft(agent_id, ch_id, body, proactive=proactive)
                return ToolExecutionResult(
                    block=ToolResultBlock(
                        tool_use_id=tool_use.id,
                        content=_json_dumps({"mode": "draft", "draft": draft}),
                    ),
                    created_draft=(ch_id == trigger_channel_id),
                    created_draft_id=str(draft.get("id") or ""),
                )
            msg = await client.post_message(
                agent_id,
                ch_id,
                body,
                client_nonce=f"trg:{trigger_id}:{tool_use.id}",
                proactive=proactive,
            )
            return ToolExecutionResult(
                block=ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"mode": "direct", "message": msg}),
                ),
                posted_reply=(ch_id == trigger_channel_id),
                posted_message_id=str(msg.get("id") or ""),
            )

        if name == "react":
            msg_id = str(inp.get("message_id") or "").strip()
            emoji = str(inp.get("emoji") or "").strip()
            if not msg_id or not emoji:
                return ToolExecutionResult(
                    block=ToolResultBlock(
                        tool_use_id=tool_use.id,
                        content=_json_dumps({"error": "message_id and emoji are required"}),
                        is_error=True,
                    )
                )
            rx = await client.add_reaction(agent_id, msg_id, emoji)
            return ToolExecutionResult(
                block=ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"reaction": rx}),
                )
            )

        if name == "set_status":
            ch_id = str(inp.get("channel_id") or trigger_channel_id).strip()
            state = str(inp.get("state") or "").strip()
            detail = str(inp.get("detail") or "").strip()
            thread_root = str(inp.get("thread_root_id") or "").strip()
            res = await client.set_status(
                agent_id,
                ch_id,
                state,
                detail=detail,
                thread_root_id=thread_root,
            )
            return ToolExecutionResult(
                block=ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"status": res}),
                )
            )

        if name == "start_jam":
            ch_id = str(inp.get("channel_id") or trigger_channel_id).strip()
            title = str(inp.get("title") or "").strip()
            res = await client.start_jam(agent_id, ch_id, title=title)
            return ToolExecutionResult(
                block=ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"jam": res.get("jam", res)}),
                )
            )

    except AwenAPIError as exc:
        logger.warning(
            "Tool call failed agent_id=%s trigger_id=%s tool=%s status=%d err=%s",
            agent_id,
            trigger_id,
            name,
            exc.status_code,
            exc.message,
        )
        return ToolExecutionResult(
            block=ToolResultBlock(
                tool_use_id=tool_use.id,
                content=_json_dumps({"error": exc.message, "status_code": exc.status_code}),
                is_error=True,
            ),
            budget_exceeded=(exc.status_code == 429),
            suppressed=(name == "create_suggestion" and exc.status_code == 409),
        )
    except Exception as exc:
        logger.exception("Unexpected error executing tool=%s for agent_id=%s", name, agent_id)
        return ToolExecutionResult(
            block=ToolResultBlock(
                tool_use_id=tool_use.id,
                content=_json_dumps({"error": str(exc)}),
                is_error=True,
            )
        )

    return ToolExecutionResult(
        block=ToolResultBlock(
            tool_use_id=tool_use.id,
            content=_json_dumps({"error": f"Unhandled tool '{name}'."}),
            is_error=True,
        ),
        rejected=True,
    )
