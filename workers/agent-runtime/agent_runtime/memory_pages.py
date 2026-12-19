"""Agent notes, daily logs, index pages, and playbooks on VisiWrite (#77)."""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
import logging
from typing import Any

from .write_client import WriteAPIError, WriteClient, WriteTokenError, WriteTokenProvider
from .write_tools import merge_edit_operations

logger = logging.getLogger("awen.agent_runtime.memory_pages")

MAX_SUMMARY_PROMPT_CHARS = 400
MAX_CHECKPOINT_SUMMARY_CHARS = 160
MAX_CHECKPOINT_DETAIL_CHARS = 1200


@dataclass(frozen=True)
class CachedPageSummary:
    document_id: str
    revision: str
    title: str
    summary: str
    url: str


def _extract_page_revision(page: dict[str, Any]) -> str:
    rev = page.get("revision")
    if rev is not None and str(rev).strip():
        return str(rev).strip()
    blocks = page.get("blocks")
    if isinstance(blocks, list) and blocks:
        revs = [str(b.get("revision")) for b in blocks if isinstance(b, dict) and b.get("revision") is not None]
        if revs:
            return ":".join(revs)
    raw = f"{page.get('title', '')}|{page.get('summary', '')}"
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()[:12]


def _extract_page_summary(page: dict[str, Any]) -> str:
    summary = " ".join(str(page.get("summary") or "").split()).strip()
    if summary:
        return summary[:MAX_SUMMARY_PROMPT_CHARS]
    blocks = page.get("blocks")
    if isinstance(blocks, list):
        for blk in blocks:
            if not isinstance(blk, dict):
                continue
            md = str(blk.get("markdown") or blk.get("text") or "").strip()
            for line in md.splitlines():
                clean = line.strip().lstrip("#").strip()
                if clean and clean.lower() != str(page.get("title") or "").strip().lower():
                    return clean[:MAX_SUMMARY_PROMPT_CHARS]
    return ""


class PageSummaryCache:
    """In-memory cache of VisiWrite index/playbook page summaries keyed by document ID and revision.

    Refreshes a page's summary only when its revision changes so the agent's cached system
    prompt remains byte-stable across turns.
    """

    def __init__(self) -> None:
        self._entries: dict[str, CachedPageSummary] = {}

    def get_cached(self, document_id: str) -> CachedPageSummary | None:
        return self._entries.get(document_id)

    async def refresh_page(
        self,
        *,
        write_client: WriteClient,
        read_token: str,
        document_id: str,
    ) -> CachedPageSummary | None:
        try:
            page = await write_client.read_page(read_token, document_id)
        except Exception as exc:  # noqa: BLE001 - best-effort prompt enrichment
            logger.debug("Skipping unreachable memory page doc=%s: %s", document_id, exc)
            return self._entries.get(document_id)

        rev = _extract_page_revision(page)
        existing = self._entries.get(document_id)
        if existing is not None and existing.revision == rev:
            return existing

        title = str(page.get("title") or document_id).strip() or document_id
        summary = _extract_page_summary(page)
        url = str(page.get("url") or "").strip()
        entry = CachedPageSummary(
            document_id=document_id,
            revision=rev,
            title=title,
            summary=summary,
            url=url,
        )
        self._entries[document_id] = entry
        return entry

    async def build_prompt_section(
        self,
        *,
        write_client: WriteClient,
        token_provider: WriteTokenProvider,
        agent_id: str,
        trigger_id: str,
        index_page_ids: list[str],
        playbook_page_ids: list[str],
    ) -> str:
        """Build byte-stable system prompt sections for configured index pages and playbooks."""
        clean_index = [str(p).strip() for p in index_page_ids if str(p).strip()]
        clean_playbooks = [str(p).strip() for p in playbook_page_ids if str(p).strip()]
        if not clean_index and not clean_playbooks:
            return ""

        try:
            read_token = await token_provider.get_token(agent_id, trigger_id, "wiki:read")
        except Exception as exc:  # noqa: BLE001 - never fail a turn if token unavailable
            logger.debug("Skipping memory page prompt map (token unavailable): %s", exc)
            return ""

        sections: list[str] = []

        if clean_index:
            lines = [
                "## Team Knowledge Map (Index Pages)",
                "These VisiWrite index pages summarize where team knowledge lives. Call `read_page` for full details:",
            ]
            loaded = 0
            for doc_id in clean_index:
                item = await self.refresh_page(
                    write_client=write_client,
                    read_token=read_token,
                    document_id=doc_id,
                )
                if item is None:
                    continue
                loaded += 1
                desc = f": {item.summary}" if item.summary else ""
                lines.append(f"- `{item.document_id}` — **{item.title}**{desc}")
            if loaded > 0:
                sections.append("\n".join(lines))

        if clean_playbooks:
            lines = [
                "## Playbooks (Read on Demand)",
                "When a request matches one of these how-to playbooks, call `read_page` on its ID before acting:",
            ]
            loaded = 0
            for doc_id in clean_playbooks:
                item = await self.refresh_page(
                    write_client=write_client,
                    read_token=read_token,
                    document_id=doc_id,
                )
                if item is None:
                    continue
                loaded += 1
                desc = f": {item.summary}" if item.summary else ""
                lines.append(f"- `{item.document_id}` — **{item.title}**{desc}")
            if loaded > 0:
                sections.append("\n".join(lines))

        return "\n\n".join(sections)


def agent_notes_folder(agent_handle: str) -> str:
    clean = agent_handle.strip().lstrip("@") or "agent"
    return f"Agent Notes/{clean}"


def channel_notes_folder(channel_name: str) -> str:
    clean = channel_name.strip().lstrip("#") or "channel"
    return f"Channel Notes/{clean}"


def daily_log_title(date_str: str) -> str:
    return f"Daily · {date_str}"


def utc_date_and_time(now_unix: int | float | None = None) -> tuple[str, str]:
    dt = (
        datetime.fromtimestamp(float(now_unix), tz=timezone.utc)
        if now_unix is not None
        else datetime.now(tz=timezone.utc)
    )
    return dt.strftime("%Y-%m-%d"), dt.strftime("%H:%M UTC")


def build_daily_log_initial_markdown(
    *,
    date_str: str,
    timestamp_label: str,
    summary_bullet: str,
    detail_markdown: str,
) -> str:
    clean_bullet = " ".join(summary_bullet.splitlines()).strip()[:MAX_CHECKPOINT_SUMMARY_CHARS]
    clean_detail = detail_markdown.strip()[:MAX_CHECKPOINT_DETAIL_CHARS]
    return (
        f"# {daily_log_title(date_str)}\n\n"
        f"## Index\n"
        f"- {timestamp_label} — {clean_bullet}\n\n"
        f"## Entries\n"
        f"### {timestamp_label} — {clean_bullet}\n"
        f"{clean_detail}\n"
    )


async def _find_page_in_folder(
    write_client: WriteClient,
    read_token: str,
    title: str,
    folder: str,
) -> dict[str, Any] | None:
    raw = await write_client.search_pages(read_token, title, folder=folder, limit=10)
    items = raw.get("results") or raw.get("pages") or raw.get("hits") or []
    if not isinstance(items, list):
        return None
    want_title = title.strip().lower()
    want_folder = folder.strip().lower()
    for item in items:
        if not isinstance(item, dict):
            continue
        it_title = str(item.get("title") or "").strip().lower()
        it_folder = str(item.get("folder") or "").strip().lower()
        if it_title == want_title and (not want_folder or not it_folder or it_folder == want_folder):
            return item
    return None


async def append_daily_log_entry(
    *,
    write_client: WriteClient,
    token_provider: WriteTokenProvider,
    agent_id: str,
    trigger_id: str,
    folder: str,
    summary_bullet: str,
    detail_markdown: str,
    sources: list[dict[str, str]],
    now_unix: int | float | None = None,
    entry_key: str = "",
) -> dict[str, Any]:
    """Append a timestamped checkpoint entry to `Daily · YYYY-MM-DD` and keep its top index in sync.

    Uses revision-checked `replace`/`insert_after` + `append` operations, retries once on `409 stale_revision`,
    never retries over `409 human_edited`, and is idempotent when `entry_key` (or identical bullet) already exists.
    """
    date_str, ts_label = utc_date_and_time(now_unix)
    title = daily_log_title(date_str)
    clean_bullet = " ".join(summary_bullet.splitlines()).strip()[:MAX_CHECKPOINT_SUMMARY_CHARS]
    clean_detail = detail_markdown.strip()[:MAX_CHECKPOINT_DETAIL_CHARS]
    marker = f"<!-- {entry_key} -->" if entry_key.strip() else ""
    index_line = f"- {ts_label} — {clean_bullet}"
    entry_block = f"### {ts_label} — {clean_bullet}\n{clean_detail}"
    if marker:
        entry_block = f"{entry_block}\n{marker}"

    read_token = await token_provider.get_token(agent_id, trigger_id, "wiki:read")
    existing_meta = await _find_page_in_folder(write_client, read_token, title, folder)

    if existing_meta is None:
        write_token = await token_provider.get_token(agent_id, trigger_id, "wiki:write")
        initial_md = build_daily_log_initial_markdown(
            date_str=date_str,
            timestamp_label=ts_label,
            summary_bullet=clean_bullet,
            detail_markdown=f"{clean_detail}\n{marker}".strip() if marker else clean_detail,
        )
        created = await write_client.create_page(
            write_token,
            title=title,
            folder=folder,
            markdown=initial_md,
            summary=f"Daily log for {folder} on {date_str}.",
            idempotency_key=f"daily-log:{folder}:{date_str}",
            sources=list(sources),
        )
        return {
            "document_id": str(created.get("id") or created.get("document_id") or ""),
            "title": title,
            "folder": folder,
            "url": str(created.get("url") or ""),
            "status": "created",
        }

    doc_id = str(existing_meta.get("id") or existing_meta.get("document_id") or "")
    doc_url = str(existing_meta.get("url") or "")
    page = await write_client.read_page(read_token, doc_id)
    blocks = page.get("blocks") if isinstance(page.get("blocks"), list) else []

    full_text = "\n".join(str(b.get("markdown") or "") for b in blocks if isinstance(b, dict))
    if marker:
        if marker in full_text:
            return {
                "document_id": doc_id,
                "title": title,
                "folder": folder,
                "url": doc_url,
                "status": "unchanged",
            }
    elif clean_bullet and f"— {clean_bullet}" in full_text:
        return {
            "document_id": doc_id,
            "title": title,
            "folder": folder,
            "url": doc_url,
            "status": "unchanged",
        }

    ops: list[dict[str, Any]] = []
    # Find the `## Index` block so we keep the index in sync at the top of the page.
    index_blk = None
    for blk in blocks:
        if not isinstance(blk, dict):
            continue
        md = str(blk.get("markdown") or "")
        if "## Index" in md:
            index_blk = blk
            break

    if index_blk is not None and index_blk.get("id") and index_blk.get("revision") is not None:
        md = str(index_blk.get("markdown") or "").rstrip("\n")
        last_line = md.splitlines()[-1] if md.splitlines() else ""
        if last_line and md.count(last_line) == 1:
            ops.append(
                {
                    "op": "replace",
                    "block": str(index_blk["id"]),
                    "revision": index_blk["revision"],
                    "find": last_line,
                    "replace": f"{last_line}\n{index_line}",
                }
            )
        else:
            ops.append(
                {
                    "op": "insert_after",
                    "block": str(index_blk["id"]),
                    "revision": index_blk["revision"],
                    "markdown": index_line,
                }
            )
    else:
        ops.append({"op": "append", "markdown": f"## Index\n{index_line}"})

    ops.append({"op": "append", "markdown": entry_block})

    write_token = await token_provider.get_token(agent_id, trigger_id, "wiki:write")
    try:
        res = await write_client.edit_page(
            write_token,
            doc_id,
            ops,
            sources=list(sources),
            summary=f"Daily log for {folder} on {date_str}.",
        )
    except WriteAPIError as exc:
        if exc.status_code == 409 and exc.code == "human_edited":
            return {
                "document_id": doc_id,
                "title": title,
                "folder": folder,
                "url": doc_url,
                "status": "skipped_human_edited",
                "retried": False,
            }
        if exc.status_code == 409 and exc.code == "stale_revision":
            latest_page = await write_client.read_page(read_token, doc_id)
            latest_blocks = latest_page.get("blocks") if isinstance(latest_page.get("blocks"), list) else []
            merged, merr = merge_edit_operations(ops, latest_blocks)
            if merged is None:
                return {
                    "document_id": doc_id,
                    "title": title,
                    "folder": folder,
                    "url": doc_url,
                    "status": "conflict",
                    "error": merr,
                }
            res = await write_client.edit_page(
                write_token,
                doc_id,
                merged,
                sources=list(sources),
                summary=f"Daily log for {folder} on {date_str}.",
            )
        else:
            raise

    is_suggestion = bool(res.get("suggestion") or res.get("status") == "suggested" or res.get("kind") == "suggestion")
    return {
        "document_id": doc_id,
        "title": title,
        "folder": folder,
        "url": str(res.get("url") or doc_url),
        "status": "suggested" if is_suggestion else "updated",
    }
