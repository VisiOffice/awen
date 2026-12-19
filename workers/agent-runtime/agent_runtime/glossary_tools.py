"""Workspace Glossary stored in VisiWrite, with agent tools (#76)."""

from __future__ import annotations

import json
import logging
import re
from dataclasses import dataclass
from typing import Any

from .providers.base import ToolResultBlock, ToolSpec, ToolUseBlock
from .write_client import WriteAPIError, WriteClient, WriteTokenError, WriteTokenProvider
from .write_tools import (
    _format_write_api_error_payload,
    build_message_url,
    merge_edit_operations,
)

logger = logging.getLogger("awen.agent_runtime.glossary_tools")

GLOSSARY_PAGE_TITLE = "Glossary"
GLOSSARY_SUMMARY = "Workspace glossary of team codenames, abbreviations, addresses, and owners."
GLOSSARY_HEADER_BLOCK = (
    "# Glossary\n\n"
    "Short team facts: codenames, abbreviations, addresses, and owners."
)
GLOSSARY_TABLE_HEADER = "| Term | Definition | Source |\n| --- | --- | --- |"

GLOSSARY_DEFAULT_ALLOWED_TOOLS: tuple[str, ...] = ("search_glossary",)
GLOSSARY_MUTATING_TOOLS: frozenset[str] = frozenset({"save_glossary_term", "delete_glossary_term"})

GLOSSARY_TOOL_SPECS: dict[str, ToolSpec] = {
    "search_glossary": ToolSpec(
        name="search_glossary",
        description=(
            "Look up short team facts (codenames, abbreviations, addresses, owners) in the "
            "workspace Glossary page in VisiWrite. Returns matching terms, definitions, and source links."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "query": {
                    "type": "string",
                    "description": "Term or keyword to search for (leave empty to list all glossary terms).",
                },
            },
            "required": [],
        },
    ),
    "save_glossary_term": ToolSpec(
        name="save_glossary_term",
        description=(
            "Add or update a short team fact in the workspace Glossary page in VisiWrite (opt-in capability). "
            "Requires `source_message_id` pointing to a message both you and the asker can read, "
            "which is attached as a VisiWrite source link."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "term": {
                    "type": "string",
                    "description": "Short term, codename, abbreviation, or entity name (e.g. 'Project Orion').",
                },
                "definition": {
                    "type": "string",
                    "description": "Concise 1-2 sentence definition, owner, or fact.",
                },
                "source_message_id": {
                    "type": "string",
                    "description": "ID of the Awen message defining this term (must be readable by both agent and asker).",
                },
            },
            "required": ["term", "definition", "source_message_id"],
        },
    ),
    "delete_glossary_term": ToolSpec(
        name="delete_glossary_term",
        description=(
            "Remove an incorrect term from the workspace Glossary page in VisiWrite (opt-in capability). "
            "ONLY call this when a human teammate explicitly says a glossary term is wrong or obsolete."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "term": {
                    "type": "string",
                    "description": "Exact term to remove from the Glossary.",
                },
                "reason": {
                    "type": "string",
                    "description": "Short explanation citing the teammate's correction.",
                },
            },
            "required": ["term", "reason"],
        },
    ),
}


@dataclass(frozen=True)
class GlossaryEntry:
    term: str
    definition: str
    source: str
    block_id: str
    block_revision: Any
    raw_line: str


def _json_dumps(obj: Any) -> str:
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"))


def _clean_cell(text: str) -> str:
    return " ".join(text.replace("|", "\\|").splitlines()).strip()


def _strip_bold(text: str) -> str:
    t = text.strip()
    if len(t) >= 4 and t.startswith("**") and t.endswith("**"):
        return t[2:-2].strip()
    return t


_TABLE_ROW_RE = re.compile(r"^\|\s*(.+?)\s*\|\s*(.+?)\s*\|\s*(.*?)\s*\|$")
_BULLET_ROW_RE = re.compile(r"^[-*]\s+\*\*(.+?)\*\*\s*[:—-]\s*(.+)$")


def parse_glossary_blocks(blocks: list[dict[str, Any]]) -> list[GlossaryEntry]:
    """Parse Glossary terms from VisiWrite Markdown blocks (table rows or `- **Term**: def` bullets)."""
    entries: list[GlossaryEntry] = []
    for blk in blocks:
        if not isinstance(blk, dict):
            continue
        blk_id = str(blk.get("id") or "")
        blk_rev = blk.get("revision")
        md = str(blk.get("markdown") or blk.get("text") or blk.get("content") or "")
        for line in md.splitlines():
            stripped = line.strip()
            if not stripped:
                continue
            m = _TABLE_ROW_RE.match(stripped)
            if m:
                c1, c2, c3 = m.group(1).strip(), m.group(2).strip(), m.group(3).strip()
                # Skip table header & separator rows.
                if c1.lower() == "term" and c2.lower() == "definition":
                    continue
                if set(c1.replace("-", "").replace(":", "").strip()) == set() and "-" in c1:
                    continue
                term = _strip_bold(c1).replace("\\|", "|")
                if term:
                    entries.append(
                        GlossaryEntry(
                            term=term,
                            definition=c2.replace("\\|", "|"),
                            source=c3,
                            block_id=blk_id,
                            block_revision=blk_rev,
                            raw_line=line,
                        )
                    )
                continue
            bm = _BULLET_ROW_RE.match(stripped)
            if bm:
                term = bm.group(1).strip()
                rest = bm.group(2).strip()
                if term:
                    entries.append(
                        GlossaryEntry(
                            term=term,
                            definition=rest,
                            source="",
                            block_id=blk_id,
                            block_revision=blk_rev,
                            raw_line=line,
                        )
                    )
    return entries


def format_glossary_table_row(term: str, definition: str, source_label: str, source_url: str = "") -> str:
    clean_term = _clean_cell(term)
    clean_def = _clean_cell(definition)
    if source_url and source_label:
        src_cell = f"[{_clean_cell(source_label)}]({source_url})"
    elif source_label:
        src_cell = _clean_cell(source_label)
    else:
        src_cell = ""
    return f"| **{clean_term}** | {clean_def} | {src_cell} |"


def build_glossary_initial_markdown(row: str) -> str:
    return f"{GLOSSARY_HEADER_BLOCK}\n\n{GLOSSARY_TABLE_HEADER}\n{row}\n"


async def find_glossary_page(
    write_client: WriteClient,
    read_token: str,
) -> dict[str, Any] | None:
    """Locate the workspace Glossary page in VisiWrite, returning its search record or None."""
    raw = await write_client.search_pages(read_token, GLOSSARY_PAGE_TITLE, limit=10)
    items = raw.get("results") or raw.get("pages") or raw.get("hits") or []
    if not isinstance(items, list):
        return None
    for item in items:
        if not isinstance(item, dict):
            continue
        title = str(item.get("title") or "").strip().lower()
        if title == "glossary" or title == "team glossary" or title == "workspace glossary":
            return item
    return None


def _resolve_readable_source(
    source_message_id: str,
    *,
    readable_messages: dict[str, dict[str, Any]],
    actors_by_id: dict[str, dict[str, Any]],
    public_url: str,
    workspace_slug: str,
    channel_names_by_id: dict[str, str],
) -> tuple[dict[str, str] | None, str]:
    """Verify `source_message_id` is in the readable message set and build its VisiWrite source entry."""
    mid = source_message_id.strip()
    if not mid:
        return None, "source_message_id is required"
    msg = readable_messages.get(mid)
    if msg is None:
        return (
            None,
            f"source_message_id '{mid}' could not be verified as a readable message in this conversation",
        )
    ch_id = str(msg.get("channel_id") or "").strip()
    ch_name = channel_names_by_id.get(ch_id, "")
    author_id = str(msg.get("author_id") or "").strip()
    author_handle = str((actors_by_id.get(author_id) or {}).get("handle") or "").strip()
    thread_root_id = str(msg.get("thread_root_id") or "").strip()

    ch_part = f"#{ch_name}" if ch_name else (ch_id or "chat")
    label = f"{ch_part} — @{author_handle}" if author_handle else f"{ch_part} ({mid})"
    url = build_message_url(public_url, workspace_slug, ch_name, mid, thread_root_id)
    entry: dict[str, str] = {"kind": "awen-message", "label": label}
    if url:
        entry["url"] = url
    return entry, ""


async def _edit_with_single_stale_retry(
    *,
    write_client: WriteClient,
    token_provider: WriteTokenProvider,
    agent_id: str,
    trigger_id: str,
    document_id: str,
    operations: list[dict[str, Any]],
    sources: list[dict[str, str]],
    summary: str = "",
) -> dict[str, Any]:
    """Apply an edit to VisiWrite, retrying ONCE on 409 stale_revision and NEVER on 409 human_edited."""
    write_token = await token_provider.get_token(agent_id, trigger_id, "wiki:write")
    try:
        return await write_client.edit_page(
            write_token,
            document_id,
            operations,
            sources=sources,
            summary=summary,
        )
    except WriteAPIError as exc:
        if exc.status_code != 409 or exc.code != "stale_revision":
            raise
        read_token = await token_provider.get_token(agent_id, trigger_id, "wiki:read")
        latest_page = await write_client.read_page(read_token, document_id)
        latest_blocks = latest_page.get("blocks") if isinstance(latest_page.get("blocks"), list) else []
        merged_ops, merge_err = merge_edit_operations(operations, latest_blocks)
        if merged_ops is None:
            raise WriteAPIError(409, f"Glossary merge conflict: {merge_err}", code="merge_conflict") from exc
        write_token = await token_provider.get_token(agent_id, trigger_id, "wiki:write")
        return await write_client.edit_page(
            write_token,
            document_id,
            merged_ops,
            sources=sources,
            summary=summary,
        )


async def upsert_glossary_term(
    *,
    write_client: WriteClient,
    token_provider: WriteTokenProvider,
    agent_id: str,
    trigger_id: str,
    workspace_id: str,
    term: str,
    definition: str,
    source_entry: dict[str, str],
) -> dict[str, Any]:
    """Create or update a single term row in the workspace Glossary page in VisiWrite.

    Returns a structured dict: `{"document_id", "term", "action", "status", "url"}` where
    `status` can be `"created"`, `"updated"`, `"unchanged"`, `"suggested"`, or `"skipped_human_edited"`.
    """
    clean_term = term.strip()
    clean_def = definition.strip()
    row = format_glossary_table_row(
        clean_term,
        clean_def,
        source_entry.get("label", ""),
        source_entry.get("url", ""),
    )

    read_token = await token_provider.get_token(agent_id, trigger_id, "wiki:read")
    existing_meta = await find_glossary_page(write_client, read_token)

    if existing_meta is None:
        write_token = await token_provider.get_token(agent_id, trigger_id, "wiki:write")
        created = await write_client.create_page(
            write_token,
            title=GLOSSARY_PAGE_TITLE,
            markdown=build_glossary_initial_markdown(row),
            summary=GLOSSARY_SUMMARY,
            idempotency_key=f"glossary:{workspace_id or 'default'}",
            sources=[source_entry],
        )
        doc_id = str(created.get("id") or created.get("document_id") or "")
        return {
            "document_id": doc_id,
            "title": GLOSSARY_PAGE_TITLE,
            "term": clean_term,
            "definition": clean_def,
            "action": "created_page",
            "status": "created",
            "url": str(created.get("url") or ""),
            "source": source_entry,
        }

    doc_id = str(existing_meta.get("id") or existing_meta.get("document_id") or "")
    doc_url = str(existing_meta.get("url") or "")
    page = await write_client.read_page(read_token, doc_id)
    blocks = page.get("blocks") if isinstance(page.get("blocks"), list) else []
    entries = parse_glossary_blocks(blocks)

    existing_entry = next((e for e in entries if e.term.lower() == clean_term.lower()), None)
    if existing_entry is not None:
        if existing_entry.definition.strip() == clean_def:
            return {
                "document_id": doc_id,
                "title": GLOSSARY_PAGE_TITLE,
                "term": clean_term,
                "definition": clean_def,
                "action": "noop",
                "status": "unchanged",
                "url": doc_url,
                "source": source_entry,
            }
        ops = [
            {
                "op": "replace",
                "block": existing_entry.block_id,
                "revision": existing_entry.block_revision,
                "find": existing_entry.raw_line,
                "replace": row,
            }
        ]
        action = "updated"
    else:
        # Prefer appending inside the existing Glossary table block so it remains one clean table.
        table_blk = None
        for blk in reversed(blocks):
            if not isinstance(blk, dict):
                continue
            md = str(blk.get("markdown") or "")
            if "| Term | Definition" in md or _TABLE_ROW_RE.search(md):
                table_blk = blk
                break
        if table_blk is not None and table_blk.get("id") and table_blk.get("revision") is not None:
            md = str(table_blk.get("markdown") or "").rstrip("\n")
            last_line = md.splitlines()[-1] if md.splitlines() else ""
            if last_line and md.count(last_line) == 1:
                ops = [
                    {
                        "op": "replace",
                        "block": str(table_blk["id"]),
                        "revision": table_blk["revision"],
                        "find": last_line,
                        "replace": f"{last_line}\n{row}",
                    }
                ]
            else:
                ops = [
                    {
                        "op": "insert_after",
                        "block": str(table_blk["id"]),
                        "revision": table_blk["revision"],
                        "markdown": row,
                    }
                ]
        else:
            ops = [{"op": "append", "markdown": f"{GLOSSARY_TABLE_HEADER}\n{row}"}]
        action = "added"

    try:
        res = await _edit_with_single_stale_retry(
            write_client=write_client,
            token_provider=token_provider,
            agent_id=agent_id,
            trigger_id=trigger_id,
            document_id=doc_id,
            operations=ops,
            sources=[source_entry],
            summary=GLOSSARY_SUMMARY,
        )
    except WriteAPIError as exc:
        if exc.status_code == 409 and exc.code == "human_edited":
            return {
                "document_id": doc_id,
                "title": GLOSSARY_PAGE_TITLE,
                "term": clean_term,
                "definition": clean_def,
                "action": action,
                "status": "skipped_human_edited",
                "url": doc_url,
                "retried": False,
                "source": source_entry,
            }
        raise

    is_suggestion = bool(res.get("suggestion") or res.get("status") == "suggested" or res.get("kind") == "suggestion")
    return {
        "document_id": doc_id,
        "title": GLOSSARY_PAGE_TITLE,
        "term": clean_term,
        "definition": clean_def,
        "action": action,
        "status": "suggested" if is_suggestion else "updated",
        "url": str(res.get("url") or doc_url),
        "source": source_entry,
    }


async def execute_glossary_tool_call(
    *,
    write_client: WriteClient | None,
    token_provider: WriteTokenProvider | None,
    agent_id: str,
    workspace_id: str,
    trigger_id: str,
    trigger_sources: list[dict[str, str]],
    readable_messages: dict[str, dict[str, Any]],
    actors_by_id: dict[str, dict[str, Any]],
    public_url: str,
    workspace_slug: str,
    channel_names_by_id: dict[str, str],
    tool_use: ToolUseBlock,
) -> ToolResultBlock:
    """Execute `search_glossary`, `save_glossary_term`, or `delete_glossary_term`."""
    name = tool_use.name
    inp = tool_use.input if isinstance(tool_use.input, dict) else {}

    if write_client is None or not write_client.base_url:
        return ToolResultBlock(
            tool_use_id=tool_use.id,
            content=_json_dumps({"error": "VisiWrite integration is not configured (AWEN_WRITE_URL is unset)."}),
            is_error=True,
        )
    if token_provider is None:
        return ToolResultBlock(
            tool_use_id=tool_use.id,
            content=_json_dumps({"error": "VisiWrite token provider is not available."}),
            is_error=True,
        )

    active_scope = ""
    try:
        if name == "search_glossary":
            query = str(inp.get("query") or "").strip().lower()
            active_scope = "wiki:read"
            read_token = await token_provider.get_token(agent_id, trigger_id, active_scope)
            meta = await find_glossary_page(write_client, read_token)
            if meta is None:
                return ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"found": False, "document_id": "", "terms": []}),
                )
            doc_id = str(meta.get("id") or meta.get("document_id") or "")
            page = await write_client.read_page(read_token, doc_id)
            blocks = page.get("blocks") if isinstance(page.get("blocks"), list) else []
            entries = parse_glossary_blocks(blocks)
            matched = [
                {"term": e.term, "definition": e.definition, "source": e.source}
                for e in entries
                if not query or query == "*" or query in e.term.lower() or query in e.definition.lower()
            ]
            return ToolResultBlock(
                tool_use_id=tool_use.id,
                content=_json_dumps(
                    {
                        "found": True,
                        "document_id": doc_id,
                        "url": str(meta.get("url") or ""),
                        "terms": matched[:50],
                        "total_matches": len(matched),
                    }
                ),
            )

        if name == "save_glossary_term":
            term = str(inp.get("term") or "").strip()
            definition = str(inp.get("definition") or "").strip()
            source_msg_id = str(inp.get("source_message_id") or "").strip()
            if not term or not definition:
                return ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"error": "term and definition are required"}),
                    is_error=True,
                )
            source_entry, serr = _resolve_readable_source(
                source_msg_id,
                readable_messages=readable_messages,
                actors_by_id=actors_by_id,
                public_url=public_url,
                workspace_slug=workspace_slug,
                channel_names_by_id=channel_names_by_id,
            )
            if source_entry is None:
                return ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"error": serr, "code": "invalid_source_message"}),
                    is_error=True,
                )
            active_scope = "wiki:write"
            res = await upsert_glossary_term(
                write_client=write_client,
                token_provider=token_provider,
                agent_id=agent_id,
                trigger_id=trigger_id,
                workspace_id=workspace_id,
                term=term,
                definition=definition,
                source_entry=source_entry,
            )
            return ToolResultBlock(
                tool_use_id=tool_use.id,
                content=_json_dumps(res),
                is_error=res.get("status") == "skipped_human_edited",
            )

        if name == "delete_glossary_term":
            term = str(inp.get("term") or "").strip()
            reason = str(inp.get("reason") or "").strip()
            if not term or not reason:
                return ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"error": "term and reason are required"}),
                    is_error=True,
                )
            active_scope = "wiki:read"
            read_token = await token_provider.get_token(agent_id, trigger_id, active_scope)
            meta = await find_glossary_page(write_client, read_token)
            if meta is None:
                return ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"error": f"Glossary page not found; term '{term}' does not exist."}),
                    is_error=True,
                )
            doc_id = str(meta.get("id") or meta.get("document_id") or "")
            page = await write_client.read_page(read_token, doc_id)
            blocks = page.get("blocks") if isinstance(page.get("blocks"), list) else []
            entries = parse_glossary_blocks(blocks)
            target = next((e for e in entries if e.term.lower() == term.lower()), None)
            if target is None:
                return ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"error": f"Term '{term}' was not found in the Glossary."}),
                    is_error=True,
                )

            # Remove the target line cleanly (including its leading/trailing newline).
            target_blk = next((b for b in blocks if isinstance(b, dict) and str(b.get("id") or "") == target.block_id), None)
            blk_md = str((target_blk or {}).get("markdown") or "")
            find_str = target.raw_line
            if f"\n{target.raw_line}" in blk_md:
                find_str = f"\n{target.raw_line}"
            elif f"{target.raw_line}\n" in blk_md:
                find_str = f"{target.raw_line}\n"

            active_scope = "wiki:write"
            ops = [
                {
                    "op": "replace",
                    "block": target.block_id,
                    "revision": target.block_revision,
                    "find": find_str,
                    "replace": "",
                }
            ]
            await _edit_with_single_stale_retry(
                write_client=write_client,
                token_provider=token_provider,
                agent_id=agent_id,
                trigger_id=trigger_id,
                document_id=doc_id,
                operations=ops,
                sources=list(trigger_sources),
                summary=GLOSSARY_SUMMARY,
            )
            return ToolResultBlock(
                tool_use_id=tool_use.id,
                content=_json_dumps({"deleted": True, "term": target.term, "document_id": doc_id, "reason": reason}),
            )

    except WriteAPIError as exc:
        if exc.status_code == 401 and active_scope:
            token_provider.invalidate_token(agent_id, trigger_id, active_scope)
        return ToolResultBlock(
            tool_use_id=tool_use.id,
            content=_json_dumps(_format_write_api_error_payload(exc)),
            is_error=True,
        )
    except WriteTokenError as exc:
        return ToolResultBlock(
            tool_use_id=tool_use.id,
            content=_json_dumps({"error": str(exc), "code": "write_token_unavailable"}),
            is_error=True,
        )
    except Exception as exc:
        logger.exception("Unexpected error in glossary tool=%s", name)
        return ToolResultBlock(
            tool_use_id=tool_use.id,
            content=_json_dumps({"error": str(exc)}),
            is_error=True,
        )

    return ToolResultBlock(
        tool_use_id=tool_use.id,
        content=_json_dumps({"error": f"Unhandled glossary tool '{name}'."}),
        is_error=True,
    )
