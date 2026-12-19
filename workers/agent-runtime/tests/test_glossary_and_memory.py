"""Unit and mocked-Write tests for #76 (Glossary) and #77 (Agent notes, daily logs, index pages, playbooks)."""

from __future__ import annotations

import json
from typing import Any

import httpx
import pytest

from agent_runtime.config import RuntimeConfig
from agent_runtime.glossary_tools import GLOSSARY_PAGE_TITLE, parse_glossary_blocks
from agent_runtime.memory_pages import (
    PageSummaryCache,
    agent_notes_folder,
    append_daily_log_entry,
)
from agent_runtime.providers.base import ToolUseBlock
from agent_runtime.providers.fake_provider import FakeProvider, make_text_response, make_thinking_tool_use_response
from agent_runtime.providers import ProviderRegistry
from agent_runtime.runner import handle_trigger
from agent_runtime.tools import DEFAULT_ALLOWED_TOOLS, build_exposed_tools, effective_allowed_tools
from agent_runtime.write_client import WriteClient, WriteTokenProvider


class MockWriteServer:
    """In-memory mock VisiWrite HTTP server implementing search, read, edit, create, and 409 conflicts."""

    def __init__(self, *, human_edited_doc_ids: set[str] | None = None, suggest_doc_ids: set[str] | None = None) -> None:
        self.pages: dict[str, dict[str, Any]] = {}
        self.next_id = 1
        self.requests: list[tuple[str, str, dict[str, Any] | None]] = []
        self.human_edited_doc_ids: set[str] = set(human_edited_doc_ids or ())
        self.suggest_doc_ids: set[str] = set(suggest_doc_ids or ())
        self.fail_stale_once_docs: set[str] = set()

    def seed_page(
        self,
        doc_id: str,
        *,
        title: str,
        folder: str = "",
        summary: str = "",
        blocks: list[dict[str, Any]],
        revision: int = 1,
    ) -> None:
        self.pages[doc_id] = {
            "id": doc_id,
            "title": title,
            "folder": folder,
            "summary": summary,
            "revision": revision,
            "url": f"https://write.example.test/docs/{doc_id}",
            "blocks": [dict(b) for b in blocks],
            "sources_history": [],
        }

    def transport(self) -> httpx.MockTransport:
        def handler(request: httpx.Request) -> httpx.Response:
            method = request.method
            path = request.url.path
            body = json.loads(request.content.decode("utf-8")) if request.content else None
            self.requests.append((method, path, body))

            if method == "GET" and path == "/api/wiki/search":
                q = (request.url.params.get("q") or "").strip().lower()
                folder = (request.url.params.get("folder") or "").strip().lower()
                hits = []
                for p in self.pages.values():
                    if folder and p["folder"].lower() != folder:
                        continue
                    haystack = " ".join(
                        [p["title"], p["summary"], *[str(b.get("markdown") or "") for b in p["blocks"]]]
                    ).lower()
                    if not q or q in haystack:
                        hits.append(
                            {
                                "id": p["id"],
                                "title": p["title"],
                                "summary": p["summary"],
                                "folder": p["folder"],
                                "url": p["url"],
                                "revision": p["revision"],
                            }
                        )
                return httpx.Response(200, json={"results": hits})

            if method == "GET" and path.startswith("/api/documents/") and path.endswith("/blocks"):
                doc_id = path.split("/")[3]
                p = self.pages.get(doc_id)
                if not p:
                    return httpx.Response(404, json={"code": "not_found", "message": "not found"})
                return httpx.Response(
                    200,
                    json={
                        "id": p["id"],
                        "title": p["title"],
                        "folder": p["folder"],
                        "summary": p["summary"],
                        "revision": p["revision"],
                        "url": p["url"],
                        "blocks": p["blocks"],
                    },
                )

            if method == "POST" and path == "/api/wiki/pages":
                assert isinstance(body, dict)
                doc_id = f"doc_{self.next_id}"
                self.next_id += 1
                md = str(body.get("markdown") or "")
                chunks = [c.strip() for c in md.split("\n\n") if c.strip()]
                blocks = [{"id": f"b{i+1}", "revision": 1, "markdown": c} for i, c in enumerate(chunks)]
                self.pages[doc_id] = {
                    "id": doc_id,
                    "title": str(body.get("title") or ""),
                    "folder": str(body.get("folder") or ""),
                    "summary": str(body.get("summary") or ""),
                    "revision": 1,
                    "url": f"https://write.example.test/docs/{doc_id}",
                    "blocks": blocks,
                    "sources_history": [list(body.get("sources") or [])],
                }
                return httpx.Response(
                    201,
                    json={"id": doc_id, "url": self.pages[doc_id]["url"], "revision": 1},
                )

            if method == "POST" and path.startswith("/api/documents/") and path.endswith("/agent/edit"):
                assert isinstance(body, dict)
                doc_id = path.split("/")[3]
                p = self.pages.get(doc_id)
                if not p:
                    return httpx.Response(404, json={"code": "not_found", "message": "not found"})
                if doc_id in self.human_edited_doc_ids:
                    return httpx.Response(
                        409,
                        json={"code": "human_edited", "message": "Block was edited by a human"},
                    )
                if doc_id in self.fail_stale_once_docs:
                    self.fail_stale_once_docs.remove(doc_id)
                    for b in p["blocks"]:
                        b["revision"] = int(b.get("revision", 1)) + 1
                    p["revision"] += 1
                    return httpx.Response(
                        409,
                        json={"code": "stale_revision", "message": "Revision changed"},
                    )
                if doc_id in self.suggest_doc_ids:
                    p["sources_history"].append(list(body.get("sources") or []))
                    return httpx.Response(
                        200,
                        json={"id": doc_id, "url": p["url"], "status": "suggested", "suggestion": True},
                    )
                for op in body.get("operations") or []:
                    kind = op["op"]
                    if kind == "replace":
                        blk = next((b for b in p["blocks"] if b["id"] == op["block"]), None)
                        assert blk is not None, f"missing block {op['block']}"
                        assert blk["revision"] == op["revision"], "revision mismatch"
                        assert op["find"] in blk["markdown"]
                        blk["markdown"] = blk["markdown"].replace(op["find"], op["replace"], 1)
                        blk["revision"] += 1
                    elif kind == "insert_after":
                        idx = next((i for i, b in enumerate(p["blocks"]) if b["id"] == op["block"]), -1)
                        assert idx >= 0
                        new_blk = {
                            "id": f"b{len(p['blocks']) + 1}",
                            "revision": 1,
                            "markdown": op["markdown"],
                        }
                        p["blocks"].insert(idx + 1, new_blk)
                    elif kind == "append":
                        p["blocks"].append(
                            {
                                "id": f"b{len(p['blocks']) + 1}",
                                "revision": 1,
                                "markdown": op["markdown"],
                            }
                        )
                p["revision"] += 1
                p["sources_history"].append(list(body.get("sources") or []))
                return httpx.Response(200, json={"id": doc_id, "url": p["url"], "revision": p["revision"]})

            return httpx.Response(404, json={"error": f"unhandled {method} {path}"})

        return httpx.MockTransport(handler)


class FakeAwenClient:
    """Minimal fake AwenClient for runner unit tests with mocked VisiWrite."""

    def __init__(
        self,
        *,
        profile: dict[str, Any],
        recent_messages: list[dict[str, Any]] | None = None,
        actors: list[dict[str, Any]] | None = None,
        workspace_slug: str = "acme",
    ) -> None:
        self.profile = profile
        self.recent_messages = list(recent_messages or [])
        self.actors = list(actors or [])
        self.workspace_slug = workspace_slug
        self.acked: list[tuple[str, str, str]] = []
        self.posted: list[dict[str, Any]] = []
        self.drafts: list[dict[str, Any]] = []
        self.token_requests: list[tuple[str, str, str]] = []

    async def get_profile(self, agent_id: str) -> dict[str, Any]:
        return dict(self.profile)

    async def get_me(self, agent_id: str) -> dict[str, Any]:
        return {"workspace": {"id": "ws_1", "slug": self.workspace_slug}}

    async def list_messages(
        self,
        agent_id: str,
        channel_id: str,
        *,
        thread_root_id: str = "",
        limit: int = 30,
    ) -> dict[str, Any]:
        return {"messages": list(self.recent_messages), "has_more": False}

    async def list_actors(self, agent_id: str, workspace_id: str) -> list[dict[str, Any]]:
        return list(self.actors)

    async def set_status(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
        return {}

    async def post_message(self, agent_id: str, channel_id: str, body: str, **kwargs: Any) -> dict[str, Any]:
        msg = {"id": f"msg_post_{len(self.posted) + 1}", "body": body, "channel_id": channel_id}
        self.posted.append(msg)
        return msg

    async def create_draft(self, agent_id: str, channel_id: str, body: str, **kwargs: Any) -> dict[str, Any]:
        d = {"id": f"drf_{len(self.drafts) + 1}", "body": body}
        self.drafts.append(d)
        return d

    async def ack_trigger(self, agent_id: str, trigger_id: str, result: str) -> dict[str, Any]:
        self.acked.append((agent_id, trigger_id, result))
        return {"ok": True}

    async def request_write_token(self, agent_id: str, trigger_id: str, scope: str) -> dict[str, Any]:
        self.token_requests.append((agent_id, trigger_id, scope))
        return {"token": f"tok_{scope}_{trigger_id}", "expires_at": 9_999_999_999}


def test_glossary_default_and_suggest_policy() -> None:
    assert "search_glossary" in DEFAULT_ALLOWED_TOOLS
    assert "save_glossary_term" not in DEFAULT_ALLOWED_TOOLS
    assert "delete_glossary_term" not in DEFAULT_ALLOWED_TOOLS

    exposed_no_write = {t.name for t in build_exposed_tools({}, write_enabled=False)}
    assert "search_glossary" not in exposed_no_write

    exposed_with_write = {t.name for t in build_exposed_tools({}, write_enabled=True)}
    assert "search_glossary" in exposed_with_write
    assert "save_glossary_term" not in exposed_with_write

    suggest_allowed = effective_allowed_tools(
        {"allowed_tools": ["search_glossary", "save_glossary_term", "delete_glossary_term"]},
        proactive_mode="suggest",
    )
    assert "search_glossary" in suggest_allowed
    assert "save_glossary_term" not in suggest_allowed
    assert "delete_glossary_term" not in suggest_allowed


@pytest.mark.asyncio
async def test_glossary_remember_search_update_delete_and_unreadable_source_rejection() -> None:
    mock_write = MockWriteServer()
    http_client = httpx.AsyncClient(base_url="https://write.example.test", transport=mock_write.transport())
    write_client = WriteClient("https://write.example.test", http_client=http_client)

    awen = FakeAwenClient(
        profile={
            "enabled": True,
            "runtime": "hosted",
            "send_mode": "direct",
            "model": "fake/glossary-test",
            "allowed_tools": ["search_glossary", "save_glossary_term", "delete_glossary_term"],
        },
        recent_messages=[
            {
                "id": "msg_orion_1",
                "channel_id": "ch_eng",
                "author_id": "act_alice",
                "body": "@scout Remember that Project Orion means the Q3 billing migration.",
            }
        ],
        actors=[{"id": "act_alice", "handle": "alice", "display_name": "Alice"}],
    )
    tok_provider = WriteTokenProvider(awen)

    fake = FakeProvider(
        scripts={
            "glossary-test": [
                # 1. Try saving with an unreadable/forged message ID (must be rejected!)
                make_thinking_tool_use_response(
                    [
                        ToolUseBlock(
                            id="tu_bad",
                            name="save_glossary_term",
                            input={
                                "term": "SecretCode",
                                "definition": "Should fail",
                                "source_message_id": "msg_private_unreadable",
                            },
                        )
                    ]
                ),
                # 2. Save with the real readable triggering message ID -> creates Glossary page with source link!
                make_thinking_tool_use_response(
                    [
                        ToolUseBlock(
                            id="tu_save",
                            name="save_glossary_term",
                            input={
                                "term": "Project Orion",
                                "definition": "The Q3 billing migration.",
                                "source_message_id": "msg_orion_1",
                            },
                        )
                    ]
                ),
                # 3. Search glossary to verify it's findable
                make_thinking_tool_use_response(
                    [ToolUseBlock(id="tu_search", name="search_glossary", input={"query": "Orion"})]
                ),
                # 4. Delete term when told it's wrong
                make_thinking_tool_use_response(
                    [
                        ToolUseBlock(
                            id="tu_del",
                            name="delete_glossary_term",
                            input={"term": "Project Orion", "reason": "Alice said it was renamed"},
                        )
                    ]
                ),
                make_text_response("Saved, verified, and removed per your update."),
            ]
        }
    )

    cfg = RuntimeConfig(
        awen_url="https://chat.example.test",
        runtime_secret="rt",
        write_url="https://write.example.test",
        retry_base_delay_secs=0.0,
    )
    registry = ProviderRegistry(cfg, overrides={"fake": fake})

    delivery = {
        "trigger": {"id": "trg_g1", "kind": "mention", "channel_id": "ch_eng", "message_id": "msg_orion_1"},
        "context": {
            "channel_id": "ch_eng",
            "channel_name": "engineering",
            "message": awen.recent_messages[0],
            "author": {"id": "act_alice", "handle": "alice"},
        },
    }

    res = await handle_trigger(
        client=awen,  # type: ignore[arg-type]
        providers=registry,
        config=cfg,
        actor={"id": "agt_1", "handle": "scout", "display_name": "Scout", "workspace_id": "ws_1"},
        delivery=delivery,
        write_client=write_client,
        write_token_provider=tok_provider,
    )
    await http_client.aclose()

    assert res.outcome == "done"
    assert res.tool_calls == ["save_glossary_term", "save_glossary_term", "search_glossary", "delete_glossary_term"]

    # Check the created Glossary page had the verified Awen source URL attached.
    glossary_page = next(p for p in mock_write.pages.values() if p["title"] == GLOSSARY_PAGE_TITLE)
    first_sources = glossary_page["sources_history"][0]
    assert len(first_sources) == 1
    assert first_sources[0]["kind"] == "awen-message"
    assert "msg=msg_orion_1" in first_sources[0]["url"]
    assert "#engineering — @alice" in first_sources[0]["label"]

    # After delete_glossary_term, Project Orion is gone.
    remaining = parse_glossary_blocks(glossary_page["blocks"])
    assert remaining == []

    # Verify the forged source_message_id produced an error tool result.
    tool_msgs = [m for m in fake.calls[1].messages if m.get("role") == "user"]
    assert any("invalid_source_message" in json.dumps(m) for m in tool_msgs)


@pytest.mark.asyncio
async def test_index_pages_and_playbooks_cached_system_prompt_refreshes_on_revision_change() -> None:
    mock_write = MockWriteServer()
    mock_write.seed_page(
        "doc_idx_1",
        title="Engineering Map",
        summary="Links to architecture docs, on-call runbooks, and release checklists.",
        blocks=[{"id": "b1", "revision": 1, "markdown": "# Engineering Map"}],
        revision=1,
    )
    mock_write.seed_page(
        "doc_pb_1",
        title="Incident Triage Playbook",
        summary="Step-by-step guide for triaging SEV1/SEV2 incidents.",
        blocks=[{"id": "b1", "revision": 1, "markdown": "# Incident Triage Playbook"}],
        revision=1,
    )

    http_client = httpx.AsyncClient(base_url="https://write.example.test", transport=mock_write.transport())
    write_client = WriteClient("https://write.example.test", http_client=http_client)
    awen = FakeAwenClient(
        profile={
            "enabled": True,
            "runtime": "hosted",
            "send_mode": "direct",
            "model": "fake/mem-prompt",
            "index_page_ids": ["doc_idx_1"],
            "playbook_page_ids": ["doc_pb_1"],
            "daily_log_enabled": True,
            "allowed_tools": ["search_pages", "read_page", "edit_page", "create_page"],
        },
        recent_messages=[
            {"id": "msg_1", "channel_id": "ch_eng", "author_id": "act_alice", "body": "@scout Where is the deploy checklist?"}
        ],
        actors=[{"id": "act_alice", "handle": "alice"}],
    )
    tok_provider = WriteTokenProvider(awen)
    cache = PageSummaryCache()

    fake = FakeProvider(
        scripts={
            "mem-prompt": [
                make_text_response("Check the Engineering Map in VisiWrite."),
                make_text_response("Updated map checked!"),
            ]
        }
    )
    cfg = RuntimeConfig(
        awen_url="https://chat.example.test",
        runtime_secret="rt",
        write_url="https://write.example.test",
        retry_base_delay_secs=0.0,
    )
    registry = ProviderRegistry(cfg, overrides={"fake": fake})

    delivery1 = {
        "trigger": {"id": "trg_m1", "kind": "mention", "channel_id": "ch_eng", "message_id": "msg_1"},
        "context": {
            "channel_id": "ch_eng",
            "channel_name": "engineering",
            "message": awen.recent_messages[0],
            "author": {"id": "act_alice", "handle": "alice"},
        },
    }
    res1 = await handle_trigger(
        client=awen,  # type: ignore[arg-type]
        providers=registry,
        config=cfg,
        actor={"id": "agt_1", "handle": "scout", "display_name": "Scout", "workspace_id": "ws_1"},
        delivery=delivery1,
        write_client=write_client,
        write_token_provider=tok_provider,
        page_summary_cache=cache,
    )
    assert res1.outcome == "done"
    prompt1 = fake.calls[0].system_prompt
    assert "Team Knowledge Map (Index Pages)" in prompt1
    assert "Engineering Map" in prompt1
    assert "Incident Triage Playbook" in prompt1

    # Verify daily_log_enabled created Agent Notes/scout/Daily · YYYY-MM-DD with top Index + Entry!
    daily_pages = [p for p in mock_write.pages.values() if p["folder"] == agent_notes_folder("scout")]
    assert len(daily_pages) == 1
    daily_md = "\n\n".join(b["markdown"] for b in daily_pages[0]["blocks"])
    assert "## Index" in daily_md
    assert "Handled mention in #engineering" in daily_md

    # Bump revision + summary on doc_idx_1 -> next turn refreshes cached summary!
    mock_write.pages["doc_idx_1"]["revision"] = 2
    mock_write.pages["doc_idx_1"]["summary"] = "Updated v2 map including billing runbooks."
    delivery2 = {
        "trigger": {"id": "trg_m2", "kind": "mention", "channel_id": "ch_eng", "message_id": "msg_1"},
        "context": delivery1["context"],
    }
    res2 = await handle_trigger(
        client=awen,  # type: ignore[arg-type]
        providers=registry,
        config=cfg,
        actor={"id": "agt_1", "handle": "scout", "display_name": "Scout", "workspace_id": "ws_1"},
        delivery=delivery2,
        write_client=write_client,
        write_token_provider=tok_provider,
        page_summary_cache=cache,
    )
    await http_client.aclose()

    assert res2.outcome == "done"
    prompt2 = fake.calls[1].system_prompt
    assert "Updated v2 map including billing runbooks." in prompt2

    # Second turn appended a second checkpoint bullet to the SAME Daily Log page!
    daily_pages_after = [p for p in mock_write.pages.values() if p["folder"] == agent_notes_folder("scout")]
    assert len(daily_pages_after) == 1
    daily_md_after = "\n\n".join(b["markdown"] for b in daily_pages_after[0]["blocks"])
    assert daily_md_after.count("<!-- trg:trg_m1 -->") == 1
    assert daily_md_after.count("<!-- trg:trg_m2 -->") == 1


@pytest.mark.asyncio
async def test_daily_log_idempotency_and_stale_revision_retry() -> None:
    mock_write = MockWriteServer()
    http_client = httpx.AsyncClient(base_url="https://write.example.test", transport=mock_write.transport())
    write_client = WriteClient("https://write.example.test", http_client=http_client)
    awen = FakeAwenClient(profile={"enabled": True})
    tok_provider = WriteTokenProvider(awen)

    # First append creates the page.
    r1 = await append_daily_log_entry(
        write_client=write_client,
        token_provider=tok_provider,
        agent_id="agt_1",
        trigger_id="trg_1",
        folder="Channel Notes/engineering",
        summary_bullet="Shipped v0.5.0 desktop Syncs",
        detail_markdown="- Native LiveKit bridge merged",
        sources=[{"kind": "awen-message", "label": "#engineering — @alice"}],
        now_unix=1_797_680_000,
        entry_key="nightly:2026-12-19:ch_eng",
    )
    assert r1["status"] == "created"
    doc_id = r1["document_id"]

    # Re-running with the same entry_key is idempotent (unchanged, no duplicate edit!).
    r2 = await append_daily_log_entry(
        write_client=write_client,
        token_provider=tok_provider,
        agent_id="agt_1",
        trigger_id="trg_1",
        folder="Channel Notes/engineering",
        summary_bullet="Shipped v0.5.0 desktop Syncs",
        detail_markdown="- Native LiveKit bridge merged",
        sources=[{"kind": "awen-message", "label": "#engineering — @alice"}],
        now_unix=1_797_680_000,
        entry_key="nightly:2026-12-19:ch_eng",
    )
    assert r2["status"] == "unchanged"

    # Simulate 409 stale_revision once on a new entry -> merges and succeeds!
    mock_write.fail_stale_once_docs.add(doc_id)
    r3 = await append_daily_log_entry(
        write_client=write_client,
        token_provider=tok_provider,
        agent_id="agt_1",
        trigger_id="trg_2",
        folder="Channel Notes/engineering",
        summary_bullet="Billing cut-over scheduled",
        detail_markdown="- Move at 10:00 UTC",
        sources=[{"kind": "awen-message", "label": "#engineering — @bob"}],
        now_unix=1_797_683_600,
        entry_key="nightly:2026-12-19:ch_eng:2",
    )
    await http_client.aclose()
    assert r3["status"] == "updated"
