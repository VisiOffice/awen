"""Nightly summary scheduled runner updating VisiWrite team memory (#79)."""

from __future__ import annotations

from dataclasses import dataclass, field
from datetime import datetime, timezone
import json
import logging
import re
from typing import Any

from .awen_client import AwenClient
from .config import RuntimeConfig
from .glossary_tools import upsert_glossary_term
from .memory_pages import (
    _find_page_in_folder,
    append_daily_log_entry,
    channel_notes_folder,
    utc_date_and_time,
)
from .providers import ProviderRegistry, parse_model_id
from .write_client import WriteAPIError, WriteClient, WriteTokenProvider
from .write_tools import build_message_url, merge_edit_operations

logger = logging.getLogger("awen.agent_runtime.nightly_summary")

NIGHTLY_SUMMARY_PROMPT_PREFIX = "[awen:nightly_summary]"
DEFAULT_MAX_TOKENS_PER_RUN = 40_000
DEFAULT_MAX_TOKENS_PER_CHANNEL = 8_000


def is_nightly_summary_trigger(delivery: dict[str, Any]) -> bool:
    trigger = delivery.get("trigger") if isinstance(delivery.get("trigger"), dict) else {}
    ctx = delivery.get("context") if isinstance(delivery.get("context"), dict) else {}
    if str(trigger.get("kind") or "") != "automation_run":
        return False
    prompt = str(ctx.get("prompt") or trigger.get("prompt") or "").strip()
    return prompt.startswith(NIGHTLY_SUMMARY_PROMPT_PREFIX)


@dataclass
class NightlyRunSummary:
    run_id: str = ""
    status: str = "completed"
    channels_scanned: int = 0
    channels_skipped: int = 0
    tokens_used: int = 0
    changes: list[dict[str, Any]] = field(default_factory=list)
    errors: list[str] = field(default_factory=list)


def _extract_json_object(raw_text: str) -> dict[str, Any] | None:
    text = raw_text.strip()
    if not text:
        return None
    if text.startswith("```"):
        lines = text.splitlines()
        if len(lines) >= 3:
            text = "\n".join(lines[1:-1]).strip()
    try:
        parsed = json.loads(text)
        if isinstance(parsed, dict):
            return parsed
    except Exception:
        pass
    start = text.find("{")
    end = text.rfind("}")
    if start >= 0 and end > start:
        try:
            parsed = json.loads(text[start : end + 1])
            if isinstance(parsed, dict):
                return parsed
        except Exception:
            pass
    return None


def _usage_total(usage: dict[str, int] | None) -> int:
    if not isinstance(usage, dict):
        return 0
    return int(usage.get("input_tokens", 0)) + int(usage.get("output_tokens", 0))


def _slugify(text: str) -> str:
    slug = re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")
    return slug[:64] or "topic"


def _build_sources_for_ids(
    msg_ids: list[str],
    *,
    messages_by_id: dict[str, dict[str, Any]],
    actors_by_id: dict[str, dict[str, Any]],
    channel_name: str,
    channel_id: str,
    public_url: str,
    workspace_slug: str,
) -> list[dict[str, str]]:
    out: list[dict[str, str]] = []
    seen: set[str] = set()
    for raw_id in msg_ids:
        mid = str(raw_id or "").strip()
        if not mid or mid in seen:
            continue
        msg = messages_by_id.get(mid)
        if msg is None:
            continue
        seen.add(mid)
        author_id = str(msg.get("author_id") or "")
        handle = str((actors_by_id.get(author_id) or {}).get("handle") or "").strip()
        ch_part = f"#{channel_name}" if channel_name else channel_id
        label = f"{ch_part} — @{handle}" if handle else f"{ch_part} ({mid})"
        url = build_message_url(
            public_url,
            workspace_slug,
            channel_name,
            mid,
            str(msg.get("thread_root_id") or ""),
        )
        entry: dict[str, str] = {"kind": "awen-message", "label": label}
        if url:
            entry["url"] = url
        out.append(entry)
    return out


async def _scheduled_edit_with_human_guard(
    *,
    write_client: WriteClient,
    token_provider: WriteTokenProvider,
    agent_id: str,
    trigger_id: str,
    document_id: str,
    doc_url: str,
    operations: list[dict[str, Any]],
    sources: list[dict[str, str]],
    summary: str = "",
) -> tuple[str, str]:
    """Apply a scheduled edit. NEVER retries on 409 human_edited; treats suggestion responses as complete.

    Returns `(status, url)` where status is `"updated"`, `"suggested"`, or `"skipped_human_edited"`.
    """
    write_token = await token_provider.get_token(agent_id, trigger_id, "wiki:write")
    try:
        res = await write_client.edit_page(
            write_token,
            document_id,
            operations,
            sources=sources,
            summary=summary,
        )
    except WriteAPIError as exc:
        if exc.status_code == 409 and exc.code == "human_edited":
            # Corrections stick (#79 / visiwrite-web#109): leave it to the person, never retry.
            return "skipped_human_edited", doc_url
        if exc.status_code == 409 and exc.code == "stale_revision":
            read_token = await token_provider.get_token(agent_id, trigger_id, "wiki:read")
            latest_page = await write_client.read_page(read_token, document_id)
            latest_blocks = latest_page.get("blocks") if isinstance(latest_page.get("blocks"), list) else []
            merged, merr = merge_edit_operations(operations, latest_blocks)
            if merged is None:
                raise WriteAPIError(409, f"Scheduled merge conflict: {merr}", code="merge_conflict") from exc
            try:
                res = await write_client.edit_page(
                    write_token,
                    document_id,
                    merged,
                    sources=sources,
                    summary=summary,
                )
            except WriteAPIError as retry_exc:
                if retry_exc.status_code == 409 and retry_exc.code == "human_edited":
                    return "skipped_human_edited", doc_url
                raise
        else:
            raise

    is_suggestion = bool(res.get("suggestion") or res.get("status") == "suggested" or res.get("kind") == "suggestion")
    final_url = str(res.get("url") or doc_url)
    return ("suggested" if is_suggestion else "updated"), final_url


async def _upsert_workspace_topic_page(
    *,
    write_client: WriteClient,
    token_provider: WriteTokenProvider,
    agent_id: str,
    trigger_id: str,
    title: str,
    updates: list[str],
    sources: list[dict[str, str]],
    date_str: str,
) -> dict[str, Any]:
    read_token = await token_provider.get_token(agent_id, trigger_id, "wiki:read")
    existing = await _find_page_in_folder(write_client, read_token, title, "")
    marker = f"<!-- nightly-topic:{date_str}:{_slugify(title)} -->"
    section_md = (
        f"## Update · {date_str}\n"
        + "\n".join(f"- {u}" for u in updates)
        + f"\n{marker}"
    )

    if existing is None:
        write_token = await token_provider.get_token(agent_id, trigger_id, "wiki:write")
        created = await write_client.create_page(
            write_token,
            title=title,
            markdown=f"# {title}\n\n{section_md}\n",
            summary=f"Cross-channel workspace notes on {title}.",
            idempotency_key=f"nightly-topic:{_slugify(title)}:{date_str}",
            sources=sources,
        )
        return {
            "document_id": str(created.get("id") or created.get("document_id") or ""),
            "title": title,
            "url": str(created.get("url") or ""),
            "kind": "workspace_page",
            "status": "created",
        }

    doc_id = str(existing.get("id") or existing.get("document_id") or "")
    doc_url = str(existing.get("url") or "")
    page = await write_client.read_page(read_token, doc_id)
    blocks = page.get("blocks") if isinstance(page.get("blocks"), list) else []
    full_text = "\n".join(str(b.get("markdown") or "") for b in blocks if isinstance(b, dict))
    if marker in full_text:
        return {
            "document_id": doc_id,
            "title": title,
            "url": doc_url,
            "kind": "workspace_page",
            "status": "unchanged",
        }

    status, final_url = await _scheduled_edit_with_human_guard(
        write_client=write_client,
        token_provider=token_provider,
        agent_id=agent_id,
        trigger_id=trigger_id,
        document_id=doc_id,
        doc_url=doc_url,
        operations=[{"op": "append", "markdown": section_md}],
        sources=sources,
        summary=f"Cross-channel workspace notes on {title}.",
    )
    return {
        "document_id": doc_id,
        "title": title,
        "url": final_url,
        "kind": "workspace_page",
        "status": status,
    }


async def _upsert_person_working_on(
    *,
    write_client: WriteClient,
    token_provider: WriteTokenProvider,
    agent_id: str,
    trigger_id: str,
    handle: str,
    display_name: str,
    items: list[str],
    sources: list[dict[str, str]],
    date_str: str,
) -> dict[str, Any]:
    clean_handle = handle.strip().lstrip("@")
    title = display_name.strip() or f"@{clean_handle}"
    folder = "People"
    marker = f"<!-- nightly-working-on:{date_str}:{clean_handle} -->"
    working_on_md = (
        f"## Working on\n"
        f"_Updated {date_str} from public channels:_\n"
        + "\n".join(f"- {it}" for it in items)
        + f"\n{marker}"
    )

    read_token = await token_provider.get_token(agent_id, trigger_id, "wiki:read")
    existing = await _find_page_in_folder(write_client, read_token, title, folder)
    if existing is None and title != f"@{clean_handle}":
        existing = await _find_page_in_folder(write_client, read_token, f"@{clean_handle}", folder)

    if existing is None:
        write_token = await token_provider.get_token(agent_id, trigger_id, "wiki:write")
        created = await write_client.create_page(
            write_token,
            title=title,
            folder=folder,
            markdown=f"# {title} (@{clean_handle})\n\n{working_on_md}\n",
            summary=f"Public activity and current focus for {title} (@{clean_handle}).",
            idempotency_key=f"people-working-on:{clean_handle}:{date_str}",
            sources=sources,
        )
        return {
            "document_id": str(created.get("id") or created.get("document_id") or ""),
            "title": title,
            "url": str(created.get("url") or ""),
            "kind": "working_on",
            "status": "created",
        }

    doc_id = str(existing.get("id") or existing.get("document_id") or "")
    doc_url = str(existing.get("url") or "")
    page = await write_client.read_page(read_token, doc_id)
    blocks = page.get("blocks") if isinstance(page.get("blocks"), list) else []
    full_text = "\n".join(str(b.get("markdown") or "") for b in blocks if isinstance(b, dict))
    if marker in full_text:
        return {
            "document_id": doc_id,
            "title": title,
            "url": doc_url,
            "kind": "working_on",
            "status": "unchanged",
        }

    # Replace existing `## Working on` block so human edits on that block trigger Write's
    # scheduled protection (suggestion or 409 human_edited).
    target_blk = next(
        (b for b in blocks if isinstance(b, dict) and "## Working on" in str(b.get("markdown") or "")),
        None,
    )
    if target_blk is not None and target_blk.get("id") and target_blk.get("revision") is not None:
        old_md = str(target_blk.get("markdown") or "")
        ops: list[dict[str, Any]] = [
            {
                "op": "replace",
                "block": str(target_blk["id"]),
                "revision": target_blk["revision"],
                "find": old_md,
                "replace": working_on_md,
            }
        ]
    else:
        ops = [{"op": "append", "markdown": working_on_md}]

    status, final_url = await _scheduled_edit_with_human_guard(
        write_client=write_client,
        token_provider=token_provider,
        agent_id=agent_id,
        trigger_id=trigger_id,
        document_id=doc_id,
        doc_url=doc_url,
        operations=ops,
        sources=sources,
        summary=f"Public activity and current focus for {title} (@{clean_handle}).",
    )
    return {
        "document_id": doc_id,
        "title": title,
        "url": final_url,
        "kind": "working_on",
        "status": status,
    }


async def run_nightly_summary(
    *,
    client: AwenClient,
    providers: ProviderRegistry,
    config: RuntimeConfig,
    actor: dict[str, Any],
    profile: dict[str, Any],
    delivery: dict[str, Any],
    write_client: WriteClient | None,
    write_token_provider: WriteTokenProvider | None,
    now_unix: int | None = None,
) -> NightlyRunSummary:
    """Execute one workspace nightly summary scheduled run across public, non-archived channels only."""
    trigger = delivery.get("trigger") or {}
    trigger_id = str(trigger.get("id") or "")
    agent_id = str(actor.get("id") or trigger.get("agent_actor_id") or "")
    workspace_id = str(trigger.get("workspace_id") or actor.get("workspace_id") or "")

    summary = NightlyRunSummary()

    if write_client is None or write_token_provider is None:
        summary.status = "failed"
        summary.errors.append("AWEN_WRITE_URL is not configured for nightly summary")
        return summary

    # Fetch workspace nightly summary config (token caps + last message cutoff).
    ns_cfg: dict[str, Any] = {}
    try:
        ns_cfg = await client.get_nightly_summary_config(workspace_id)
    except Exception as exc:
        logger.debug("Using default nightly summary config for ws=%s: %s", workspace_id, exc)

    since_cutoff = int(ns_cfg.get("last_message_cutoff_at") or 0)
    max_tokens_per_run = int(ns_cfg.get("max_tokens_per_run") or DEFAULT_MAX_TOKENS_PER_RUN)
    max_tokens_per_channel = int(ns_cfg.get("max_tokens_per_channel") or DEFAULT_MAX_TOKENS_PER_CHANNEL)

    # Fetch strictly public, non-archived channel activity since last run.
    activity = await client.get_public_activity(
        workspace_id,
        agent_id=agent_id,
        since=since_cutoff,
        limit=200,
    )
    until_ts = int(now_unix if now_unix is not None else (activity.get("until") or datetime.now(tz=timezone.utc).timestamp()))
    date_str, _ = utc_date_and_time(until_ts)

    # Best-effort workspace slug for building canonical Awen message source URLs.
    ws_slug = ""
    try:
        me = await client.get_me(agent_id)
        ws_slug = str((me.get("workspace") or {}).get("slug") or "")
    except Exception:
        pass

    # Record run start in Awen server (best-effort).
    try:
        created_run = await client.create_nightly_summary_run(
            workspace_id,
            agent_actor_id=agent_id,
            trigger_id=trigger_id,
            cutoff_from=since_cutoff,
            cutoff_to=until_ts,
        )
        summary.run_id = str(created_run.get("id") or "")
    except Exception as exc:
        logger.debug("Could not create nightly run log record: %s", exc)

    actors_by_id: dict[str, dict[str, Any]] = {
        str(a["id"]): a for a in (activity.get("actors") or []) if isinstance(a, dict) and a.get("id")
    }
    actors_by_handle: dict[str, dict[str, Any]] = {
        str(a.get("handle") or "").lower(): a for a in actors_by_id.values() if a.get("handle")
    }

    rel_provider_name, rel_model_name = parse_model_id(config.relevance_model, config.default_model)
    rel_provider = providers.get(rel_provider_name)
    main_provider_name, main_model_name = parse_model_id(profile.get("model"), config.default_model)
    main_provider = providers.get(main_provider_name)

    # Accumulators for cross-channel topics & people's "Working on" sections.
    # topic_key -> {"title": str, "channels": set[str], "updates": list[str], "sources": list[dict]}
    topics_acc: dict[str, dict[str, Any]] = {}
    # handle_lower -> {"handle": str, "display_name": str, "items": list[str], "sources": list[dict]}
    working_on_acc: dict[str, dict[str, Any]] = {}
    glossary_items: list[tuple[str, str, dict[str, str]]] = []
    max_seen_msg_ts = since_cutoff

    raw_channels = activity.get("channels") or []
    for entry in raw_channels:
        if not isinstance(entry, dict):
            continue
        ch = entry.get("channel") if isinstance(entry.get("channel"), dict) else {}
        # Defense-in-depth: NEVER read private channels, DMs, group DMs, or archived channels.
        if ch.get("kind") != "public" or int(ch.get("archived_at") or 0) != 0:
            summary.channels_skipped += 1
            continue

        ch_id = str(ch.get("id") or "")
        ch_name = str(ch.get("name") or ch_id)
        msgs = [m for m in (entry.get("messages") or []) if isinstance(m, dict) and str(m.get("body") or "").strip()]
        if not msgs:
            summary.channels_skipped += 1
            continue

        if summary.tokens_used >= max_tokens_per_run:
            summary.status = "partial"
            summary.channels_skipped += 1
            continue

        for m in msgs:
            ts = int(m.get("created_at") or 0)
            if ts > max_seen_msg_ts:
                max_seen_msg_ts = ts

        msgs_by_id = {str(m["id"]): m for m in msgs if m.get("id")}
        formatted_lines = []
        for m in msgs:
            aid = str(m.get("author_id") or "")
            handle = str((actors_by_id.get(aid) or {}).get("handle") or aid or "unknown")
            formatted_lines.append(f"[{m.get('id', '')}] @{handle}: {str(m.get('body') or '').strip()}")
        transcript_text = "\n".join(formatted_lines)[:12_000]

        # 1. Cheap relevance pass first to skip quiet/chitchat channels.
        channel_tokens = 0
        try:
            rel_resp = await rel_provider.create_turn(
                model=rel_model_name,
                system_prompt=(
                    "Decide whether this public channel's messages contain meaningful work updates, "
                    "decisions, topic discussions, or glossary definitions worth recording in team memory. "
                    'Reply ONLY with JSON: {"worth_recording": true|false, "reason": "..."}'
                ),
                tools=[],
                messages=[{"role": "user", "content": f"Channel: #{ch_name}\n\n{transcript_text}"}],
                max_tokens=200,
            )
            rel_toks = _usage_total(rel_resp.usage)
            channel_tokens += rel_toks
            summary.tokens_used += rel_toks
            rel_json = _extract_json_object(rel_resp.text)
            if rel_json is not None and rel_json.get("worth_recording") is False:
                summary.channels_skipped += 1
                continue
        except Exception as exc:
            summary.errors.append(f"#{ch_name} relevance check failed: {exc}")
            summary.channels_skipped += 1
            continue

        if summary.tokens_used >= max_tokens_per_run or channel_tokens >= max_tokens_per_channel:
            summary.status = "partial"
            summary.channels_skipped += 1
            continue

        # 2. Main extraction pass for this public channel.
        summary.channels_scanned += 1
        try:
            extract_budget = min(
                config.max_tokens,
                max(512, max_tokens_per_channel - channel_tokens),
                max(512, max_tokens_per_run - summary.tokens_used),
            )
            ext_resp = await main_provider.create_turn(
                model=main_model_name,
                system_prompt=(
                    "Extract structured team memory from public Awen channel messages. "
                    "Only cite real message IDs shown in brackets `[msg_...]`. "
                    "Separate decisions from proposals; never fabricate facts. "
                    "Return ONLY valid JSON with keys:\n"
                    '{"channel_summary":{"headline":"...","bullets":["..."],"source_message_ids":["..."]},'
                    '"topics":[{"title":"...","update":"...","source_message_ids":["..."]}],'
                    '"working_on":[{"actor_handle":"...","summary":"...","source_message_ids":["..."]}],'
                    '"glossary_terms":[{"term":"...","definition":"...","source_message_ids":["..."]}]}'
                ),
                tools=[],
                messages=[{"role": "user", "content": f"Channel: #{ch_name} (date={date_str})\n\n{transcript_text}"}],
                max_tokens=extract_budget,
            )
            ext_toks = _usage_total(ext_resp.usage)
            channel_tokens += ext_toks
            summary.tokens_used += ext_toks
            extracted = _extract_json_object(ext_resp.text) or {}
        except Exception as exc:
            summary.errors.append(f"#{ch_name} extraction failed: {exc}")
            continue

        # 2a. Append channel's daily summary to its Channel Notes (#77).
        ch_sum = extracted.get("channel_summary")
        if isinstance(ch_sum, dict):
            headline = str(ch_sum.get("headline") or f"Daily summary for #{ch_name}").strip()
            bullets = [str(b).strip() for b in (ch_sum.get("bullets") or []) if str(b).strip()]
            src_ids = list(ch_sum.get("source_message_ids") or []) or [str(msgs[-1].get("id") or "")]
            sources = _build_sources_for_ids(
                src_ids,
                messages_by_id=msgs_by_id,
                actors_by_id=actors_by_id,
                channel_name=ch_name,
                channel_id=ch_id,
                public_url=config.effective_public_url,
                workspace_slug=ws_slug,
            )
            if bullets or headline:
                detail_md = "\n".join(f"- {b}" for b in bullets) if bullets else headline
                try:
                    ch_res = await append_daily_log_entry(
                        write_client=write_client,
                        token_provider=write_token_provider,
                        agent_id=agent_id,
                        trigger_id=trigger_id,
                        folder=channel_notes_folder(ch_name),
                        summary_bullet=headline,
                        detail_markdown=detail_md,
                        sources=sources,
                        now_unix=until_ts,
                        entry_key=f"nightly:{date_str}:{ch_id}:{since_cutoff}",
                    )
                    summary.changes.append(
                        {
                            "document_id": str(ch_res.get("document_id") or ""),
                            "title": f"{channel_notes_folder(ch_name)} / {ch_res.get('title', '')}",
                            "url": str(ch_res.get("url") or ""),
                            "kind": "channel_note",
                            "status": str(ch_res.get("status") or "updated"),
                        }
                    )
                except Exception as exc:
                    summary.errors.append(f"#{ch_name} daily log write failed: {exc}")

        # 2b. Collect topics for cross-channel workspace page updates.
        for topic in (extracted.get("topics") or []):
            if not isinstance(topic, dict):
                continue
            t_title = str(topic.get("title") or "").strip()
            t_update = str(topic.get("update") or "").strip()
            if not t_title or not t_update:
                continue
            t_sources = _build_sources_for_ids(
                list(topic.get("source_message_ids") or []) or [str(msgs[-1].get("id") or "")],
                messages_by_id=msgs_by_id,
                actors_by_id=actors_by_id,
                channel_name=ch_name,
                channel_id=ch_id,
                public_url=config.effective_public_url,
                workspace_slug=ws_slug,
            )
            t_key = t_title.lower()
            slot = topics_acc.setdefault(
                t_key,
                {"title": t_title, "channels": set(), "updates": [], "sources": []},
            )
            slot["channels"].add(ch_id)
            slot["updates"].append(f"(#{ch_name}) {t_update}")
            slot["sources"].extend(t_sources)

        # 2c. Collect each person's public "Working on" updates.
        for wo in (extracted.get("working_on") or []):
            if not isinstance(wo, dict):
                continue
            handle = str(wo.get("actor_handle") or "").strip().lstrip("@")
            wo_text = str(wo.get("summary") or "").strip()
            if not handle or not wo_text:
                continue
            act_info = actors_by_handle.get(handle.lower()) or {}
            # Skip non-human agents for personal "Working on" profiles.
            if act_info.get("kind") == "agent":
                continue
            wo_sources = _build_sources_for_ids(
                list(wo.get("source_message_ids") or []) or [str(msgs[-1].get("id") or "")],
                messages_by_id=msgs_by_id,
                actors_by_id=actors_by_id,
                channel_name=ch_name,
                channel_id=ch_id,
                public_url=config.effective_public_url,
                workspace_slug=ws_slug,
            )
            slot = working_on_acc.setdefault(
                handle.lower(),
                {
                    "handle": handle,
                    "display_name": str(act_info.get("display_name") or handle),
                    "items": [],
                    "sources": [],
                },
            )
            slot["items"].append(f"(#{ch_name}) {wo_text}")
            slot["sources"].extend(wo_sources)

        # 2d. Collect clearly defined Glossary terms (#76).
        for gt in (extracted.get("glossary_terms") or []):
            if not isinstance(gt, dict):
                continue
            term = str(gt.get("term") or "").strip()
            defn = str(gt.get("definition") or "").strip()
            if not term or not defn:
                continue
            gt_sources = _build_sources_for_ids(
                list(gt.get("source_message_ids") or []),
                messages_by_id=msgs_by_id,
                actors_by_id=actors_by_id,
                channel_name=ch_name,
                channel_id=ch_id,
                public_url=config.effective_public_url,
                workspace_slug=ws_slug,
            )
            if not gt_sources:
                continue  # Never save unsourced glossary terms
            glossary_items.append((term, defn, gt_sources[0]))

    # 3. Update workspace pages for topics that came up in multiple public channels.
    for slot in topics_acc.values():
        if len(slot["channels"]) < 2:
            continue
        try:
            res = await _upsert_workspace_topic_page(
                write_client=write_client,
                token_provider=write_token_provider,
                agent_id=agent_id,
                trigger_id=trigger_id,
                title=slot["title"],
                updates=slot["updates"],
                sources=slot["sources"],
                date_str=date_str,
            )
            summary.changes.append(res)
        except Exception as exc:
            summary.errors.append(f"Workspace topic '{slot['title']}' update failed: {exc}")

    # 4. Update each person's "Working on" section.
    for slot in working_on_acc.values():
        try:
            res = await _upsert_person_working_on(
                write_client=write_client,
                token_provider=write_token_provider,
                agent_id=agent_id,
                trigger_id=trigger_id,
                handle=slot["handle"],
                display_name=slot["display_name"],
                items=slot["items"],
                sources=slot["sources"],
                date_str=date_str,
            )
            summary.changes.append(res)
        except Exception as exc:
            summary.errors.append(f"Working-on update for @{slot['handle']} failed: {exc}")

    # 5. Upsert clearly defined Glossary terms (#76).
    for term, defn, src in glossary_items:
        try:
            g_res = await upsert_glossary_term(
                write_client=write_client,
                token_provider=write_token_provider,
                agent_id=agent_id,
                trigger_id=trigger_id,
                workspace_id=workspace_id,
                term=term,
                definition=defn,
                source_entry=src,
            )
            summary.changes.append(
                {
                    "document_id": str(g_res.get("document_id") or ""),
                    "title": f"Glossary: {term}",
                    "url": str(g_res.get("url") or ""),
                    "kind": "glossary",
                    "status": str(g_res.get("status") or "updated"),
                }
            )
        except Exception as exc:
            summary.errors.append(f"Glossary term '{term}' update failed: {exc}")

    # Persist final run log back to Awen server (best-effort).
    if summary.run_id:
        try:
            await client.update_nightly_summary_run(
                workspace_id,
                summary.run_id,
                {
                    "status": summary.status,
                    "finished_at": int(datetime.now(tz=timezone.utc).timestamp()),
                    "cutoff_to": max_seen_msg_ts if max_seen_msg_ts > since_cutoff else until_ts,
                    "channels_scanned": summary.channels_scanned,
                    "channels_skipped": summary.channels_skipped,
                    "tokens_used": summary.tokens_used,
                    "changes": summary.changes,
                    "errors": summary.errors,
                },
            )
        except Exception as exc:
            logger.debug("Could not update nightly run log record: %s", exc)

    return summary
