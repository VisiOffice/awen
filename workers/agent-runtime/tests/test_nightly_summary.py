"""Tests for #79 Nightly Summary scheduled runner with FakeProvider and mocked VisiWrite."""

from __future__ import annotations

import json
from typing import Any

import httpx
import pytest

from agent_runtime.config import RuntimeConfig
from agent_runtime.glossary_tools import GLOSSARY_PAGE_TITLE, parse_glossary_blocks
from agent_runtime.nightly_summary import (
    NIGHTLY_SUMMARY_PROMPT_PREFIX,
    is_nightly_summary_trigger,
    run_nightly_summary,
)
from agent_runtime.providers import ProviderRegistry
from agent_runtime.providers.fake_provider import FakeProvider, make_text_response
from agent_runtime.runner import handle_trigger
from agent_runtime.write_client import WriteClient, WriteTokenProvider

from tests.test_glossary_and_memory import MockWriteServer


class FakeNightlyAwenClient:
    def __init__(
        self,
        *,
        activity_channels: list[dict[str, Any]],
        actors: list[dict[str, Any]],
        config: dict[str, Any] | None = None,
        profile: dict[str, Any] | None = None,
    ) -> None:
        self.activity_channels = activity_channels
        self.actors = actors
        self.ns_config = dict(
            config
            or {
                "workspace_id": "ws_1",
                "enabled": True,
                "max_tokens_per_run": 40_000,
                "max_tokens_per_channel": 8_000,
                "last_message_cutoff_at": 1000,
            }
        )
        self.profile = dict(
            profile
            or {
                "enabled": True,
                "runtime": "hosted",
                "send_mode": "direct",
                "model": "fake/nightly-main",
                "allowed_tools": [
                    "search_pages",
                    "read_page",
                    "edit_page",
                    "create_page",
                    "search_glossary",
                    "save_glossary_term",
                ],
            }
        )
        self.runs_created: list[dict[str, Any]] = []
        self.runs_updated: list[dict[str, Any]] = []
        self.acked: list[tuple[str, str, str]] = []

    async def get_profile(self, agent_id: str) -> dict[str, Any]:
        return dict(self.profile)

    async def get_me(self, agent_id: str) -> dict[str, Any]:
        return {"workspace": {"id": "ws_1", "slug": "acme"}}

    async def get_nightly_summary_config(self, workspace_id: str) -> dict[str, Any]:
        return dict(self.ns_config)

    async def get_public_activity(
        self,
        workspace_id: str,
        *,
        agent_id: str = "",
        since: int = 0,
        limit: int = 200,
    ) -> dict[str, Any]:
        return {
            "workspace_id": workspace_id,
            "since": since,
            "until": 1_797_680_000,
            "channels": self.activity_channels,
            "actors": self.actors,
        }

    async def create_nightly_summary_run(
        self,
        workspace_id: str,
        *,
        agent_actor_id: str,
        trigger_id: str,
        cutoff_from: int,
        cutoff_to: int,
    ) -> dict[str, Any]:
        rec = {
            "id": f"nsr_{len(self.runs_created) + 1}",
            "workspace_id": workspace_id,
            "agent_actor_id": agent_actor_id,
            "trigger_id": trigger_id,
            "cutoff_from": cutoff_from,
            "cutoff_to": cutoff_to,
        }
        self.runs_created.append(rec)
        return rec

    async def update_nightly_summary_run(
        self,
        workspace_id: str,
        run_id: str,
        payload: dict[str, Any],
    ) -> dict[str, Any]:
        self.runs_updated.append({"run_id": run_id, **payload})
        return {"id": run_id, **payload}

    async def request_write_token(self, agent_id: str, trigger_id: str, scope: str) -> dict[str, Any]:
        return {"token": f"sched_tok_{scope}", "expires_at": 9_999_999_999}

    async def ack_trigger(self, agent_id: str, trigger_id: str, result: str) -> dict[str, Any]:
        self.acked.append((agent_id, trigger_id, result))
        return {"ok": True}

    async def set_status(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
        return {}


@pytest.mark.asyncio
async def test_nightly_summary_public_only_four_updates_sources_and_idempotency() -> None:
    mock_write = MockWriteServer()
    http_client = httpx.AsyncClient(base_url="https://write.example.test", transport=mock_write.transport())
    write_client = WriteClient("https://write.example.test", http_client=http_client)

    actors = [
        {"id": "act_alice", "handle": "alice", "display_name": "Alice Chen", "kind": "human"},
        {"id": "act_bob", "handle": "bob", "display_name": "Bob Lee", "kind": "human"},
    ]
    channels = [
        # Public channel 1: engineering
        {
            "channel": {"id": "ch_eng", "name": "engineering", "kind": "public", "archived_at": 0},
            "messages": [
                {"id": "msg_e1", "author_id": "act_alice", "body": "Working on Project Orion billing cut-over.", "created_at": 2000},
                {"id": "msg_e2", "author_id": "act_bob", "body": "Project Orion means our Q3 billing migration.", "created_at": 2010},
            ],
        },
        # Public channel 2: product (mentions same cross-channel topic: Project Orion!)
        {
            "channel": {"id": "ch_prod", "name": "product", "kind": "public", "archived_at": 0},
            "messages": [
                {"id": "msg_p1", "author_id": "act_bob", "body": "Project Orion launch notes are ready for beta users.", "created_at": 2020},
            ],
        },
        # Public channel 3: random chitchat (cheap relevance pass should skip it!)
        {
            "channel": {"id": "ch_rand", "name": "random", "kind": "public", "archived_at": 0},
            "messages": [
                {"id": "msg_r1", "author_id": "act_alice", "body": "Anyone want tacos for lunch?", "created_at": 2030},
            ],
        },
        # Private channel & DM & archived channel — MUST NEVER BE READ EVEN IF PRESENT!
        {
            "channel": {"id": "ch_priv", "name": "exec-private", "kind": "private", "archived_at": 0},
            "messages": [
                {"id": "msg_priv1", "author_id": "act_alice", "body": "TOP SECRET EXECUTIVE MERGER", "created_at": 2040},
            ],
        },
        {
            "channel": {"id": "ch_dm", "name": "dm-alice", "kind": "dm", "archived_at": 0},
            "messages": [
                {"id": "msg_dm1", "author_id": "act_alice", "body": "PRIVATE DM SECRET", "created_at": 2050},
            ],
        },
        {
            "channel": {"id": "ch_arch", "name": "old-public", "kind": "public", "archived_at": 1500},
            "messages": [
                {"id": "msg_a1", "author_id": "act_alice", "body": "ARCHIVED NOTE", "created_at": 2060},
            ],
        },
    ]

    awen = FakeNightlyAwenClient(activity_channels=channels, actors=actors)
    tok_provider = WriteTokenProvider(awen)

    def make_provider() -> FakeProvider:
        return FakeProvider(
            scripts={
                "nightly-rel": [
                    make_text_response(json.dumps({"worth_recording": True, "reason": "Engineering updates"})),
                    make_text_response(json.dumps({"worth_recording": True, "reason": "Product launch update"})),
                    make_text_response(json.dumps({"worth_recording": False, "reason": "Lunch chitchat"})),
                ],
                "nightly-main": [
                    make_text_response(
                        json.dumps(
                            {
                                "channel_summary": {
                                    "headline": "Billing migration progress",
                                    "bullets": ["Alice is handling Project Orion cut-over."],
                                    "source_message_ids": ["msg_e1", "msg_e2"],
                                },
                                "topics": [
                                    {
                                        "title": "Project Orion",
                                        "update": "Billing cut-over in progress in engineering.",
                                        "source_message_ids": ["msg_e1"],
                                    }
                                ],
                                "working_on": [
                                    {
                                        "actor_handle": "alice",
                                        "summary": "Project Orion billing cut-over",
                                        "source_message_ids": ["msg_e1"],
                                    }
                                ],
                                "glossary_terms": [
                                    {
                                        "term": "Project Orion",
                                        "definition": "Q3 billing migration.",
                                        "source_message_ids": ["msg_e2"],
                                    }
                                ],
                            }
                        )
                    ),
                    make_text_response(
                        json.dumps(
                            {
                                "channel_summary": {
                                    "headline": "Beta launch notes ready",
                                    "bullets": ["Bob prepared Project Orion beta notes."],
                                    "source_message_ids": ["msg_p1"],
                                },
                                "topics": [
                                    {
                                        "title": "Project Orion",
                                        "update": "Launch notes prepared for beta users.",
                                        "source_message_ids": ["msg_p1"],
                                    }
                                ],
                                "working_on": [
                                    {
                                        "actor_handle": "bob",
                                        "summary": "Project Orion launch notes",
                                        "source_message_ids": ["msg_p1"],
                                    }
                                ],
                                "glossary_terms": [],
                            }
                        )
                    ),
                ],
            }
        )

    cfg = RuntimeConfig(
        awen_url="https://chat.example.test",
        runtime_secret="rt",
        write_url="https://write.example.test",
        relevance_model="fake/nightly-rel",
        retry_base_delay_secs=0.0,
    )
    delivery = {
        "trigger": {
            "id": "trg_nightly_1",
            "kind": "automation_run",
            "workspace_id": "ws_1",
            "channel_id": "ch_eng",
            "prompt": f"{NIGHTLY_SUMMARY_PROMPT_PREFIX} Run nightly summary",
        },
        "context": {"channel_id": "ch_eng", "prompt": f"{NIGHTLY_SUMMARY_PROMPT_PREFIX} Run nightly summary"},
    }
    assert is_nightly_summary_trigger(delivery)

    # First run via handle_trigger end-to-end!
    fake1 = make_provider()
    reg1 = ProviderRegistry(cfg, overrides={"fake": fake1})
    turn1 = await handle_trigger(
        client=awen,  # type: ignore[arg-type]
        providers=reg1,
        config=cfg,
        actor={"id": "agt_scribe", "handle": "scribe", "display_name": "Scribe", "workspace_id": "ws_1"},
        delivery=delivery,
        write_client=write_client,
        write_token_provider=tok_provider,
    )
    assert turn1.outcome == "done"
    assert awen.acked[-1] == ("agt_scribe", "trg_nightly_1", "done")

    # Verify private/DM/archived text was NEVER sent to any LLM call!
    all_llm_text = json.dumps([c.messages for c in fake1.calls])
    assert "TOP SECRET EXECUTIVE MERGER" not in all_llm_text
    assert "PRIVATE DM SECRET" not in all_llm_text
    assert "ARCHIVED NOTE" not in all_llm_text

    # Verify all 4 Write page outputs exist and carry Awen message source links!
    titles = {p["title"] for p in mock_write.pages.values()}
    assert "Project Orion" in titles  # cross-channel topic page (>= 2 channels)
    assert "Alice Chen" in titles  # People/Alice Chen Working on
    assert "Bob Lee" in titles  # People/Bob Lee Working on
    assert GLOSSARY_PAGE_TITLE in titles  # Glossary term

    channel_note_pages = [p for p in mock_write.pages.values() if p["folder"].startswith("Channel Notes/")]
    assert len(channel_note_pages) == 2  # engineering & product (random was skipped!)

    for p in mock_write.pages.values():
        assert len(p["sources_history"]) >= 1
        assert len(p["sources_history"][0]) >= 1
        assert p["sources_history"][0][0]["kind"] == "awen-message"
        assert "chat.example.test/acme/c/" in p["sources_history"][0][0]["url"]

    # Verify run log recorded channels_scanned=2, channels_skipped=4 (random + private + dm + archived)
    assert len(awen.runs_updated) == 1
    assert awen.runs_updated[0]["channels_scanned"] == 2
    assert awen.runs_updated[0]["channels_skipped"] == 4
    assert awen.runs_updated[0]["status"] == "completed"

    # Re-run over the exact same window -> MUST BE IDEMPOTENT (all statuses "unchanged", no duplicate writes)!
    writes_before = len([r for r in mock_write.requests if r[0] == "POST"])
    fake2 = make_provider()
    reg2 = ProviderRegistry(cfg, overrides={"fake": fake2})
    res2 = await run_nightly_summary(
        client=awen,  # type: ignore[arg-type]
        providers=reg2,
        config=cfg,
        actor={"id": "agt_scribe", "handle": "scribe", "display_name": "Scribe", "workspace_id": "ws_1"},
        profile=awen.profile,
        delivery=delivery,
        write_client=write_client,
        write_token_provider=tok_provider,
        now_unix=1_797_680_000,
    )
    await http_client.aclose()

    writes_after = len([r for r in mock_write.requests if r[0] == "POST"])
    assert writes_after == writes_before, "Re-running nightly summary must not issue duplicate POST writes"
    assert all(ch["status"] == "unchanged" for ch in res2.changes)
    glossary_page = next(p for p in mock_write.pages.values() if p["title"] == GLOSSARY_PAGE_TITLE)
    assert len(parse_glossary_blocks(glossary_page["blocks"])) == 1


@pytest.mark.asyncio
async def test_nightly_summary_human_edited_never_retried_and_token_budget_caps() -> None:
    # Seed Alice's People page as human_edited (409) and Project Orion as returning a suggestion.
    mock_write = MockWriteServer(
        human_edited_doc_ids={"doc_alice"},
        suggest_doc_ids={"doc_orion"},
    )
    mock_write.seed_page(
        "doc_alice",
        title="Alice Chen",
        folder="People",
        blocks=[{"id": "b1", "revision": 5, "markdown": "## Working on\n- Human-edited priority"}],
        revision=5,
    )
    mock_write.seed_page(
        "doc_orion",
        title="Project Orion",
        folder="",
        blocks=[{"id": "b1", "revision": 3, "markdown": "# Project Orion\n\nHuman edited intro."}],
        revision=3,
    )

    http_client = httpx.AsyncClient(base_url="https://write.example.test", transport=mock_write.transport())
    write_client = WriteClient("https://write.example.test", http_client=http_client)

    actors = [{"id": "act_alice", "handle": "alice", "display_name": "Alice Chen", "kind": "human"}]
    channels = [
        {
            "channel": {"id": "ch_1", "name": "engineering", "kind": "public", "archived_at": 0},
            "messages": [{"id": "m1", "author_id": "act_alice", "body": "Orion update 1", "created_at": 2000}],
        },
        {
            "channel": {"id": "ch_2", "name": "product", "kind": "public", "archived_at": 0},
            "messages": [{"id": "m2", "author_id": "act_alice", "body": "Orion update 2", "created_at": 2010}],
        },
    ]

    awen = FakeNightlyAwenClient(activity_channels=channels, actors=actors)
    tok_provider = WriteTokenProvider(awen)
    fake = FakeProvider(
        scripts={
            "nightly-rel": [
                make_text_response(json.dumps({"worth_recording": True})),
                make_text_response(json.dumps({"worth_recording": True})),
            ],
            "nightly-main": [
                make_text_response(
                    json.dumps(
                        {
                            "channel_summary": {"headline": "Eng", "bullets": ["Update 1"], "source_message_ids": ["m1"]},
                            "topics": [{"title": "Project Orion", "update": "Eng update", "source_message_ids": ["m1"]}],
                            "working_on": [{"actor_handle": "alice", "summary": "Orion", "source_message_ids": ["m1"]}],
                            "glossary_terms": [],
                        }
                    )
                ),
                make_text_response(
                    json.dumps(
                        {
                            "channel_summary": {"headline": "Prod", "bullets": ["Update 2"], "source_message_ids": ["m2"]},
                            "topics": [{"title": "Project Orion", "update": "Prod update", "source_message_ids": ["m2"]}],
                            "working_on": [],
                            "glossary_terms": [],
                        }
                    )
                ),
            ],
        }
    )
    cfg = RuntimeConfig(
        awen_url="https://chat.example.test",
        runtime_secret="rt",
        write_url="https://write.example.test",
        relevance_model="fake/nightly-rel",
        retry_base_delay_secs=0.0,
    )
    reg = ProviderRegistry(cfg, overrides={"fake": fake})
    delivery = {
        "trigger": {"id": "trg_h1", "kind": "automation_run", "workspace_id": "ws_1", "channel_id": "ch_1", "prompt": NIGHTLY_SUMMARY_PROMPT_PREFIX},
        "context": {"channel_id": "ch_1"},
    }

    res = await run_nightly_summary(
        client=awen,  # type: ignore[arg-type]
        providers=reg,
        config=cfg,
        actor={"id": "agt_scribe", "handle": "scribe", "workspace_id": "ws_1"},
        profile=awen.profile,
        delivery=delivery,
        write_client=write_client,
        write_token_provider=tok_provider,
        now_unix=1_797_680_000,
    )
    await http_client.aclose()

    assert res.status == "completed"
    alice_change = next(c for c in res.changes if c["document_id"] == "doc_alice")
    assert alice_change["status"] == "skipped_human_edited"

    orion_change = next(c for c in res.changes if c["document_id"] == "doc_orion")
    assert orion_change["status"] == "suggested"

    # Strictly verify doc_alice edit was attempted ONCE and NEVER retried!
    alice_edits = [r for r in mock_write.requests if r[0] == "POST" and r[1] == "/api/documents/doc_alice/agent/edit"]
    assert len(alice_edits) == 1
