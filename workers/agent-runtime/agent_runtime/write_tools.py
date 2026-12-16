"""VisiWrite page tools, source-link derivation, and 409 merge handling (#78)."""

from __future__ import annotations

import json
import logging
from typing import Any
from urllib.parse import quote

import httpx

from .awen_client import AwenAPIError
from .providers.base import ToolResultBlock, ToolSpec, ToolUseBlock
from .write_client import (
    MAX_WRITE_ERROR_DETAILS_CHARS,
    MAX_WRITE_ERROR_MESSAGE_CHARS,
    WriteAPIError,
    WriteClient,
    WriteTokenError,
    WriteTokenProvider,
    _truncate_details,
    _truncate_str,
    _validate_document_id,
)

logger = logging.getLogger("awen.agent_runtime.write_tools")

# Structured LLM response bounds for VisiWrite tool results.
MAX_PAGE_BLOCKS = 100
MAX_BLOCK_MARKDOWN_CHARS = 4_000
MAX_PAGE_SERIALIZED_CHARS = 20_000

MAX_SEARCH_RESULTS = 25
MAX_SEARCH_TITLE_CHARS = 300
MAX_SEARCH_FIELD_CHARS = 500
MAX_SEARCH_SERIALIZED_CHARS = 16_000

MAX_HISTORY_ENTRIES = 30
MAX_HISTORY_FIELD_CHARS = 500
MAX_HISTORY_ENTRY_CHARS = 2_000
MAX_HISTORY_SERIALIZED_CHARS = 16_000

MAX_GENERIC_TOOL_RESULT_CHARS = 20_000

# Safe read-only VisiWrite tools included in DEFAULT_ALLOWED_TOOLS.
WRITE_DEFAULT_ALLOWED_TOOLS: tuple[str, ...] = (
    "search_pages",
    "read_page",
)

# Mutating VisiWrite tools are opt-in and also withheld during proactive `suggest` mode.
WRITE_MUTATING_TOOLS: frozenset[str] = frozenset(
    {"edit_page", "create_page", "undo_page_change"}
)

WRITE_TOOL_SPECS: dict[str, ToolSpec] = {
    "search_pages": ToolSpec(
        name="search_pages",
        description=(
            "Search VisiWrite team wiki pages across titles, summaries, and body text "
            "that both this agent and the requester may read. Returns page summaries first."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "query": {
                    "type": "string",
                    "description": "Search query text.",
                },
                "folder": {
                    "type": "string",
                    "description": "Optional wiki folder ID or name to restrict search results.",
                },
                "limit": {
                    "type": "integer",
                    "description": "Maximum number of pages to return (1-50, default 10).",
                },
            },
            "required": ["query"],
        },
    ),
    "read_page": ToolSpec(
        name="read_page",
        description=(
            "Read a VisiWrite page as ordered Markdown blocks with block IDs and revisions, "
            "along with its title, summary, and folder. Always read before editing."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "document_id": {
                    "type": "string",
                    "description": "The VisiWrite page/document ID to read.",
                },
            },
            "required": ["document_id"],
        },
    ),
    "edit_page": ToolSpec(
        name="edit_page",
        description=(
            "Apply small, revision-checked edits to a VisiWrite page (opt-in capability). "
            "Supports 'replace' (exact single-match find/replace within a block), 'insert_after', and 'append'. "
            "Automatically attaches Awen trigger messages as sources. "
            "On a stale-revision 409, re-reads blocks and retries once with a safe merge; "
            "on 409 human_edited, stops immediately without retrying."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "document_id": {
                    "type": "string",
                    "description": "The VisiWrite page/document ID to edit.",
                },
                "operations": {
                    "type": "array",
                    "description": "Ordered list of revision-checked edit operations.",
                    "minItems": 1,
                    "items": {
                        "type": "object",
                        "properties": {
                            "op": {
                                "type": "string",
                                "enum": ["replace", "insert_after", "append"],
                                "description": "Edit operation type.",
                            },
                            "block": {
                                "type": "string",
                                "description": "Target block ID (required for 'replace' and 'insert_after').",
                            },
                            "revision": {
                                "anyOf": [{"type": "integer"}, {"type": "string"}],
                                "description": "Block revision read from read_page (required for 'replace' and 'insert_after').",
                            },
                            "find": {
                                "type": "string",
                                "description": "Exact literal text to find within the block (must match once; required for 'replace').",
                            },
                            "replace": {
                                "type": "string",
                                "description": "Replacement text (required for 'replace').",
                            },
                            "markdown": {
                                "type": "string",
                                "description": "Markdown content to insert or append (required for 'insert_after' and 'append').",
                            },
                        },
                        "required": ["op"],
                    },
                },
                "summary": {
                    "type": "string",
                    "description": "Optional proposed 1-2 line page summary.",
                },
            },
            "required": ["document_id", "operations"],
        },
    ),
    "create_page": ToolSpec(
        name="create_page",
        description=(
            "Create a new VisiWrite wiki page with Markdown content and an optional folder and summary "
            "(opt-in capability). Automatically attaches Awen trigger messages as sources."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "title": {
                    "type": "string",
                    "description": "Title of the new wiki page.",
                },
                "markdown": {
                    "type": "string",
                    "description": "Initial page content in Markdown.",
                },
                "folder": {
                    "type": "string",
                    "description": "Optional target folder ID or path.",
                },
                "summary": {
                    "type": "string",
                    "description": "Optional one- or two-line summary of the page.",
                },
                "idempotency_key": {
                    "type": "string",
                    "description": "Optional idempotency key (defaults to a deterministic per-tool-call key).",
                },
            },
            "required": ["title", "markdown"],
        },
    ),
    "page_history": ToolSpec(
        name="page_history",
        description=(
            "List recent edit transactions on a VisiWrite page, including author attribution and sources "
            "(opt-in capability)."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "document_id": {
                    "type": "string",
                    "description": "The VisiWrite page/document ID.",
                },
                "limit": {
                    "type": "integer",
                    "description": "Maximum number of transactions to return (1-50, default 20).",
                },
            },
            "required": ["document_id"],
        },
    ),
    "undo_page_change": ToolSpec(
        name="undo_page_change",
        description=(
            "Undo one of this agent's own previous transactions on a VisiWrite page (opt-in capability). "
            "Agents may only undo their own transactions — never a human teammate's edits."
        ),
        input_schema={
            "type": "object",
            "properties": {
                "document_id": {
                    "type": "string",
                    "description": "The VisiWrite page/document ID.",
                },
                "transaction_id": {
                    "type": "string",
                    "description": "The transaction ID of this agent's own edit to undo.",
                },
            },
            "required": ["document_id", "transaction_id"],
        },
    ),
}


def _json_dumps(obj: Any) -> str:
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"))


def build_message_url(
    public_url: str,
    workspace_slug: str,
    channel_name: str,
    message_id: str,
    thread_root_id: str = "",
) -> str:
    """Build the Awen web app's message link: `/<workspace-slug>/c/<channel-name>?msg=<id>[&thread=<root>]`.

    This is the same URL the web app's "Copy link to message" produces. Returns "" when the
    workspace slug or channel name is unknown, rather than a link that wouldn't open.
    """
    base = public_url.strip().rstrip("/")
    slug = workspace_slug.strip()
    name = channel_name.strip()
    mid = message_id.strip()
    if not base or not slug or not name or not mid:
        return ""
    query = f"msg={quote(mid, safe='')}"
    root = thread_root_id.strip()
    if root and root != mid:
        query += f"&thread={quote(root, safe='')}"
    return f"{base}/{quote(slug, safe='')}/c/{quote(name, safe='')}?{query}"


def _source_label(
    *,
    channel_name: str,
    channel_id: str,
    message_id: str,
    author_handle: str = "",
) -> str:
    ch_part = f"#{channel_name}" if channel_name else channel_id
    if author_handle:
        return f"{ch_part} — @{author_handle}"
    return f"{ch_part} ({message_id})"


def build_trigger_sources(
    delivery: dict[str, Any],
    public_url: str,
    *,
    workspace_slug: str = "",
    actors_by_id: dict[str, dict[str, Any]] | None = None,
) -> list[dict[str, str]]:
    """Derive VisiWrite `sources` (`[{kind: "awen-message", url, label}]`) from a trigger delivery."""
    trigger = delivery.get("trigger") if isinstance(delivery.get("trigger"), dict) else {}
    ctx = delivery.get("context") if isinstance(delivery.get("context"), dict) else {}
    actors = dict(actors_by_id or {})

    ctx_author = ctx.get("author")
    if isinstance(ctx_author, dict) and ctx_author.get("id"):
        actors[str(ctx_author["id"])] = ctx_author

    default_channel_id = str(trigger.get("channel_id") or ctx.get("channel_id") or "").strip()
    channel_name = str(ctx.get("channel_name") or "").strip()

    seen: set[tuple[str, str]] = set()
    sources: list[dict[str, str]] = []

    def _add(ch_id: str, msg_id: str, author_id: str = "", thread_root_id: str = "") -> None:
        ch = ch_id.strip() or default_channel_id
        mid = msg_id.strip()
        if not ch or not mid:
            return
        key = (ch, mid)
        if key in seen:
            return
        seen.add(key)

        author_handle = ""
        if author_id and author_id in actors:
            author_handle = str(actors[author_id].get("handle") or "").strip()
        elif isinstance(ctx_author, dict) and not author_id:
            author_handle = str(ctx_author.get("handle") or "").strip()

        eff_channel_name = channel_name if ch == default_channel_id else ""
        url = build_message_url(
            public_url,
            workspace_slug,
            eff_channel_name,
            mid,
            thread_root_id,
        )
        entry: dict[str, str] = {
            "kind": "awen-message",
            "label": _source_label(
                channel_name=eff_channel_name,
                channel_id=ch,
                message_id=mid,
                author_handle=author_handle,
            ),
        }
        if url:
            entry["url"] = url
        sources.append(entry)

    # 1. Multi-message batch (e.g. channel_activity).
    ctx_messages = ctx.get("messages")
    if isinstance(ctx_messages, list):
        for m in ctx_messages:
            if isinstance(m, dict):
                _add(
                    str(m.get("channel_id") or default_channel_id),
                    str(m.get("id") or ""),
                    str(m.get("author_id") or ""),
                    str(m.get("thread_root_id") or ""),
                )

    # 2. Single hydrated triggering message (mention, dm, thread_reply).
    ctx_msg = ctx.get("message")
    if isinstance(ctx_msg, dict):
        _add(
            str(ctx_msg.get("channel_id") or default_channel_id),
            str(ctx_msg.get("id") or ""),
            str(ctx_msg.get("author_id") or ""),
            str(ctx_msg.get("thread_root_id") or ""),
        )

    # 3. Explicit IDs on context / trigger.
    for id_list in (ctx.get("message_ids"), trigger.get("message_ids")):
        if isinstance(id_list, list):
            for mid in id_list:
                if isinstance(mid, str):
                    _add(default_channel_id, mid)

    trig_msg_id = str(trigger.get("message_id") or "").strip()
    if trig_msg_id:
        _add(default_channel_id, trig_msg_id)

    # 4. Fallback for thread-scoped triggers without a specific message_id (e.g. suggestion_accepted).
    if not sources:
        thread_root_id = str(trigger.get("thread_root_id") or ctx.get("thread_root_id") or "").strip()
        if thread_root_id:
            _add(default_channel_id, thread_root_id)

    return sources


def normalize_edit_operations(raw_ops: Any) -> tuple[list[dict[str, Any]] | None, str]:
    """Validate and normalize `edit_page` operations before sending to VisiWrite."""
    if not isinstance(raw_ops, list) or len(raw_ops) == 0:
        return None, "operations must be a non-empty list"

    normalized: list[dict[str, Any]] = []
    for idx, item in enumerate(raw_ops):
        if not isinstance(item, dict):
            return None, f"operation[{idx}] must be an object"
        op = str(item.get("op") or "").strip()
        if op == "replace":
            block = str(item.get("block") or "").strip()
            rev = item.get("revision")
            find_text = item.get("find")
            replace_text = item.get("replace")
            if not block:
                return None, f"operation[{idx}] ('replace') requires non-empty 'block'"
            if rev is None or (isinstance(rev, str) and not rev.strip()) or isinstance(rev, bool):
                return None, f"operation[{idx}] ('replace') requires 'revision' from read_page"
            if not isinstance(find_text, str) or not find_text:
                return None, f"operation[{idx}] ('replace') requires non-empty string 'find'"
            if not isinstance(replace_text, str):
                return None, f"operation[{idx}] ('replace') requires string 'replace'"
            normalized.append(
                {
                    "op": "replace",
                    "block": block,
                    "revision": rev,
                    "find": find_text,
                    "replace": replace_text,
                }
            )
        elif op == "insert_after":
            block = str(item.get("block") or "").strip()
            rev = item.get("revision")
            markdown = item.get("markdown")
            if not block:
                return None, f"operation[{idx}] ('insert_after') requires non-empty 'block'"
            if rev is None or (isinstance(rev, str) and not rev.strip()) or isinstance(rev, bool):
                return None, f"operation[{idx}] ('insert_after') requires 'revision' from read_page"
            if not isinstance(markdown, str) or not markdown.strip():
                return None, f"operation[{idx}] ('insert_after') requires non-empty string 'markdown'"
            normalized.append(
                {
                    "op": "insert_after",
                    "block": block,
                    "revision": rev,
                    "markdown": markdown,
                }
            )
        elif op == "append":
            markdown = item.get("markdown")
            if not isinstance(markdown, str) or not markdown.strip():
                return None, f"operation[{idx}] ('append') requires non-empty string 'markdown'"
            normalized.append({"op": "append", "markdown": markdown})
        else:
            return None, f"operation[{idx}] has unsupported op {op!r} (expected replace, insert_after, or append)"

    return normalized, ""


def merge_edit_operations(
    operations: list[dict[str, Any]],
    latest_blocks: list[dict[str, Any]],
) -> tuple[list[dict[str, Any]] | None, str]:
    """Safely rebase `operations` onto freshly re-read blocks after a 409 stale_revision.

    NEVER blind-overwrites:
      - `replace`: requires the block to still exist AND `find` to match its latest Markdown
        exactly once (so concurrent non-overlapping changes are preserved).
      - `insert_after`: requires the anchor block to still exist, and updates its revision.
      - `append`: appends without overwriting existing blocks.
    """
    blocks_by_id: dict[str, dict[str, Any]] = {}
    for blk in latest_blocks:
        if isinstance(blk, dict) and blk.get("id"):
            blocks_by_id[str(blk["id"])] = blk

    merged: list[dict[str, Any]] = []
    for idx, op in enumerate(operations):
        kind = op["op"]
        if kind == "replace":
            block_id = str(op["block"])
            blk = blocks_by_id.get(block_id)
            if blk is None:
                return None, f"operation[{idx}]: target block '{block_id}' no longer exists"
            if blk.get("revision") is None:
                return None, f"operation[{idx}]: target block '{block_id}' missing latest revision"
            latest_md = str(blk.get("markdown") or "")
            matches = latest_md.count(op["find"])
            if matches == 0:
                return (
                    None,
                    f"operation[{idx}]: target text in block '{block_id}' was changed and no longer matches",
                )
            if matches > 1:
                return (
                    None,
                    f"operation[{idx}]: target text in block '{block_id}' now matches {matches} times (ambiguous)",
                )
            merged.append({**op, "revision": blk["revision"]})
        elif kind == "insert_after":
            block_id = str(op["block"])
            blk = blocks_by_id.get(block_id)
            if blk is None:
                return None, f"operation[{idx}]: anchor block '{block_id}' no longer exists"
            if blk.get("revision") is None:
                return None, f"operation[{idx}]: anchor block '{block_id}' missing latest revision"
            merged.append({**op, "revision": blk["revision"]})
        elif kind == "append":
            merged.append(dict(op))
        else:
            return None, f"operation[{idx}]: unsupported op {kind!r}"

    return merged, ""


def _truncate_generic_payload(
    payload: dict[str, Any],
    max_chars: int = MAX_GENERIC_TOOL_RESULT_CHARS,
) -> tuple[dict[str, Any], bool]:
    """Bound an arbitrary VisiWrite JSON dict to `max_chars`, marking `truncated=True` if trimmed."""
    if not isinstance(payload, dict):
        return {}, False
    if len(_json_dumps(payload)) <= max_chars:
        return payload, False

    out: dict[str, Any] = {}
    meta_headroom = 24  # ,"truncated":true
    budget = max(256, max_chars - meta_headroom)
    for key, val in payload.items():
        k = str(key)
        candidate: Any = val
        if isinstance(val, str):
            candidate, _ = _truncate_str(val, min(2_000, max(128, budget // 4)))
        elif isinstance(val, (dict, list)):
            raw_s = _json_dumps(val)
            if len(raw_s) > 2_000:
                candidate, _ = _truncate_str(raw_s, 2_000)
        trial = {**out, k: candidate}
        if len(_json_dumps(trial)) <= budget:
            out[k] = candidate
    out["truncated"] = True
    return out, True


def _truncate_page_payload(
    page: dict[str, Any],
    *,
    max_blocks: int = MAX_PAGE_BLOCKS,
    max_block_chars: int = MAX_BLOCK_MARKDOWN_CHARS,
    max_total_chars: int = MAX_PAGE_SERIALIZED_CHARS,
) -> tuple[dict[str, Any], bool]:
    """Bound a VisiWrite page/blocks payload for LLM consumption with `"truncated": true` metadata."""
    if not isinstance(page, dict):
        return {}, False

    raw_blocks = page.get("blocks")
    if not isinstance(raw_blocks, list):
        return _truncate_generic_payload(page, max_total_chars)

    # Fast path when everything already fits well within bounds.
    if (
        len(raw_blocks) <= max_blocks
        and len(_json_dumps(page)) <= max_total_chars
        and all(
            not isinstance(b, dict)
            or all(
                not isinstance(b.get(f), str) or len(b[f]) <= max_block_chars
                for f in ("markdown", "text", "content")
            )
            for b in raw_blocks
        )
    ):
        return page, False

    truncated = False
    base: dict[str, Any] = {}
    for key, val in page.items():
        if key == "blocks":
            continue
        if isinstance(val, str):
            cap = 500 if key == "title" else (1_000 if key == "summary" else 2_000)
            s_val, s_trunc = _truncate_str(val, cap)
            if s_trunc:
                truncated = True
            base[key] = s_val
        elif isinstance(val, (dict, list)):
            raw_s = _json_dumps(val)
            if len(raw_s) > 2_000:
                base[key], _ = _truncate_str(raw_s, 2_000)
                truncated = True
            else:
                base[key] = val
        else:
            base[key] = val

    meta_headroom = 80  # ,"truncated":true,"total_blocks":99999,"returned_blocks":99999
    budget = max(512, max_total_chars - meta_headroom)
    kept_blocks: list[Any] = []

    for blk in raw_blocks:
        if len(kept_blocks) >= max_blocks:
            truncated = True
            break

        if isinstance(blk, dict):
            blk_copy: dict[str, Any] = {}
            blk_truncated = False
            for bk, bv in blk.items():
                if isinstance(bv, str):
                    field_cap = max_block_chars if bk in ("markdown", "text", "content") else 1_000
                    sv, st = _truncate_str(bv, field_cap)
                    if st:
                        blk_truncated = True
                    blk_copy[bk] = sv
                else:
                    blk_copy[bk] = bv
            if blk_truncated:
                blk_copy["truncated"] = True
                truncated = True
            candidate: Any = blk_copy
        else:
            candidate = blk

        trial = {**base, "blocks": [*kept_blocks, candidate]}
        if len(_json_dumps(trial)) <= budget:
            kept_blocks.append(candidate)
            continue

        # If even the first block overflows the total budget, shrink its text to fit a partial view.
        if not kept_blocks and isinstance(candidate, dict):
            for text_key in ("markdown", "text", "content"):
                if isinstance(candidate.get(text_key), str):
                    empty_blk = {**candidate, text_key: "", "truncated": True}
                    overhead = len(_json_dumps({**base, "blocks": [empty_blk]}))
                    avail = budget - overhead - 8
                    if avail > 16:
                        trimmed, _ = _truncate_str(candidate[text_key], avail)
                        candidate = {**candidate, text_key: trimmed, "truncated": True}
                        if len(_json_dumps({**base, "blocks": [candidate]})) <= budget:
                            kept_blocks.append(candidate)
                    break

        truncated = True
        break

    out = {**base, "blocks": kept_blocks}
    if truncated:
        out["truncated"] = True
        out["total_blocks"] = len(raw_blocks)
        out["returned_blocks"] = len(kept_blocks)
    return out, truncated


def _format_search_results(
    raw: dict[str, Any],
    *,
    max_results: int = MAX_SEARCH_RESULTS,
    max_field_chars: int = MAX_SEARCH_FIELD_CHARS,
    max_total_chars: int = MAX_SEARCH_SERIALIZED_CHARS,
) -> dict[str, Any]:
    """Normalize and bound search output so page summaries appear first and stay LLM-sized."""
    items = raw.get("results")
    if not isinstance(items, list):
        items = raw.get("pages") if isinstance(raw.get("pages"), list) else raw.get("hits")
    if not isinstance(items, list):
        bounded, _ = _truncate_generic_payload(raw, max_total_chars)
        return bounded

    truncated = False
    formatted: list[dict[str, Any]] = []
    meta_headroom = 80
    budget = max(512, max_total_chars - meta_headroom)
    base: dict[str, Any] = {}
    if "total" in raw:
        base["total"] = raw["total"]

    for item in items:
        if not isinstance(item, dict):
            continue
        if len(formatted) >= max_results:
            truncated = True
            break

        doc_id = item.get("id") or item.get("document_id") or ""
        title_s, t_trunc = _truncate_str(str(item.get("title") or ""), MAX_SEARCH_TITLE_CHARS)
        summary_s, s_trunc = _truncate_str(str(item.get("summary") or ""), max_field_chars)
        folder_s, f_trunc = _truncate_str(str(item.get("folder") or ""), max_field_chars)
        if t_trunc or s_trunc or f_trunc:
            truncated = True

        entry: dict[str, Any] = {
            "id": doc_id,
            "title": title_s,
            "summary": summary_s,
            "folder": folder_s,
        }
        for extra in ("snippet", "excerpt", "url", "updated_at", "summary_author_kind"):
            if extra in item and item[extra] not in (None, ""):
                val = item[extra]
                if isinstance(val, str):
                    val, e_trunc = _truncate_str(val, max_field_chars)
                    if e_trunc:
                        truncated = True
                entry[extra] = val

        trial = {**base, "results": [*formatted, entry]}
        if len(_json_dumps(trial)) > budget:
            truncated = True
            break
        formatted.append(entry)

    out: dict[str, Any] = {"results": formatted, **base}
    if truncated:
        out["truncated"] = True
        out["total_results"] = len(items)
        out["returned_results"] = len(formatted)
    return out


def _truncate_history_payload(
    raw: dict[str, Any],
    *,
    max_entries: int = MAX_HISTORY_ENTRIES,
    max_field_chars: int = MAX_HISTORY_FIELD_CHARS,
    max_total_chars: int = MAX_HISTORY_SERIALIZED_CHARS,
) -> dict[str, Any]:
    """Bound `page_history` transactions and total serialized size for LLM consumption."""
    if not isinstance(raw, dict):
        return {"transactions": []}

    txs = raw.get("transactions")
    if not isinstance(txs, list):
        bounded, _ = _truncate_generic_payload(raw, max_total_chars)
        return bounded

    if len(txs) <= max_entries and len(_json_dumps(raw)) <= max_total_chars:
        return raw

    truncated = False
    base: dict[str, Any] = {k: v for k, v in raw.items() if k != "transactions"}
    if len(_json_dumps(base)) > 2_000:
        base, _ = _truncate_generic_payload(base, 2_000)
        base.pop("truncated", None)
        truncated = True

    meta_headroom = 90
    budget = max(512, max_total_chars - meta_headroom)
    kept: list[Any] = []

    for tx in txs:
        if len(kept) >= max_entries:
            truncated = True
            break

        if isinstance(tx, dict):
            tx_copy: dict[str, Any] = {}
            for tk, tv in tx.items():
                if isinstance(tv, str):
                    sv, st = _truncate_str(tv, max_field_chars)
                    if st:
                        truncated = True
                    tx_copy[tk] = sv
                elif isinstance(tv, (dict, list)):
                    raw_s = _json_dumps(tv)
                    if len(raw_s) > MAX_HISTORY_ENTRY_CHARS // 2:
                        sv, _ = _truncate_str(raw_s, MAX_HISTORY_ENTRY_CHARS // 2)
                        tx_copy[tk] = sv
                        truncated = True
                    else:
                        tx_copy[tk] = tv
                else:
                    tx_copy[tk] = tv
            candidate: Any = tx_copy
        else:
            candidate = tx

        trial = {**base, "transactions": [*kept, candidate]}
        if len(_json_dumps(trial)) > budget:
            truncated = True
            break
        kept.append(candidate)

    out = {**base, "transactions": kept}
    if truncated:
        out["truncated"] = True
        out["total_transactions"] = len(txs)
        out["returned_transactions"] = len(kept)
    return out


def _format_write_api_error_payload(
    exc: WriteAPIError,
    *,
    default_message: str = "",
    code_override: str = "",
    extra_fields: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Build a bounded, valid-JSON tool error dict from a `WriteAPIError`."""
    raw_msg = exc.message or default_message
    bounded_msg, msg_trunc = _truncate_str(raw_msg, MAX_WRITE_ERROR_MESSAGE_CHARS)
    bounded_details, details_trunc = _truncate_details(exc.details, MAX_WRITE_ERROR_DETAILS_CHARS)
    was_truncated = bool(exc.truncated or msg_trunc or details_trunc)

    payload: dict[str, Any] = {
        "error": bounded_msg,
        "status_code": exc.status_code,
    }
    code = code_override or exc.code
    if code:
        payload["code"] = code
    if extra_fields:
        payload.update(extra_fields)
    if bounded_details:
        payload["details"] = bounded_details
    if was_truncated:
        payload["truncated"] = True
    return payload


def _parse_document_id(inp: dict[str, Any]) -> str:
    """Extract and strictly validate `document_id` without stripping control/whitespace chars."""
    raw = inp.get("document_id")
    if not isinstance(raw, str):
        raise ValueError("invalid document_id")
    return _validate_document_id(raw)


async def execute_write_tool_call(
    *,
    write_client: WriteClient | None,
    token_provider: WriteTokenProvider | None,
    agent_id: str,
    trigger_id: str,
    trigger_sources: list[dict[str, str]],
    tool_use: ToolUseBlock,
) -> ToolResultBlock:
    """Execute one VisiWrite tool call (caller has already enforced `allowed_tools`)."""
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
        if name == "search_pages":
            query = str(inp.get("query") or "").strip()
            if not query:
                return ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"error": "query is required"}),
                    is_error=True,
                )
            folder = str(inp.get("folder") or "").strip()
            raw_limit = inp.get("limit", 10)
            limit = int(raw_limit) if isinstance(raw_limit, (int, float)) and not isinstance(raw_limit, bool) else 10
            limit = max(1, min(50, limit))
            active_scope = "wiki:read"
            token = await token_provider.get_token(agent_id, trigger_id, active_scope)
            raw = await write_client.search_pages(token, query, folder=folder, limit=limit)
            return ToolResultBlock(
                tool_use_id=tool_use.id,
                content=_json_dumps(_format_search_results(raw)),
            )

        if name == "read_page":
            document_id = _parse_document_id(inp)
            active_scope = "wiki:read"
            token = await token_provider.get_token(agent_id, trigger_id, active_scope)
            page = await write_client.read_page(token, document_id)
            bounded_page, _ = _truncate_page_payload(page)
            return ToolResultBlock(
                tool_use_id=tool_use.id,
                content=_json_dumps(bounded_page),
            )

        if name == "edit_page":
            document_id = _parse_document_id(inp)
            ops, err = normalize_edit_operations(inp.get("operations"))
            if ops is None:
                return ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"error": err}),
                    is_error=True,
                )
            summary = str(inp.get("summary") or "").strip()
            active_scope = "wiki:write"
            write_token = await token_provider.get_token(agent_id, trigger_id, active_scope)
            try:
                res = await write_client.edit_page(
                    write_token,
                    document_id,
                    ops,
                    sources=trigger_sources,
                    summary=summary,
                )
                bounded_res, _ = _truncate_page_payload({**res, "merged_retry": False})
                return ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps(bounded_res),
                )
            except WriteAPIError as exc:
                if exc.status_code != 409:
                    raise

                # ONLY retry on `stale_revision`. All other 409 conflict codes (`human_edited`,
                # `no_match`, `multiple_matches`, etc.) return immediately without re-reading or
                # re-running potentially non-idempotent operations.
                if exc.code != "stale_revision":
                    logger.info(
                        "edit_page refused with non-retryable 409 (%s) agent_id=%s trigger_id=%s doc=%s",
                        exc.code or "conflict",
                        agent_id,
                        trigger_id,
                        document_id,
                    )
                    default_msg = (
                        "Block was edited by a human since it was read; not retried."
                        if exc.code == "human_edited"
                        else "Edit conflict; not retried."
                    )
                    conflict_payload = _format_write_api_error_payload(
                        exc,
                        default_message=default_msg,
                        code_override=exc.code or "conflict",
                        extra_fields={"retried": False},
                    )
                    return ToolResultBlock(
                        tool_use_id=tool_use.id,
                        content=_json_dumps(conflict_payload),
                        is_error=True,
                    )

                # 409 stale_revision: re-read blocks and attempt ONE safe merge retry.
                logger.info(
                    "edit_page received 409 stale_revision, re-reading blocks for one merged retry "
                    "agent_id=%s trigger_id=%s doc=%s",
                    agent_id,
                    trigger_id,
                    document_id,
                )
                active_scope = "wiki:read"
                read_token = await token_provider.get_token(agent_id, trigger_id, active_scope)
                latest_page = await write_client.read_page(read_token, document_id)
                latest_blocks = latest_page.get("blocks")
                if not isinstance(latest_blocks, list):
                    latest_blocks = []

                merged_ops, merge_err = merge_edit_operations(ops, latest_blocks)
                if merged_ops is None:
                    bounded_current, current_truncated = _truncate_page_payload(latest_page)
                    merge_payload: dict[str, Any] = {
                        "error": f"Edit conflict could not be safely merged without overwriting: {merge_err}",
                        "code": "merge_conflict",
                        "status_code": 409,
                        "retried": False,
                        "re_read": True,
                        "current_page": bounded_current,
                    }
                    if current_truncated:
                        merge_payload["truncated"] = True
                    return ToolResultBlock(
                        tool_use_id=tool_use.id,
                        content=_json_dumps(merge_payload),
                        is_error=True,
                    )

                # Retry ONCE with the merged operations and fresh revision numbers.
                active_scope = "wiki:write"
                write_token = await token_provider.get_token(agent_id, trigger_id, active_scope)
                try:
                    retry_res = await write_client.edit_page(
                        write_token,
                        document_id,
                        merged_ops,
                        sources=trigger_sources,
                        summary=summary,
                    )
                    bounded_retry, _ = _truncate_page_payload({**retry_res, "merged_retry": True})
                    return ToolResultBlock(
                        tool_use_id=tool_use.id,
                        content=_json_dumps(bounded_retry),
                    )
                except WriteAPIError as retry_exc:
                    if retry_exc.status_code == 401:
                        token_provider.invalidate_token(agent_id, trigger_id, "wiki:write")
                    retry_payload = _format_write_api_error_payload(
                        retry_exc,
                        code_override=retry_exc.code or ("conflict" if retry_exc.status_code == 409 else ""),
                        extra_fields={"retried": True},
                    )
                    return ToolResultBlock(
                        tool_use_id=tool_use.id,
                        content=_json_dumps(retry_payload),
                        is_error=True,
                    )

        if name == "create_page":
            title = str(inp.get("title") or "").strip()
            markdown = inp.get("markdown")
            if not title or not isinstance(markdown, str):
                return ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"error": "title and markdown are required"}),
                    is_error=True,
                )
            folder = str(inp.get("folder") or "").strip()
            summary = str(inp.get("summary") or "").strip()
            idempotency_key = str(inp.get("idempotency_key") or "").strip() or f"trg:{trigger_id}:{tool_use.id}"
            active_scope = "wiki:write"
            write_token = await token_provider.get_token(agent_id, trigger_id, active_scope)
            res = await write_client.create_page(
                write_token,
                title=title,
                markdown=markdown,
                folder=folder,
                summary=summary,
                idempotency_key=idempotency_key,
                sources=trigger_sources,
            )
            bounded_create, _ = _truncate_generic_payload(res)
            return ToolResultBlock(
                tool_use_id=tool_use.id,
                content=_json_dumps(bounded_create),
            )

        if name == "page_history":
            document_id = _parse_document_id(inp)
            raw_limit = inp.get("limit", 20)
            limit = int(raw_limit) if isinstance(raw_limit, (int, float)) and not isinstance(raw_limit, bool) else 20
            limit = max(1, min(50, limit))
            active_scope = "wiki:read"
            token = await token_provider.get_token(agent_id, trigger_id, active_scope)
            res = await write_client.page_history(token, document_id, limit=limit)
            return ToolResultBlock(
                tool_use_id=tool_use.id,
                content=_json_dumps(_truncate_history_payload(res)),
            )

        if name == "undo_page_change":
            document_id = _parse_document_id(inp)
            transaction_id = str(inp.get("transaction_id") or "").strip()
            if not transaction_id:
                return ToolResultBlock(
                    tool_use_id=tool_use.id,
                    content=_json_dumps({"error": "document_id and transaction_id are required"}),
                    is_error=True,
                )
            active_scope = "wiki:write"
            write_token = await token_provider.get_token(agent_id, trigger_id, active_scope)
            res = await write_client.undo_page_change(
                write_token,
                document_id,
                transaction_id,
                sources=trigger_sources,
            )
            bounded_undo, _ = _truncate_generic_payload(res)
            return ToolResultBlock(
                tool_use_id=tool_use.id,
                content=_json_dumps(bounded_undo),
            )

    except ValueError as exc:
        if str(exc) == "invalid document_id":
            return ToolResultBlock(
                tool_use_id=tool_use.id,
                content=_json_dumps({"ok": False, "error": "invalid document_id"}),
                is_error=True,
            )
        return ToolResultBlock(
            tool_use_id=tool_use.id,
            content=_json_dumps({"ok": False, "error": str(exc)}),
            is_error=True,
        )
    except WriteAPIError as exc:
        if exc.status_code == 401:
            if active_scope:
                token_provider.invalidate_token(agent_id, trigger_id, active_scope)
            else:
                token_provider.invalidate_trigger(agent_id, trigger_id)
        logger.warning(
            "VisiWrite tool failed agent_id=%s trigger_id=%s tool=%s status=%d code=%s",
            agent_id,
            trigger_id,
            name,
            exc.status_code,
            exc.code,
        )
        payload = _format_write_api_error_payload(exc)
        return ToolResultBlock(
            tool_use_id=tool_use.id,
            content=_json_dumps(payload),
            is_error=True,
        )
    except (WriteTokenError, AwenAPIError) as exc:
        logger.warning(
            "Failed obtaining VisiWrite token agent_id=%s trigger_id=%s tool=%s: %s",
            agent_id,
            trigger_id,
            name,
            exc,
        )
        if isinstance(exc, AwenAPIError):
            bounded_msg, msg_trunc = _truncate_str(exc.message or str(exc), MAX_WRITE_ERROR_MESSAGE_CHARS)
            err_payload: dict[str, Any] = {
                "error": bounded_msg,
                "code": exc.code or "write_token_unavailable",
                "status_code": exc.status_code,
                "admin_notice": exc.admin_notice,
            }
            if msg_trunc:
                err_payload["truncated"] = True
        else:
            bounded_msg, msg_trunc = _truncate_str(str(exc), MAX_WRITE_ERROR_MESSAGE_CHARS)
            err_payload = {"error": bounded_msg, "code": "write_token_unavailable"}
            if msg_trunc:
                err_payload["truncated"] = True
        return ToolResultBlock(
            tool_use_id=tool_use.id,
            content=_json_dumps(err_payload),
            is_error=True,
        )
    except httpx.HTTPError as exc:
        logger.warning(
            "VisiWrite HTTP error agent_id=%s trigger_id=%s tool=%s: %s",
            agent_id,
            trigger_id,
            name,
            exc,
        )
        bounded_msg, msg_trunc = _truncate_str(str(exc) or exc.__class__.__name__, MAX_WRITE_ERROR_MESSAGE_CHARS)
        http_payload: dict[str, Any] = {"error": bounded_msg, "code": "write_http_error"}
        if msg_trunc:
            http_payload["truncated"] = True
        return ToolResultBlock(
            tool_use_id=tool_use.id,
            content=_json_dumps(http_payload),
            is_error=True,
        )
    except Exception as exc:
        logger.exception("Unexpected error executing VisiWrite tool=%s for agent_id=%s", name, agent_id)
        return ToolResultBlock(
            tool_use_id=tool_use.id,
            content=_json_dumps({"error": str(exc)}),
            is_error=True,
        )

    return ToolResultBlock(
        tool_use_id=tool_use.id,
        content=_json_dumps({"error": f"Unhandled VisiWrite tool '{name}'."}),
        is_error=True,
    )
