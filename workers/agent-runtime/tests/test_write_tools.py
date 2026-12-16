"""Tests for VisiWrite agent tools, token caching, 409 merge/human_edited, sources, and policy (#78)."""

from __future__ import annotations

import asyncio
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import logging
import threading
import time
from typing import Any
from urllib.parse import parse_qs, urlparse

import pytest

from agent_runtime.awen_client import AwenClient
from agent_runtime.config import RuntimeConfig
from agent_runtime.providers import FakeProvider, ProviderRegistry, ToolUseBlock
from agent_runtime.providers.fake_provider import make_text_response, make_thinking_tool_use_response
from agent_runtime.runner import EDITORIAL_RULES_PROMPT, build_system_prompt, handle_trigger
from agent_runtime.tools import (
    DEFAULT_ALLOWED_TOOLS,
    build_exposed_tools,
    effective_allowed_tools,
    execute_tool_call,
)
from agent_runtime.write_client import WriteClient, WriteTokenProvider
from agent_runtime.write_tools import build_trigger_sources, merge_edit_operations, normalize_edit_operations

RUNTIME_SECRET = "test_write_runtime_secret_xyz"
PUBLIC_URL = "https://awen.example.com"


class MockWriteServer:
    """In-process real HTTP mock of the VisiWrite Agent API (#107-#111)."""

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.requests: list[dict[str, Any]] = []
        self.documents: dict[str, dict[str, Any]] = {}
        self.idempotency_keys: dict[str, dict[str, Any]] = {}
        self.next_doc_seq = 1
        self.next_tx_seq = 1
        self.force_human_edited_docs: set[str] = set()
        self.fail_edit_once_mutation: dict[str, Any] = {}  # doc_id -> callable(doc) on first stale edit
        self.always_stale_docs: set[str] = set()

        parent = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:
                return

            def _send_json(self, status: int, body: Any) -> None:
                raw = json.dumps(body).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def _read_json(self) -> Any:
                length = int(self.headers.get("Content-Length") or "0")
                raw = self.rfile.read(length) if length > 0 else b""
                return json.loads(raw.decode("utf-8")) if raw else {}

            def _parse_token(self) -> tuple[str, str]:
                auth = self.headers.get("Authorization") or ""
                if not auth.startswith("Bearer "):
                    return "", ""
                tok = auth[len("Bearer ") :].strip()
                # Token format emitted by MockAwenServer: "wtok:<agent>:<trigger>:<scope>:<seq>"
                parts = tok.split(":")
                scope = f"{parts[3]}:{parts[4]}" if len(parts) >= 5 else ""
                return tok, scope

            def do_GET(self) -> None:
                parsed = urlparse(self.path)
                qs = parse_qs(parsed.query)
                tok, scope = self._parse_token()
                with parent.lock:
                    parent.requests.append(
                        {
                            "method": "GET",
                            "path": parsed.path,
                            "query": {k: v[0] for k, v in qs.items()},
                            "token": tok,
                            "scope": scope,
                        }
                    )
                    if not tok or scope != "wiki:read":
                        self._send_json(403, {"code": "not_permitted", "error": "wiki:read scope required"})
                        return

                    if parsed.path == "/api/wiki/search":
                        q = (qs.get("q") or [""])[0].lower()
                        folder_filter = (qs.get("folder") or [""])[0]
                        hits: list[dict[str, Any]] = []
                        for doc in parent.documents.values():
                            if folder_filter and doc.get("folder") != folder_filter:
                                continue
                            haystack = " ".join(
                                [doc["title"], doc.get("summary", "")]
                                + [b["markdown"] for b in doc["blocks"]]
                            ).lower()
                            if q in haystack:
                                hits.append(
                                    {
                                        "id": doc["id"],
                                        "title": doc["title"],
                                        "summary": doc.get("summary", ""),
                                        "folder": doc.get("folder", ""),
                                    }
                                )
                        self._send_json(200, {"results": hits})
                        return

                    parts = [p for p in parsed.path.split("/") if p]
                    if len(parts) == 4 and parts[0] == "api" and parts[1] == "documents" and parts[3] == "blocks":
                        doc = parent.documents.get(parts[2])
                        if not doc:
                            self._send_json(404, {"code": "not_found", "error": "document not found"})
                            return
                        self._send_json(
                            200,
                            {
                                "id": doc["id"],
                                "title": doc["title"],
                                "summary": doc.get("summary", ""),
                                "folder": doc.get("folder", ""),
                                "blocks": [dict(b) for b in doc["blocks"]],
                            },
                        )
                        return

                    if len(parts) == 4 and parts[0] == "api" and parts[1] == "documents" and parts[3] == "history":
                        doc = parent.documents.get(parts[2])
                        if not doc:
                            self._send_json(404, {"code": "not_found", "error": "document not found"})
                            return
                        self._send_json(200, {"transactions": list(doc["history"])})
                        return

                    self._send_json(404, {"error": f"unhandled GET {parsed.path}"})

            def do_POST(self) -> None:
                parsed = urlparse(self.path)
                body = self._read_json()
                tok, scope = self._parse_token()
                with parent.lock:
                    parent.requests.append(
                        {
                            "method": "POST",
                            "path": parsed.path,
                            "token": tok,
                            "scope": scope,
                            "body": body,
                        }
                    )
                    if not tok or scope != "wiki:write":
                        self._send_json(403, {"code": "not_permitted", "error": "wiki:write scope required"})
                        return

                    if parsed.path == "/api/wiki/pages":
                        idem = str(body.get("idempotency_key") or "")
                        if idem and idem in parent.idempotency_keys:
                            self._send_json(200, parent.idempotency_keys[idem])
                            return
                        doc_id = f"doc_{parent.next_doc_seq}"
                        parent.next_doc_seq += 1
                        tx_id = f"tx_{parent.next_tx_seq}"
                        parent.next_tx_seq += 1
                        doc = {
                            "id": doc_id,
                            "title": body["title"],
                            "summary": body.get("summary", ""),
                            "folder": body.get("folder", ""),
                            "blocks": [
                                {"id": "blk_1", "kind": "paragraph", "revision": 1, "markdown": body["markdown"]}
                            ],
                            "history": [
                                {
                                    "id": tx_id,
                                    "author_kind": "agent",
                                    "is_own": True,
                                    "sources": list(body.get("sources") or []),
                                    "summary": "created page",
                                }
                            ],
                        }
                        parent.documents[doc_id] = doc
                        resp = {"id": doc_id, "title": doc["title"], "transaction_id": tx_id, "sources": body.get("sources") or []}
                        if idem:
                            parent.idempotency_keys[idem] = resp
                        self._send_json(201, resp)
                        return

                    parts = [p for p in parsed.path.split("/") if p]
                    if len(parts) == 5 and parts[0] == "api" and parts[1] == "documents" and parts[3] == "agent" and parts[4] == "edit":
                        doc_id = parts[2]
                        doc = parent.documents.get(doc_id)
                        if not doc:
                            self._send_json(404, {"code": "not_found", "error": "document not found"})
                            return

                        if doc_id in parent.force_human_edited_docs:
                            blk0 = doc["blocks"][0]
                            self._send_json(
                                409,
                                {
                                    "code": "human_edited",
                                    "error": "A person edited this block since the revision you read.",
                                    "block": blk0["id"],
                                    "current_revision": blk0["revision"],
                                    "current_text": blk0["markdown"],
                                },
                            )
                            return

                        if doc_id in parent.always_stale_docs:
                            self._send_json(
                                409,
                                {
                                    "code": "stale_revision",
                                    "error": "revision mismatch",
                                    "current_revision": doc["blocks"][0]["revision"],
                                },
                            )
                            return

                        mutator = parent.fail_edit_once_mutation.pop(doc_id, None)
                        if mutator is not None:
                            mutator(doc)
                            self._send_json(
                                409,
                                {
                                    "code": "stale_revision",
                                    "error": "Block revision changed concurrently",
                                    "current_revision": doc["blocks"][0]["revision"],
                                },
                            )
                            return

                        ops = body.get("operations") or []
                        blocks_by_id = {b["id"]: b for b in doc["blocks"]}
                        # Validate all ops before mutating.
                        for op in ops:
                            kind = op.get("op")
                            if kind == "replace":
                                blk = blocks_by_id.get(op.get("block"))
                                if not blk:
                                    self._send_json(404, {"code": "not_found", "error": "block not found"})
                                    return
                                if blk["revision"] != op.get("revision"):
                                    self._send_json(
                                        409,
                                        {
                                            "code": "stale_revision",
                                            "error": "Block revision is stale",
                                            "block": blk["id"],
                                            "current_revision": blk["revision"],
                                        },
                                    )
                                    return
                                cnt = blk["markdown"].count(op["find"])
                                if cnt == 0:
                                    self._send_json(400, {"code": "no_match", "error": "find text not found"})
                                    return
                                if cnt > 1:
                                    self._send_json(400, {"code": "multiple_matches", "error": "find matched multiple times"})
                                    return
                            elif kind == "insert_after":
                                blk = blocks_by_id.get(op.get("block"))
                                if not blk:
                                    self._send_json(404, {"code": "not_found", "error": "block not found"})
                                    return
                                if blk["revision"] != op.get("revision"):
                                    self._send_json(
                                        409,
                                        {
                                            "code": "stale_revision",
                                            "error": "Block revision is stale",
                                            "block": blk["id"],
                                            "current_revision": blk["revision"],
                                        },
                                    )
                                    return

                        # Apply ops atomically.
                        for op in ops:
                            kind = op["op"]
                            if kind == "replace":
                                blk = blocks_by_id[op["block"]]
                                blk["markdown"] = blk["markdown"].replace(op["find"], op["replace"], 1)
                                blk["revision"] += 1
                            elif kind == "insert_after":
                                idx = next(i for i, b in enumerate(doc["blocks"]) if b["id"] == op["block"])
                                new_id = f"blk_{len(doc['blocks']) + 1}"
                                new_blk = {"id": new_id, "kind": "paragraph", "revision": 1, "markdown": op["markdown"]}
                                doc["blocks"].insert(idx + 1, new_blk)
                                blocks_by_id[new_id] = new_blk
                            elif kind == "append":
                                new_id = f"blk_{len(doc['blocks']) + 1}"
                                new_blk = {"id": new_id, "kind": "paragraph", "revision": 1, "markdown": op["markdown"]}
                                doc["blocks"].append(new_blk)
                                blocks_by_id[new_id] = new_blk

                        if body.get("summary"):
                            doc["summary"] = body["summary"]

                        tx_id = f"tx_{parent.next_tx_seq}"
                        parent.next_tx_seq += 1
                        doc["history"].append(
                            {
                                "id": tx_id,
                                "author_kind": "agent",
                                "is_own": True,
                                "sources": list(body.get("sources") or []),
                                "operations": ops,
                            }
                        )
                        self._send_json(
                            200,
                            {
                                "document_id": doc_id,
                                "transaction_id": tx_id,
                                "blocks": [dict(b) for b in doc["blocks"]],
                            },
                        )
                        return

                    if len(parts) == 4 and parts[0] == "api" and parts[1] == "documents" and parts[3] == "undo":
                        doc_id = parts[2]
                        doc = parent.documents.get(doc_id)
                        if not doc:
                            self._send_json(404, {"code": "not_found", "error": "document not found"})
                            return
                        tx_id = str(body.get("transaction_id") or "")
                        tx = next((t for t in doc["history"] if t["id"] == tx_id), None)
                        if not tx:
                            self._send_json(404, {"code": "not_found", "error": "transaction not found"})
                            return
                        if tx.get("author_kind") != "agent" or not tx.get("is_own", False):
                            self._send_json(
                                403,
                                {
                                    "code": "not_permitted",
                                    "error": "Agents may only undo their own transactions.",
                                },
                            )
                            return
                        tx["undone"] = True
                        tx["undo_sources"] = list(body.get("sources") or [])
                        self._send_json(200, {"document_id": doc_id, "undone_transaction_id": tx_id, "ok": True})
                        return

                    self._send_json(404, {"error": f"unhandled POST {parsed.path}"})

        self._httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.base_url = f"http://127.0.0.1:{self._httpd.server_port}"
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)

    def start(self) -> MockWriteServer:
        self._thread.start()
        return self

    def stop(self) -> None:
        self._httpd.shutdown()
        self._httpd.server_close()

    def seed_page(
        self,
        doc_id: str,
        *,
        title: str,
        summary: str,
        folder: str = "engineering",
        blocks: list[dict[str, Any]],
        history: list[dict[str, Any]] | None = None,
    ) -> None:
        with self.lock:
            self.documents[doc_id] = {
                "id": doc_id,
                "title": title,
                "summary": summary,
                "folder": folder,
                "blocks": [dict(b) for b in blocks],
                "history": list(history or []),
            }


class MockAwenTokenServer:
    """In-process real HTTP mock of Awen runtime endpoints including POST /v1/runtime/write-token (#81)."""

    def __init__(self, profile: dict[str, Any], *, token_ttl_secs: int = 300) -> None:
        self.lock = threading.Lock()
        self.profile = dict(profile)
        self.token_ttl_secs = token_ttl_secs
        self.token_requests: list[dict[str, Any]] = []
        self.posted_messages: list[dict[str, Any]] = []
        self.acked: list[tuple[str, str]] = []
        self.next_token_seq = 1
        self.actors = [
            {"id": "act_alice", "kind": "human", "handle": "alice", "display_name": "Alice"},
            {"id": "agt_wiki", "kind": "agent", "handle": "wiki", "display_name": "Wiki Bot"},
        ]

        parent = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:
                return

            def _send_json(self, status: int, body: Any) -> None:
                raw = json.dumps(body).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def _read_json(self) -> Any:
                length = int(self.headers.get("Content-Length") or "0")
                raw = self.rfile.read(length) if length > 0 else b""
                return json.loads(raw.decode("utf-8")) if raw else {}

            def _check_auth(self) -> str | None:
                if self.headers.get("Authorization") != f"Bearer {RUNTIME_SECRET}":
                    self._send_json(401, {"error": "bad runtime secret"})
                    return None
                return self.headers.get("X-Awen-Act-As") or ""

            def do_GET(self) -> None:
                parsed = urlparse(self.path)
                act_as = self._check_auth()
                if act_as is None:
                    return
                if parsed.path == "/v1/agents/me/profile":
                    self._send_json(200, parent.profile)
                    return
                if parsed.path == "/v1/me":
                    self._send_json(200, {"actor": {"id": act_as}, "workspace": {"id": "ws_1", "slug": "acme"}})
                    return
                if parsed.path.endswith("/messages"):
                    self._send_json(200, {"messages": [], "has_more": False})
                    return
                if parsed.path.endswith("/actors"):
                    self._send_json(200, {"actors": parent.actors})
                    return
                self._send_json(404, {"error": f"unhandled GET {parsed.path}"})

            def do_POST(self) -> None:
                parsed = urlparse(self.path)
                act_as = self._check_auth()
                if act_as is None:
                    return
                body = self._read_json()
                with parent.lock:
                    if parsed.path == "/v1/runtime/write-token":
                        trigger_id = str(body.get("trigger_id") or "")
                        scope = str(body.get("scope") or "")
                        seq = parent.next_token_seq
                        parent.next_token_seq += 1
                        tok = f"wtok:{act_as}:{trigger_id}:{scope}:{seq}"
                        exp = int(time.time()) + parent.token_ttl_secs
                        parent.token_requests.append(
                            {
                                "act_as": act_as,
                                "trigger_id": trigger_id,
                                "scope": scope,
                                "token": tok,
                                "expires_at": exp,
                            }
                        )
                        self._send_json(200, {"token": tok, "expires_at": exp})
                        return
                    if parsed.path == "/v1/agents/me/status":
                        self._send_json(200, {"ok": True})
                        return
                    if parsed.path.endswith("/messages"):
                        msg = {"id": f"msg_reply_{len(parent.posted_messages) + 1}", "body": body.get("body", "")}
                        parent.posted_messages.append(msg)
                        self._send_json(201, msg)
                        return
                    if parsed.path.endswith("/ack"):
                        parts = [p for p in parsed.path.split("/") if p]
                        parent.acked.append((parts[3], str(body.get("result") or "")))
                        self._send_json(200, {"ok": True})
                        return
                    self._send_json(404, {"error": f"unhandled POST {parsed.path}"})

        self._httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.base_url = f"http://127.0.0.1:{self._httpd.server_port}"
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)

    def start(self) -> MockAwenTokenServer:
        self._thread.start()
        return self

    def stop(self) -> None:
        self._httpd.shutdown()
        self._httpd.server_close()


def _sample_delivery(
    *,
    trigger_id: str = "trg_100",
    channel_id: str = "ch_eng",
    channel_name: str = "engineering",
    message_id: str = "msg_42",
    body: str = "@wiki please update the deploy doc",
) -> dict[str, Any]:
    return {
        "trigger": {
            "id": trigger_id,
            "kind": "mention",
            "workspace_id": "ws_1",
            "agent_actor_id": "agt_wiki",
            "channel_id": channel_id,
            "thread_root_id": message_id,
            "message_id": message_id,
        },
        "context": {
            "channel_id": channel_id,
            "channel_name": channel_name,
            "channel_kind": "public",
            "thread_root_id": message_id,
            "message": {
                "id": message_id,
                "channel_id": channel_id,
                "author_id": "act_alice",
                "body": body,
            },
            "author": {"id": "act_alice", "handle": "alice", "display_name": "Alice"},
        },
    }


@pytest.fixture()
def mock_write() -> MockWriteServer:
    srv = MockWriteServer().start()
    try:
        yield srv
    finally:
        srv.stop()


# --- Unit tests: config, allowed_tools, prompt stability, sources, merge, token caching ---


def test_config_loads_write_and_public_urls(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("AWEN_URL", "http://127.0.0.1:8080/")
    monkeypatch.setenv("AWEN_WRITE_URL", "https://write.example.com/")
    monkeypatch.setenv("AWEN_PUBLIC_URL", "https://chat.example.com/")
    cfg = RuntimeConfig.from_env()
    assert cfg.awen_url == "http://127.0.0.1:8080"
    assert cfg.write_url == "https://write.example.com"
    assert cfg.public_url == "https://chat.example.com"
    assert cfg.effective_public_url == "https://chat.example.com"

    monkeypatch.delenv("AWEN_PUBLIC_URL", raising=False)
    cfg2 = RuntimeConfig.from_env()
    assert cfg2.public_url == ""
    assert cfg2.effective_public_url == "http://127.0.0.1:8080"


def test_allowed_tools_defaults_and_write_opt_in() -> None:
    assert "search_pages" in DEFAULT_ALLOWED_TOOLS
    assert "read_page" in DEFAULT_ALLOWED_TOOLS
    for opt_in in ("edit_page", "create_page", "undo_page_change", "page_history"):
        assert opt_in not in DEFAULT_ALLOWED_TOOLS

    # When VisiWrite is enabled, default exposed tools include read-only wiki tools only.
    default_exposed = {s.name for s in build_exposed_tools({"allowed_tools": None}, write_enabled=True)}
    assert {"search_pages", "read_page"}.issubset(default_exposed)
    assert {"edit_page", "create_page", "undo_page_change", "page_history"}.isdisjoint(default_exposed)

    # When VisiWrite is disabled (default), NO VisiWrite tools are exposed even if opted in.
    disabled_exposed = {
        s.name
        for s in build_exposed_tools(
            {"allowed_tools": ["read_messages", "search_pages", "read_page", "edit_page"]},
            write_enabled=False,
        )
    }
    assert disabled_exposed == {"read_messages"}

    # Proactive suggest mode withholds mutating VisiWrite tools even when opted in.
    suggest_allowed = effective_allowed_tools(
        {"allowed_tools": ["search_pages", "read_page", "edit_page", "create_page", "undo_page_change"]},
        proactive_mode="suggest",
    )
    assert "search_pages" in suggest_allowed
    assert "read_page" in suggest_allowed
    assert "edit_page" not in suggest_allowed
    assert "create_page" not in suggest_allowed
    assert "undo_page_change" not in suggest_allowed


def test_editorial_rules_in_byte_stable_system_prompt() -> None:
    actor = {"id": "agt_wiki", "handle": "wiki", "display_name": "Wiki"}
    profile = {"instructions": "Keep engineering docs crisp.", "send_mode": "direct"}
    p1 = build_system_prompt(actor, profile, write_enabled=True)
    p2 = build_system_prompt(actor, profile, write_enabled=True)
    assert p1 == p2
    assert EDITORIAL_RULES_PROMPT in p1
    for rule in (
        "make small edits, and read before writing",
        "keep sources",
        "separate decisions from proposals; never turn one person's opinion into policy",
        "never move private content into a wider audience",
        "say what's unresolved",
        "read back after saving",
    ):
        assert rule in p1

    # Without VisiWrite enabled, editorial rules are omitted.
    p_no_write = build_system_prompt(actor, profile, write_enabled=False)
    assert EDITORIAL_RULES_PROMPT not in p_no_write
    assert "read back after saving" not in p_no_write


def test_build_trigger_sources_single_and_multi_message() -> None:
    single = _sample_delivery(channel_id="ch_eng", channel_name="engineering", message_id="msg_42")
    sources = build_trigger_sources(single, PUBLIC_URL, workspace_slug="acme")
    assert sources == [
        {
            "kind": "awen-message",
            "url": "https://awen.example.com/acme/c/engineering?msg=msg_42",
            "label": "#engineering — @alice",
        }
    ]

    # Multi-message channel_activity trigger produces deduplicated sources for each message.
    multi = {
        "trigger": {
            "id": "trg_multi",
            "kind": "channel_activity",
            "channel_id": "ch_ops",
            "message_ids": ["msg_1", "msg_2"],
        },
        "context": {
            "channel_id": "ch_ops",
            "channel_name": "ops",
            "messages": [
                {"id": "msg_1", "channel_id": "ch_ops", "author_id": "act_alice", "body": "First"},
                {"id": "msg_2", "channel_id": "ch_ops", "author_id": "act_bob", "body": "Second"},
            ],
        },
    }
    actors = {
        "act_alice": {"id": "act_alice", "handle": "alice"},
        "act_bob": {"id": "act_bob", "handle": "bob"},
    }
    multi_sources = build_trigger_sources(multi, PUBLIC_URL + "/", workspace_slug="acme", actors_by_id=actors)
    assert multi_sources == [
        {
            "kind": "awen-message",
            "url": "https://awen.example.com/acme/c/ops?msg=msg_1",
            "label": "#ops — @alice",
        },
        {
            "kind": "awen-message",
            "url": "https://awen.example.com/acme/c/ops?msg=msg_2",
            "label": "#ops — @bob",
        },
    ]


def test_merge_edit_operations_safe_vs_conflict() -> None:
    ops = [
        {"op": "replace", "block": "b1", "revision": 1, "find": "port 5432", "replace": "port 5439"},
        {"op": "insert_after", "block": "b2", "revision": 1, "markdown": "- Note: restarted"},
        {"op": "append", "markdown": "## Follow-up"},
    ]
    # Concurrent edit added a prefix to b1 without touching "port 5432" -> safe merge!
    latest_ok = [
        {"id": "b1", "revision": 3, "markdown": "[Updated] Postgres runs on port 5432."},
        {"id": "b2", "revision": 2, "markdown": "Steps:"},
    ]
    merged, err = merge_edit_operations(ops, latest_ok)
    assert err == ""
    assert merged == [
        {"op": "replace", "block": "b1", "revision": 3, "find": "port 5432", "replace": "port 5439"},
        {"op": "insert_after", "block": "b2", "revision": 2, "markdown": "- Note: restarted"},
        {"op": "append", "markdown": "## Follow-up"},
    ]

    # Concurrent edit already changed "port 5432" -> MUST refuse merge (no blind overwrite).
    latest_changed = [
        {"id": "b1", "revision": 4, "markdown": "Postgres runs on port 6432."},
        {"id": "b2", "revision": 2, "markdown": "Steps:"},
    ]
    merged_none, err_changed = merge_edit_operations(ops, latest_changed)
    assert merged_none is None
    assert "no longer matches" in err_changed

    # replace / insert_after without revision are rejected before calling VisiWrite.
    bad_ops, bad_err = normalize_edit_operations(
        [{"op": "replace", "block": "b1", "find": "a", "replace": "b"}]
    )
    assert bad_ops is None
    assert "revision" in bad_err


@pytest.mark.asyncio
async def test_token_provider_caches_per_trigger_and_scope_refreshes_near_expiry_and_never_logs(
    caplog: pytest.LogCaptureFixture,
) -> None:
    now = 1_700_000_000.0
    calls: list[tuple[str, str, str]] = []

    class StubAwen:
        async def request_write_token(self, agent_id: str, trigger_id: str, scope: str) -> dict[str, Any]:
            calls.append((agent_id, trigger_id, scope))
            idx = len(calls)
            secret_tok = f"SUPER_SECRET_WRITE_JWT_{scope}_{idx}"
            if idx == 1:
                # Numeric Unix timestamp
                return {"token": secret_tok, "expires_at": int(now + 120)}
            # ISO-8601 timestamp format also supported
            iso_exp = datetime.fromtimestamp(now + 120, tz=timezone.utc).isoformat().replace("+00:00", "Z")
            return {"token": secret_tok, "expires_at": iso_exp}

    provider = WriteTokenProvider(StubAwen(), refresh_margin_secs=15.0, clock=lambda: now)

    with caplog.at_level(logging.DEBUG, logger="awen.agent_runtime"):
        # First read call fetches wiki:read; second hits cache.
        t1 = await provider.get_token("agt_1", "trg_1", "wiki:read")
        t2 = await provider.get_token("agt_1", "trg_1", "wiki:read")
        assert t1 == t2
        assert len(calls) == 1

        # Concurrent calls for wiki:write coalesce into a single request.
        w1, w2 = await asyncio.gather(
            provider.get_token("agt_1", "trg_1", "wiki:write"),
            provider.get_token("agt_1", "trg_1", "wiki:write"),
        )
        assert w1 == w2
        assert w1 != t1
        assert len(calls) == 2

        # Different trigger requests its own token (no cross-trigger leakage).
        t_other = await provider.get_token("agt_1", "trg_2", "wiki:read")
        assert t_other != t1
        assert len(calls) == 3

        # Advance clock inside the 15s refresh margin -> refreshes token.
        now += 106.0
        t3 = await provider.get_token("agt_1", "trg_1", "wiki:read")
        assert t3 != t1
        assert len(calls) == 4

    # Verify cached entry repr masks the token and NO log record contains any token string.
    for entry in provider._cache.values():
        assert "SUPER_SECRET_WRITE_JWT" not in repr(entry)
    for rec in caplog.records:
        assert "SUPER_SECRET_WRITE_JWT" not in rec.getMessage()


# --- Full tool-loop integration tests with FakeProvider + MockWriteServer + MockAwenTokenServer ---


@pytest.mark.asyncio
async def test_search_read_edit_happy_path_scopes_caching_and_sources(mock_write: MockWriteServer) -> None:
    mock_write.seed_page(
        "doc_deploy",
        title="Deployment Runbook",
        summary="How to deploy Awen to production.",
        folder="engineering",
        blocks=[
            {"id": "b1", "kind": "heading", "revision": 1, "markdown": "# Deployment Runbook"},
            {"id": "b2", "kind": "paragraph", "revision": 2, "markdown": "Postgres runs on port 5432."},
        ],
    )
    awen_srv = MockAwenTokenServer(
        profile={
            "enabled": True,
            "runtime": "hosted",
            "send_mode": "direct",
            "model": "fake/wiki-happy",
            "allowed_tools": ["search_pages", "read_page", "edit_page"],
        }
    ).start()
    try:
        fake = FakeProvider(
            scripts={
                "wiki-happy": [
                    make_thinking_tool_use_response(
                        [ToolUseBlock(id="tu_s", name="search_pages", input={"query": "deploy"})]
                    ),
                    make_thinking_tool_use_response(
                        [ToolUseBlock(id="tu_r", name="read_page", input={"document_id": "doc_deploy"})]
                    ),
                    make_thinking_tool_use_response(
                        [
                            ToolUseBlock(
                                id="tu_e",
                                name="edit_page",
                                input={
                                    "document_id": "doc_deploy",
                                    "operations": [
                                        {
                                            "op": "replace",
                                            "block": "b2",
                                            "revision": 2,
                                            "find": "port 5432",
                                            "replace": "port 5439",
                                        },
                                        {
                                            "op": "insert_after",
                                            "block": "b2",
                                            "revision": 2,
                                            "markdown": "Verify health at `/v1/health`.",
                                        },
                                        {
                                            "op": "append",
                                            "markdown": "## Rollback\nRevert the container tag.",
                                        },
                                    ],
                                },
                            )
                        ]
                    ),
                    # Read back after saving (editorial rule!) — should reuse cached wiki:read token!
                    make_thinking_tool_use_response(
                        [ToolUseBlock(id="tu_rb", name="read_page", input={"document_id": "doc_deploy"})]
                    ),
                    make_text_response("Updated the Deployment Runbook to port 5439 and verified."),
                ]
            }
        )
        cfg = RuntimeConfig(
            awen_url=awen_srv.base_url,
            public_url=PUBLIC_URL,
            write_url=mock_write.base_url,
            runtime_secret=RUNTIME_SECRET,
            retry_base_delay_secs=0.0,
        )
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(awen_srv.base_url, RUNTIME_SECRET) as awen_client:
            turn = await handle_trigger(
                client=awen_client,
                providers=registry,
                config=cfg,
                actor={"id": "agt_wiki", "handle": "wiki", "display_name": "Wiki Bot"},
                delivery=_sample_delivery(),
            )

        assert turn.outcome == "done"
        assert turn.ack_result == "done"
        assert turn.tool_calls == ["search_pages", "read_page", "edit_page", "read_page"]
        assert turn.rejected_tools == []

        # Prompt stayed byte-stable across all 5 iterations and includes editorial rules.
        assert len({c.system_prompt for c in fake.calls}) == 1
        assert "read back after saving" in fake.calls[0].system_prompt

        # Search tool result returned summary prominently.
        search_res = json.loads(fake.calls[1].messages[-1]["content"][0]["content"])
        assert search_res["results"][0]["summary"] == "How to deploy Awen to production."

        # Document updated cleanly on mock Write server with source link attached.
        doc = mock_write.documents["doc_deploy"]
        assert doc["blocks"][1]["markdown"] == "Postgres runs on port 5439."
        assert doc["blocks"][2]["markdown"] == "Verify health at `/v1/health`."
        assert doc["blocks"][3]["markdown"] == "## Rollback\nRevert the container tag."
        assert doc["history"][-1]["sources"] == [
            {
                "kind": "awen-message",
                "url": "https://awen.example.com/acme/c/engineering?msg=msg_42",
                "label": "#engineering — @alice",
            }
        ]

        # Token endpoint called EXACTLY TWICE for this trigger: once for wiki:read (reused across
        # search_pages + two read_page calls!) and once for wiki:write!
        assert [(r["act_as"], r["trigger_id"], r["scope"]) for r in awen_srv.token_requests] == [
            ("agt_wiki", "trg_100", "wiki:read"),
            ("agt_wiki", "trg_100", "wiki:write"),
        ]
    finally:
        awen_srv.stop()


@pytest.mark.asyncio
async def test_edit_page_409_stale_revision_rereads_and_retries_once_with_merge(mock_write: MockWriteServer) -> None:
    mock_write.seed_page(
        "doc_merge",
        title="Config Guide",
        summary="Service configuration defaults.",
        blocks=[
            {"id": "b1", "kind": "paragraph", "revision": 1, "markdown": "Timeout is 30s. Retries: 3."},
        ],
    )

    # Simulate a concurrent non-overlapping edit right before the agent's first edit arrives.
    def _concurrent_update(doc: dict[str, Any]) -> None:
        doc["blocks"][0]["markdown"] = "Timeout is 30s. Retries: 5."
        doc["blocks"][0]["revision"] = 2

    mock_write.fail_edit_once_mutation["doc_merge"] = _concurrent_update

    awen_srv = MockAwenTokenServer(
        profile={
            "enabled": True,
            "runtime": "hosted",
            "send_mode": "direct",
            "model": "fake/wiki-merge",
            "allowed_tools": ["read_page", "edit_page"],
        }
    ).start()
    try:
        fake = FakeProvider(
            scripts={
                "wiki-merge": [
                    make_thinking_tool_use_response(
                        [
                            ToolUseBlock(
                                id="tu_e",
                                name="edit_page",
                                input={
                                    "document_id": "doc_merge",
                                    "operations": [
                                        {
                                            "op": "replace",
                                            "block": "b1",
                                            "revision": 1,
                                            "find": "Timeout is 30s.",
                                            "replace": "Timeout is 60s.",
                                        }
                                    ],
                                },
                            )
                        ]
                    ),
                    make_text_response("Merged timeout update cleanly."),
                ]
            }
        )
        cfg = RuntimeConfig(
            awen_url=awen_srv.base_url,
            public_url=PUBLIC_URL,
            write_url=mock_write.base_url,
            runtime_secret=RUNTIME_SECRET,
            retry_base_delay_secs=0.0,
        )
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(awen_srv.base_url, RUNTIME_SECRET) as awen_client:
            turn = await handle_trigger(
                client=awen_client,
                providers=registry,
                config=cfg,
                actor={"id": "agt_wiki", "handle": "wiki"},
                delivery=_sample_delivery(trigger_id="trg_merge"),
            )

        assert turn.outcome == "done"
        # Exact HTTP sequence on Write: POST edit (409) -> GET blocks (200) -> POST edit (200).
        seq = [(r["method"], r["path"], r["scope"]) for r in mock_write.requests]
        assert seq == [
            ("POST", "/api/documents/doc_merge/agent/edit", "wiki:write"),
            ("GET", "/api/documents/doc_merge/blocks", "wiki:read"),
            ("POST", "/api/documents/doc_merge/agent/edit", "wiki:write"),
        ]
        # Concurrent edit ("Retries: 5.") was PRESERVED while our edit ("Timeout is 60s.") merged!
        assert mock_write.documents["doc_merge"]["blocks"][0]["markdown"] == "Timeout is 60s. Retries: 5."
        assert mock_write.documents["doc_merge"]["blocks"][0]["revision"] == 3

        tool_result = json.loads(fake.calls[1].messages[-1]["content"][0]["content"])
        assert tool_result["merged_retry"] is True
        assert "is_error" not in fake.calls[1].messages[-1]["content"][0]
    finally:
        awen_srv.stop()


@pytest.mark.asyncio
async def test_edit_page_409_unmergeable_never_blind_overwrites_and_double_409_stops_after_one_retry(
    mock_write: MockWriteServer,
) -> None:
    # Case 1: Concurrent edit changed the exact text the agent wanted to replace -> NO retry!
    mock_write.seed_page(
        "doc_conflict",
        title="Pricing",
        summary="Current pricing.",
        blocks=[{"id": "b1", "kind": "paragraph", "revision": 1, "markdown": "Pro is $29/mo."}],
    )

    def _conflicting_change(doc: dict[str, Any]) -> None:
        doc["blocks"][0]["markdown"] = "Pro is $35/mo."
        doc["blocks"][0]["revision"] = 2

    mock_write.fail_edit_once_mutation["doc_conflict"] = _conflicting_change

    # Case 2: Persistent 409 stale_revision -> retries at most ONCE (total 2 POSTs).
    mock_write.seed_page(
        "doc_always_stale",
        title="Hot Page",
        summary="Contended page.",
        blocks=[{"id": "b1", "kind": "paragraph", "revision": 1, "markdown": "Alpha beta."}],
    )
    mock_write.always_stale_docs.add("doc_always_stale")

    awen_srv = MockAwenTokenServer(
        profile={"enabled": True, "runtime": "hosted", "send_mode": "direct", "allowed_tools": ["edit_page"]}
    ).start()
    try:
        async with AwenClient(awen_srv.base_url, RUNTIME_SECRET) as awen_client, WriteClient(
            mock_write.base_url
        ) as write_client:
            tok_prov = WriteTokenProvider(awen_client)

            res1 = await execute_tool_call(
                client=awen_client,
                agent_id="agt_wiki",
                workspace_id="ws_1",
                trigger_id="trg_c1",
                trigger_channel_id="ch_eng",
                trigger_thread_root_id="msg_1",
                send_mode="direct",
                allowed_tools=frozenset({"edit_page"}),
                tool_use=ToolUseBlock(
                    id="tu_c1",
                    name="edit_page",
                    input={
                        "document_id": "doc_conflict",
                        "operations": [
                            {"op": "replace", "block": "b1", "revision": 1, "find": "$29/mo", "replace": "$39/mo"}
                        ],
                    },
                ),
                write_client=write_client,
                write_token_provider=tok_prov,
                trigger_sources=[],
            )
            assert res1.block.is_error is True
            body1 = json.loads(res1.block.content)
            assert body1["code"] == "merge_conflict"
            assert body1["retried"] is False
            assert body1["re_read"] is True
            assert body1["current_page"]["blocks"][0]["markdown"] == "Pro is $35/mo."
            # Never blind-overwrote! Only 1 POST + 1 GET.
            c1_reqs = [(r["method"], r["path"]) for r in mock_write.requests]
            assert c1_reqs == [
                ("POST", "/api/documents/doc_conflict/agent/edit"),
                ("GET", "/api/documents/doc_conflict/blocks"),
            ]
            assert mock_write.documents["doc_conflict"]["blocks"][0]["markdown"] == "Pro is $35/mo."

            mock_write.requests.clear()
            res2 = await execute_tool_call(
                client=awen_client,
                agent_id="agt_wiki",
                workspace_id="ws_1",
                trigger_id="trg_c2",
                trigger_channel_id="ch_eng",
                trigger_thread_root_id="msg_2",
                send_mode="direct",
                allowed_tools=frozenset({"edit_page"}),
                tool_use=ToolUseBlock(
                    id="tu_c2",
                    name="edit_page",
                    input={
                        "document_id": "doc_always_stale",
                        "operations": [
                            {"op": "replace", "block": "b1", "revision": 1, "find": "Alpha", "replace": "Gamma"}
                        ],
                    },
                ),
                write_client=write_client,
                write_token_provider=tok_prov,
                trigger_sources=[],
            )
            assert res2.block.is_error is True
            body2 = json.loads(res2.block.content)
            assert body2["code"] == "stale_revision"
            assert body2["retried"] is True
            # Exactly one retry: POST -> GET -> POST.
            assert [(r["method"], r["path"]) for r in mock_write.requests] == [
                ("POST", "/api/documents/doc_always_stale/agent/edit"),
                ("GET", "/api/documents/doc_always_stale/blocks"),
                ("POST", "/api/documents/doc_always_stale/agent/edit"),
            ]
    finally:
        awen_srv.stop()


@pytest.mark.asyncio
async def test_edit_page_409_human_edited_does_not_retry_and_reports(mock_write: MockWriteServer) -> None:
    mock_write.seed_page(
        "doc_human",
        title="Release Policy",
        summary="Release cadence.",
        blocks=[{"id": "b1", "kind": "paragraph", "revision": 5, "markdown": "Releases happen Tuesdays (Alice edit)."}],
    )
    mock_write.force_human_edited_docs.add("doc_human")

    awen_srv = MockAwenTokenServer(
        profile={
            "enabled": True,
            "runtime": "hosted",
            "send_mode": "direct",
            "model": "fake/wiki-human",
            "allowed_tools": ["edit_page"],
        }
    ).start()
    try:
        fake = FakeProvider(
            scripts={
                "wiki-human": [
                    make_thinking_tool_use_response(
                        [
                            ToolUseBlock(
                                id="tu_he",
                                name="edit_page",
                                input={
                                    "document_id": "doc_human",
                                    "operations": [
                                        {
                                            "op": "replace",
                                            "block": "b1",
                                            "revision": 4,
                                            "find": "Mondays",
                                            "replace": "Wednesdays",
                                        }
                                    ],
                                },
                            )
                        ]
                    ),
                    lambda call: make_text_response(
                        "Stopped because a human edited that block."
                        if "human_edited" in str(call["messages"][-1])
                        else "Unexpected response"
                    ),
                ]
            }
        )
        cfg = RuntimeConfig(
            awen_url=awen_srv.base_url,
            public_url=PUBLIC_URL,
            write_url=mock_write.base_url,
            runtime_secret=RUNTIME_SECRET,
            retry_base_delay_secs=0.0,
        )
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(awen_srv.base_url, RUNTIME_SECRET) as awen_client:
            turn = await handle_trigger(
                client=awen_client,
                providers=registry,
                config=cfg,
                actor={"id": "agt_wiki", "handle": "wiki"},
                delivery=_sample_delivery(trigger_id="trg_he"),
            )

        assert turn.outcome == "done"
        # ONLY ONE POST request — zero re-reads, zero retries!
        assert [(r["method"], r["path"]) for r in mock_write.requests] == [
            ("POST", "/api/documents/doc_human/agent/edit"),
        ]
        tr = fake.calls[1].messages[-1]["content"][0]
        assert tr["is_error"] is True
        payload = json.loads(tr["content"])
        assert payload["code"] == "human_edited"
        assert payload["retried"] is False
        assert payload["details"]["current_text"] == "Releases happen Tuesdays (Alice edit)."
        assert payload["details"]["current_revision"] == 5
        assert awen_srv.posted_messages[-1]["body"] == "Stopped because a human edited that block."
    finally:
        awen_srv.stop()


@pytest.mark.asyncio
async def test_create_page_history_and_undo_own_vs_human_transactions(mock_write: MockWriteServer) -> None:
    mock_write.seed_page(
        "doc_hist",
        title="Ops Notes",
        summary="Daily ops notes.",
        blocks=[{"id": "b1", "kind": "paragraph", "revision": 2, "markdown": "Initial note."}],
        history=[
            {"id": "tx_human_1", "author_kind": "human", "is_own": False, "summary": "Alice edited"},
            {"id": "tx_agent_1", "author_kind": "agent", "is_own": True, "summary": "Wiki edited"},
        ],
    )
    awen_srv = MockAwenTokenServer(
        profile={
            "enabled": True,
            "runtime": "hosted",
            "send_mode": "direct",
            "model": "fake/wiki-create-undo",
            "allowed_tools": ["create_page", "page_history", "undo_page_change"],
        }
    ).start()
    try:
        fake = FakeProvider(
            scripts={
                "wiki-create-undo": [
                    make_thinking_tool_use_response(
                        [
                            ToolUseBlock(
                                id="tu_cr",
                                name="create_page",
                                input={
                                    "title": "Incident 42",
                                    "folder": "incidents",
                                    "summary": "Brief summary of incident 42.",
                                    "markdown": "# Incident 42\nRoot cause TBD.",
                                },
                            ),
                            ToolUseBlock(id="tu_hist", name="page_history", input={"document_id": "doc_hist"}),
                        ]
                    ),
                    make_thinking_tool_use_response(
                        [
                            ToolUseBlock(
                                id="tu_undo_own",
                                name="undo_page_change",
                                input={"document_id": "doc_hist", "transaction_id": "tx_agent_1"},
                            ),
                            ToolUseBlock(
                                id="tu_undo_human",
                                name="undo_page_change",
                                input={"document_id": "doc_hist", "transaction_id": "tx_human_1"},
                            ),
                        ]
                    ),
                    make_text_response("Created page, undid my own edit, and could not undo Alice's edit."),
                ]
            }
        )
        cfg = RuntimeConfig(
            awen_url=awen_srv.base_url,
            public_url=PUBLIC_URL,
            write_url=mock_write.base_url,
            runtime_secret=RUNTIME_SECRET,
            retry_base_delay_secs=0.0,
        )
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(awen_srv.base_url, RUNTIME_SECRET) as awen_client:
            turn = await handle_trigger(
                client=awen_client,
                providers=registry,
                config=cfg,
                actor={"id": "agt_wiki", "handle": "wiki"},
                delivery=_sample_delivery(trigger_id="trg_cu", message_id="msg_99"),
            )

        assert turn.outcome == "done"
        expected_sources = [
            {
                "kind": "awen-message",
                "url": "https://awen.example.com/acme/c/engineering?msg=msg_99",
                "label": "#engineering — @alice",
            }
        ]

        # Created page received sources + deterministic idempotency_key.
        create_req = next(r for r in mock_write.requests if r["path"] == "/api/wiki/pages")
        assert create_req["scope"] == "wiki:write"
        assert create_req["body"]["sources"] == expected_sources
        assert create_req["body"]["idempotency_key"] == "trg:trg_cu:tu_cr"

        # History used wiki:read.
        hist_req = next(r for r in mock_write.requests if r["path"] == "/api/documents/doc_hist/history")
        assert hist_req["scope"] == "wiki:read"

        # Own undo succeeded with sources; human undo refused with 403 not_permitted.
        undo_results = fake.calls[2].messages[-1]["content"]
        assert "is_error" not in undo_results[0]
        assert json.loads(undo_results[0]["content"])["undone_transaction_id"] == "tx_agent_1"
        assert mock_write.documents["doc_hist"]["history"][1]["undone"] is True
        assert mock_write.documents["doc_hist"]["history"][1]["undo_sources"] == expected_sources

        assert undo_results[1]["is_error"] is True
        err_body = json.loads(undo_results[1]["content"])
        assert err_body["status_code"] == 403
        assert err_body["code"] == "not_permitted"
        assert mock_write.documents["doc_hist"]["history"][0].get("undone") is not True
    finally:
        awen_srv.stop()


@pytest.mark.asyncio
async def test_disallowed_write_tools_refused_without_requesting_tokens_or_calling_write(
    mock_write: MockWriteServer,
) -> None:
    # Default allowed_tools (None) includes search_pages + read_page, NOT edit/create/undo.
    awen_srv = MockAwenTokenServer(
        profile={
            "enabled": True,
            "runtime": "hosted",
            "send_mode": "direct",
            "model": "fake/wiki-disallowed",
            "allowed_tools": None,
        }
    ).start()
    try:
        fake = FakeProvider(
            scripts={
                "wiki-disallowed": [
                    make_thinking_tool_use_response(
                        [
                            ToolUseBlock(
                                id="tu_bad_edit",
                                name="edit_page",
                                input={"document_id": "doc_1", "operations": [{"op": "append", "markdown": "hi"}]},
                            ),
                            ToolUseBlock(
                                id="tu_bad_create",
                                name="create_page",
                                input={"title": "Nope", "markdown": "Body"},
                            ),
                            ToolUseBlock(
                                id="tu_bad_undo",
                                name="undo_page_change",
                                input={"document_id": "doc_1", "transaction_id": "tx_1"},
                            ),
                        ]
                    ),
                    make_text_response("I only have read access to wiki pages."),
                ]
            }
        )
        cfg = RuntimeConfig(
            awen_url=awen_srv.base_url,
            public_url=PUBLIC_URL,
            write_url=mock_write.base_url,
            runtime_secret=RUNTIME_SECRET,
            retry_base_delay_secs=0.0,
        )
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        async with AwenClient(awen_srv.base_url, RUNTIME_SECRET) as awen_client:
            turn = await handle_trigger(
                client=awen_client,
                providers=registry,
                config=cfg,
                actor={"id": "agt_wiki", "handle": "wiki"},
                delivery=_sample_delivery(trigger_id="trg_refuse"),
            )

        assert turn.outcome == "done"
        assert turn.rejected_tools == ["edit_page", "create_page", "undo_page_change"]
        assert awen_srv.token_requests == []
        assert mock_write.requests == []

        tr_blocks = fake.calls[1].messages[-1]["content"]
        assert all(b.get("is_error") is True for b in tr_blocks)
    finally:
        awen_srv.stop()


@pytest.mark.asyncio
async def test_write_tool_reports_clear_error_when_write_url_unconfigured() -> None:
    async with AwenClient("http://127.0.0.1:1", RUNTIME_SECRET) as awen_client:
        res = await execute_tool_call(
            client=awen_client,
            agent_id="agt_wiki",
            workspace_id="ws_1",
            trigger_id="trg_unconf",
            trigger_channel_id="ch_1",
            trigger_thread_root_id="msg_1",
            send_mode="direct",
            allowed_tools=frozenset({"search_pages"}),
            tool_use=ToolUseBlock(id="tu_1", name="search_pages", input={"query": "runbook"}),
            write_client=None,
            write_token_provider=None,
        )
    assert res.block.is_error is True
    assert "AWEN_WRITE_URL" in res.block.content


def test_build_message_url_matches_web_copy_link() -> None:
    from agent_runtime.write_tools import build_message_url

    # Same shape as the web app's "Copy link to message": /<slug>/c/<channel>?msg=<id>[&thread=<root>]
    assert build_message_url("https://a.example/", "acme", "eng ops", "m1") == "https://a.example/acme/c/eng%20ops?msg=m1"
    assert build_message_url("https://a.example", "acme", "eng", "m2", "m1") == "https://a.example/acme/c/eng?msg=m2&thread=m1"
    assert build_message_url("https://a.example", "acme", "eng", "m1", "m1") == "https://a.example/acme/c/eng?msg=m1"
    # Unknown slug or channel: no link rather than a dead one.
    assert build_message_url("https://a.example", "", "eng", "m1") == ""
    assert build_message_url("https://a.example", "acme", "", "m1") == ""


# --- PR #84 Review Hardening Tests ---


@pytest.mark.asyncio
async def test_document_id_validation_rejects_traversal_and_invalid_write_url() -> None:
    import httpx
    from agent_runtime.write_client import WriteAPIError, _validate_document_id

    http_calls: list[httpx.Request] = []

    def _fail_if_called(request: httpx.Request) -> httpx.Response:
        http_calls.append(request)
        return httpx.Response(200, json={})

    transport = httpx.MockTransport(_fail_if_called)

    # Invalid AWEN_WRITE_URL schemes/hosts are rejected immediately at construction.
    for bad_url in ("", "   ", "file:///etc/passwd", "ftp://write.example.com", "javascript:alert(1)", "http://", "https://write.example.com/bad\r\n"):
        with pytest.raises(ValueError):
            WriteClient(bad_url)

    bad_doc_ids = ["..", ".", "a/b", "a\\b", "", "abc\r\n", "doc?x=1", "doc#frag", "doc%2e%2e", "has space", "ctrl\x00id", "del\x7fid"]

    class FailIfTokenRequested:
        async def request_write_token(self, agent_id: str, trigger_id: str, scope: str) -> dict[str, Any]:
            raise AssertionError("Token endpoint must not be called for invalid document_id")

    async with httpx.AsyncClient(transport=transport) as mock_http:
        write_client = WriteClient("https://write.example.com", http_client=mock_http)
        tok_prov = WriteTokenProvider(FailIfTokenRequested())

        async with AwenClient("http://127.0.0.1:1", RUNTIME_SECRET) as awen_client:
            for bad_id in bad_doc_ids:
                with pytest.raises(ValueError, match="invalid document_id"):
                    _validate_document_id(bad_id)

                # Direct WriteClient methods reject before issuing any HTTP call.
                with pytest.raises(ValueError, match="invalid document_id"):
                    await write_client.read_page("tok", bad_id)
                with pytest.raises(ValueError, match="invalid document_id"):
                    await write_client.edit_page("tok", bad_id, [{"op": "append", "markdown": "hi"}])
                with pytest.raises(ValueError, match="invalid document_id"):
                    await write_client.page_history("tok", bad_id)
                with pytest.raises(ValueError, match="invalid document_id"):
                    await write_client.undo_page_change("tok", bad_id, "tx_1")

                # Tool execution returns clean structured error without issuing HTTP calls.
                for tool_name, extra in (
                    ("read_page", {}),
                    ("edit_page", {"operations": [{"op": "append", "markdown": "hi"}]}),
                    ("page_history", {}),
                    ("undo_page_change", {"transaction_id": "tx_1"}),
                ):
                    res = await execute_tool_call(
                        client=awen_client,
                        agent_id="agt_wiki",
                        workspace_id="ws_1",
                        trigger_id="trg_bad",
                        trigger_channel_id="ch_1",
                        trigger_thread_root_id="msg_1",
                        send_mode="direct",
                        allowed_tools=frozenset({tool_name}),
                        tool_use=ToolUseBlock(
                            id="tu_bad",
                            name=tool_name,
                            input={"document_id": bad_id, **extra},
                        ),
                        write_client=write_client,
                        write_token_provider=tok_prov,
                    )
                    assert res.block.is_error is True
                    assert json.loads(res.block.content) == {"ok": False, "error": "invalid document_id"}

    assert http_calls == []

    # Redirects must NEVER be followed (prevent bearer token leak across 3xx).
    redirect_calls: list[str] = []

    def _redirect_handler(request: httpx.Request) -> httpx.Response:
        redirect_calls.append(str(request.url))
        return httpx.Response(302, headers={"Location": "https://evil.example.com/steal"})

    async with httpx.AsyncClient(transport=httpx.MockTransport(_redirect_handler)) as redir_http:
        wc = WriteClient("https://write.example.com", http_client=redir_http)
        with pytest.raises(WriteAPIError) as exc_info:
            await wc.read_page("secret_tok", "doc_1")
        assert exc_info.value.status_code == 302
        assert exc_info.value.code == "redirect_not_allowed"
    assert redirect_calls == ["https://write.example.com/api/documents/doc_1/blocks"]


@pytest.mark.asyncio
async def test_oversized_write_responses_and_html_502_truncated_cleanly() -> None:
    import httpx
    from agent_runtime.write_client import (
        MAX_WRITE_ERROR_MESSAGE_CHARS,
        WriteAPIError,
    )
    from agent_runtime.write_tools import (
        MAX_HISTORY_SERIALIZED_CHARS,
        MAX_PAGE_SERIALIZED_CHARS,
        MAX_SEARCH_SERIALIZED_CHARS,
    )

    big_blocks = [
        {"id": f"b_{i}", "kind": "paragraph", "revision": 1, "markdown": f"Block {i}: " + ("M" * 5000)}
        for i in range(40)
    ]
    big_search = {
        "results": [
            {
                "id": f"doc_{i}",
                "title": f"Title {i} " + ("T" * 400),
                "summary": "S" * 1200,
                "snippet": "N" * 1200,
                "folder": "eng",
            }
            for i in range(40)
        ],
        "total": 40,
    }
    big_history = {
        "transactions": [
            {
                "id": f"tx_{i}",
                "author_kind": "agent",
                "summary": "H" * 1200,
                "operations": [{"op": "append", "markdown": "O" * 1500}],
            }
            for i in range(50)
        ]
    }
    huge_html_502 = "<html><body><h1>502 Bad Gateway</h1><p>" + ("E" * 10000) + "</p></body></html>"

    def _handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/api/documents/doc_big/blocks":
            return httpx.Response(200, json={"id": "doc_big", "title": "Huge Page", "blocks": big_blocks})
        if request.url.path == "/api/wiki/search":
            return httpx.Response(200, json=big_search)
        if request.url.path == "/api/documents/doc_big/history":
            return httpx.Response(200, json=big_history)
        if request.url.path == "/api/documents/doc_502/blocks":
            return httpx.Response(502, text=huge_html_502, headers={"Content-Type": "text/html"})
        if request.url.path == "/api/documents/doc_huge_raw/blocks":
            # Exceeds custom raw response cap (2048 bytes).
            return httpx.Response(200, content=(b'{"blocks":[{"markdown":"' + b"X" * 4096 + b'"}]}'))
        return httpx.Response(404, json={"error": "not found"})

    class StaticTokAwen:
        async def request_write_token(self, agent_id: str, trigger_id: str, scope: str) -> dict[str, Any]:
            return {"token": f"tok_{scope}", "expires_at": int(time.time()) + 300}

    async with httpx.AsyncClient(transport=httpx.MockTransport(_handler)) as mock_http:
        write_client = WriteClient("https://write.example.com", http_client=mock_http)
        tok_prov = WriteTokenProvider(StaticTokAwen())

        async with AwenClient("http://127.0.0.1:1", RUNTIME_SECRET) as awen_client:
            # 1. Oversized read_page -> bounded valid JSON with truncated=True.
            r_page = await execute_tool_call(
                client=awen_client,
                agent_id="agt_wiki",
                workspace_id="ws_1",
                trigger_id="trg_trunc",
                trigger_channel_id="ch_1",
                trigger_thread_root_id="msg_1",
                send_mode="direct",
                allowed_tools=frozenset({"read_page", "search_pages", "page_history"}),
                tool_use=ToolUseBlock(id="tu_rp", name="read_page", input={"document_id": "doc_big"}),
                write_client=write_client,
                write_token_provider=tok_prov,
            )
            assert r_page.block.is_error is False
            assert len(r_page.block.content) <= MAX_PAGE_SERIALIZED_CHARS
            page_data = json.loads(r_page.block.content)
            assert page_data["truncated"] is True
            assert page_data["total_blocks"] == 40
            assert 0 < page_data["returned_blocks"] < 40

            # 2. Oversized search_pages -> bounded valid JSON with truncated=True.
            r_search = await execute_tool_call(
                client=awen_client,
                agent_id="agt_wiki",
                workspace_id="ws_1",
                trigger_id="trg_trunc",
                trigger_channel_id="ch_1",
                trigger_thread_root_id="msg_1",
                send_mode="direct",
                allowed_tools=frozenset({"search_pages"}),
                tool_use=ToolUseBlock(id="tu_sp", name="search_pages", input={"query": "title"}),
                write_client=write_client,
                write_token_provider=tok_prov,
            )
            assert r_search.block.is_error is False
            assert len(r_search.block.content) <= MAX_SEARCH_SERIALIZED_CHARS
            search_data = json.loads(r_search.block.content)
            assert search_data["truncated"] is True
            assert len(search_data["results"]) > 0
            assert len(search_data["results"][0]["summary"]) <= 500
            assert len(search_data["results"][0]["snippet"]) <= 500

            # 3. Oversized page_history -> bounded valid JSON with truncated=True.
            r_hist = await execute_tool_call(
                client=awen_client,
                agent_id="agt_wiki",
                workspace_id="ws_1",
                trigger_id="trg_trunc",
                trigger_channel_id="ch_1",
                trigger_thread_root_id="msg_1",
                send_mode="direct",
                allowed_tools=frozenset({"page_history"}),
                tool_use=ToolUseBlock(id="tu_ph", name="page_history", input={"document_id": "doc_big"}),
                write_client=write_client,
                write_token_provider=tok_prov,
            )
            assert r_hist.block.is_error is False
            assert len(r_hist.block.content) <= MAX_HISTORY_SERIALIZED_CHARS
            hist_data = json.loads(r_hist.block.content)
            assert hist_data["truncated"] is True
            assert hist_data["total_transactions"] == 50
            assert 0 < hist_data["returned_transactions"] < 50

            # 4. Huge HTML 502 error body -> truncated cleanly with truncated=True.
            r_502 = await execute_tool_call(
                client=awen_client,
                agent_id="agt_wiki",
                workspace_id="ws_1",
                trigger_id="trg_trunc",
                trigger_channel_id="ch_1",
                trigger_thread_root_id="msg_1",
                send_mode="direct",
                allowed_tools=frozenset({"read_page"}),
                tool_use=ToolUseBlock(id="tu_502", name="read_page", input={"document_id": "doc_502"}),
                write_client=write_client,
                write_token_provider=tok_prov,
            )
            assert r_502.block.is_error is True
            err_502 = json.loads(r_502.block.content)
            assert err_502["status_code"] == 502
            assert err_502["truncated"] is True
            assert len(err_502["error"]) <= MAX_WRITE_ERROR_MESSAGE_CHARS
            assert "502 Bad Gateway" in err_502["error"]

        # 5. Raw response size cap in WriteClient._request.
        capped_client = WriteClient("https://write.example.com", http_client=mock_http, max_response_bytes=2048)
        with pytest.raises(WriteAPIError) as too_big:
            await capped_client.read_page("tok", "doc_huge_raw")
        assert too_big.value.code == "response_too_large"
        assert too_big.value.truncated is True


@pytest.mark.asyncio
async def test_token_provider_cleans_locks_on_failure_and_runner_invalidates_trigger(
    mock_write: MockWriteServer,
) -> None:
    from agent_runtime.awen_client import AwenAPIError

    # 1. Repeated failed token mints must NOT leak `_locks` entries.
    class AlwaysFailAwen:
        async def request_write_token(self, agent_id: str, trigger_id: str, scope: str) -> dict[str, Any]:
            raise AwenAPIError(500, "token mint failed", code="internal_error")

    fail_prov = WriteTokenProvider(AlwaysFailAwen())
    for i in range(25):
        with pytest.raises(AwenAPIError):
            await fail_prov.get_token("agt_1", f"trg_fail_{i}", "wiki:read")
    assert fail_prov._cache == {}
    assert fail_prov._locks == {}

    # 2. `handle_trigger` calls `write_token_provider.invalidate_trigger(agent_id, trigger_id)` in `finally:`.
    mock_write.seed_page(
        "doc_inv",
        title="Inv",
        summary="Summary",
        blocks=[{"id": "b1", "revision": 1, "markdown": "Hello"}],
    )
    awen_srv = MockAwenTokenServer(
        profile={
            "enabled": True,
            "runtime": "hosted",
            "send_mode": "direct",
            "model": "fake/wiki-inv",
            "allowed_tools": ["read_page"],
        }
    ).start()
    try:
        fake = FakeProvider(
            scripts={
                "wiki-inv": [
                    make_thinking_tool_use_response(
                        [ToolUseBlock(id="tu_r", name="read_page", input={"document_id": "doc_inv"})]
                    ),
                    make_text_response("Read it."),
                ]
            }
        )
        cfg = RuntimeConfig(
            awen_url=awen_srv.base_url,
            public_url=PUBLIC_URL,
            write_url=mock_write.base_url,
            runtime_secret=RUNTIME_SECRET,
            retry_base_delay_secs=0.0,
        )
        registry = ProviderRegistry(cfg, overrides={"fake": fake})

        invalidated: list[tuple[str, str]] = []

        class SpyTokenProvider(WriteTokenProvider):
            def invalidate_trigger(self, agent_id: str, trigger_id: str) -> None:
                invalidated.append((agent_id, trigger_id))
                super().invalidate_trigger(agent_id, trigger_id)

        async with AwenClient(awen_srv.base_url, RUNTIME_SECRET) as awen_client, WriteClient(
            mock_write.base_url
        ) as wc:
            spy_prov = SpyTokenProvider(awen_client)
            turn = await handle_trigger(
                client=awen_client,
                providers=registry,
                config=cfg,
                actor={"id": "agt_wiki", "handle": "wiki", "workspace_id": "ws_1"},
                delivery=_sample_delivery(trigger_id="trg_inv_1"),
                write_client=wc,
                write_token_provider=spy_prov,
            )

        assert turn.outcome == "done"
        assert invalidated == [("agt_wiki", "trg_inv_1")]
        assert spy_prov._cache == {}
        assert spy_prov._locks == {}
    finally:
        awen_srv.stop()


@pytest.mark.asyncio
async def test_edit_page_409_no_match_and_multiple_matches_do_not_retry_or_reread() -> None:
    import httpx

    for conflict_code in ("no_match", "multiple_matches"):
        requests_seen: list[tuple[str, str]] = []

        def _handler(request: httpx.Request, code: str = conflict_code) -> httpx.Response:
            requests_seen.append((request.method, request.url.path))
            return httpx.Response(409, json={"code": code, "error": f"conflict: {code}"})

        class StaticTokAwen:
            async def request_write_token(self, agent_id: str, trigger_id: str, scope: str) -> dict[str, Any]:
                return {"token": f"tok_{scope}", "expires_at": int(time.time()) + 300}

        async with httpx.AsyncClient(transport=httpx.MockTransport(_handler)) as mock_http:
            wc = WriteClient("https://write.example.com", http_client=mock_http)
            tok_prov = WriteTokenProvider(StaticTokAwen())
            async with AwenClient("http://127.0.0.1:1", RUNTIME_SECRET) as awen_client:
                res = await execute_tool_call(
                    client=awen_client,
                    agent_id="agt_wiki",
                    workspace_id="ws_1",
                    trigger_id=f"trg_{conflict_code}",
                    trigger_channel_id="ch_1",
                    trigger_thread_root_id="msg_1",
                    send_mode="direct",
                    allowed_tools=frozenset({"edit_page"}),
                    tool_use=ToolUseBlock(
                        id="tu_e",
                        name="edit_page",
                        input={
                            "document_id": "doc_1",
                            "operations": [
                                {"op": "replace", "block": "b1", "revision": 1, "find": "foo", "replace": "bar"},
                                {"op": "append", "markdown": "non-idempotent tail"},
                            ],
                        },
                    ),
                    write_client=wc,
                    write_token_provider=tok_prov,
                )

        assert res.block.is_error is True
        body = json.loads(res.block.content)
        assert body["status_code"] == 409
        assert body["code"] == conflict_code
        assert body["retried"] is False
        # Strictly ONE POST — no GET /blocks re-read and no second POST retry!
        assert requests_seen == [("POST", "/api/documents/doc_1/agent/edit")]


@pytest.mark.asyncio
async def test_write_tools_editorial_rules_and_get_me_skipped_when_write_client_none() -> None:
    import agent_runtime.runner as runner_mod

    # Module-level global `_WORKSPACE_SLUGS` must no longer exist.
    assert not hasattr(runner_mod, "_WORKSPACE_SLUGS")

    get_me_called = False

    class NoWriteStubClient:
        def __init__(self) -> None:
            self._workspace_slugs: dict[str, str] = {}

        async def get_profile(self, agent_id: str) -> dict[str, Any]:
            return {
                "enabled": True,
                "runtime": "hosted",
                "send_mode": "direct",
                "model": "fake/no-write",
                "allowed_tools": None,
            }

        async def get_me(self, agent_id: str) -> dict[str, Any]:
            nonlocal get_me_called
            get_me_called = True
            return {"workspace": {"id": "ws_1", "slug": "acme"}}

        async def list_messages(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {"messages": []}

        async def list_actors(self, *args: Any, **kwargs: Any) -> list[dict[str, Any]]:
            return []

        async def set_status(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {}

        async def post_message(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {"id": "msg_1"}

        async def ack_trigger(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
            return {}

    fake = FakeProvider(scripts={"no-write": [make_text_response("Hello without wiki!")]})
    cfg = RuntimeConfig(write_url="", retry_base_delay_secs=0.0)
    registry = ProviderRegistry(cfg, overrides={"fake": fake})

    turn = await handle_trigger(
        client=NoWriteStubClient(),  # type: ignore[arg-type]
        providers=registry,
        config=cfg,
        actor={"id": "agt_1", "handle": "bot", "workspace_id": "ws_1"},
        delivery=_sample_delivery(trigger_id="trg_nw"),
        write_client=None,
    )

    assert turn.outcome == "done"
    assert get_me_called is False
    assert len(fake.calls) == 1
    assert EDITORIAL_RULES_PROMPT not in fake.calls[0].system_prompt
    exposed_names = {t.name for t in fake.calls[0].tools}
    assert {"search_pages", "read_page", "edit_page", "create_page", "page_history", "undo_page_change"}.isdisjoint(
        exposed_names
    )
    assert {"read_messages", "search", "reply_in_thread"}.issubset(exposed_names)


@pytest.mark.asyncio
async def test_awen_api_error_preserves_code_and_admin_notice_and_401_evicts_write_token() -> None:
    import httpx
    from agent_runtime.awen_client import AwenAPIError

    # 1. AwenAPIError preserves structured `code` + `admin_notice` from JSON error body and
    #    `execute_write_tool_call` surfaces both to the LLM.
    def _awen_err_handler(request: httpx.Request) -> httpx.Response:
        return httpx.Response(
            403,
            json={
                "error": "VisiWrite token signing is not configured on awen-server.",
                "code": "write_signing_unconfigured",
                "admin_notice": True,
            },
        )

    async with httpx.AsyncClient(transport=httpx.MockTransport(_awen_err_handler)) as awen_http, httpx.AsyncClient(
        transport=httpx.MockTransport(lambda req: httpx.Response(200, json={}))
    ) as write_http:
        awen_client = AwenClient("http://awen.local", RUNTIME_SECRET, http_client=awen_http)
        wc = WriteClient("https://write.example.com", http_client=write_http)
        tok_prov = WriteTokenProvider(awen_client)

        with pytest.raises(AwenAPIError) as exc_info:
            await awen_client.request_write_token("agt_1", "trg_1", "wiki:read")
        assert exc_info.value.code == "write_signing_unconfigured"
        assert exc_info.value.admin_notice is True

        res = await execute_tool_call(
            client=awen_client,
            agent_id="agt_1",
            workspace_id="ws_1",
            trigger_id="trg_1",
            trigger_channel_id="ch_1",
            trigger_thread_root_id="msg_1",
            send_mode="direct",
            allowed_tools=frozenset({"read_page"}),
            tool_use=ToolUseBlock(id="tu_tok", name="read_page", input={"document_id": "doc_1"}),
            write_client=wc,
            write_token_provider=tok_prov,
        )
        assert res.block.is_error is True
        err_data = json.loads(res.block.content)
        assert err_data["code"] == "write_signing_unconfigured"
        assert err_data["admin_notice"] is True
        assert err_data["status_code"] == 403

    # 2. HTTP 401 from VisiWrite evicts the cached token so the next call in the same turn mints a new one.
    minted_tokens: list[str] = []
    seen_write_tokens: list[str] = []

    class MintingAwen:
        async def request_write_token(self, agent_id: str, trigger_id: str, scope: str) -> dict[str, Any]:
            tok = f"wtok_{len(minted_tokens) + 1}"
            minted_tokens.append(tok)
            return {"token": tok, "expires_at": int(time.time()) + 300}

    def _write_401_then_200(request: httpx.Request) -> httpx.Response:
        tok = (request.headers.get("Authorization") or "").removeprefix("Bearer ")
        seen_write_tokens.append(tok)
        if len(seen_write_tokens) == 1:
            return httpx.Response(401, json={"code": "token_revoked", "error": "Token expired or revoked"})
        return httpx.Response(200, json={"id": "doc_1", "title": "OK", "blocks": []})

    async with httpx.AsyncClient(transport=httpx.MockTransport(_write_401_then_200)) as write_http:
        wc = WriteClient("https://write.example.com", http_client=write_http)
        tok_prov = WriteTokenProvider(MintingAwen())
        async with AwenClient("http://127.0.0.1:1", RUNTIME_SECRET) as awen_client:
            r1 = await execute_tool_call(
                client=awen_client,
                agent_id="agt_1",
                workspace_id="ws_1",
                trigger_id="trg_401",
                trigger_channel_id="ch_1",
                trigger_thread_root_id="msg_1",
                send_mode="direct",
                allowed_tools=frozenset({"read_page"}),
                tool_use=ToolUseBlock(id="tu_1", name="read_page", input={"document_id": "doc_1"}),
                write_client=wc,
                write_token_provider=tok_prov,
            )
            assert r1.block.is_error is True
            assert json.loads(r1.block.content)["status_code"] == 401
            # Cached token was evicted on 401!
            assert ("agt_1", "trg_401", "wiki:read") not in tok_prov._cache

            r2 = await execute_tool_call(
                client=awen_client,
                agent_id="agt_1",
                workspace_id="ws_1",
                trigger_id="trg_401",
                trigger_channel_id="ch_1",
                trigger_thread_root_id="msg_1",
                send_mode="direct",
                allowed_tools=frozenset({"read_page"}),
                tool_use=ToolUseBlock(id="tu_2", name="read_page", input={"document_id": "doc_1"}),
                write_client=wc,
                write_token_provider=tok_prov,
            )
            assert r2.block.is_error is False

    assert minted_tokens == ["wtok_1", "wtok_2"]
    assert seen_write_tokens == ["wtok_1", "wtok_2"]


@pytest.mark.asyncio
async def test_sources_channel_mismatch_omits_empty_url_httpx_warning_and_worker_aclose(
    caplog: pytest.LogCaptureFixture,
) -> None:
    import httpx
    from agent_runtime.worker import AgentRuntimeWorker

    # 1. Source from a different channel than default_channel_id must NOT inherit channel_name and omits empty url.
    delivery = {
        "trigger": {"id": "trg_x", "kind": "channel_activity", "channel_id": "ch_default"},
        "context": {
            "channel_id": "ch_default",
            "channel_name": "engineering",
            "messages": [
                {"id": "msg_1", "channel_id": "ch_other", "author_id": "act_alice", "body": "Cross-channel"},
            ],
        },
    }
    sources = build_trigger_sources(
        delivery,
        PUBLIC_URL,
        workspace_slug="acme",
        actors_by_id={"act_alice": {"id": "act_alice", "handle": "alice"}},
    )
    assert sources == [{"kind": "awen-message", "label": "ch_other — @alice"}]
    assert "url" not in sources[0]

    # 2. httpx.HTTPError logs a warning (no traceback) and returns write_http_error.
    def _raise_connect(request: httpx.Request) -> httpx.Response:
        raise httpx.ConnectError("connection refused", request=request)

    class StaticTokAwen:
        async def request_write_token(self, agent_id: str, trigger_id: str, scope: str) -> dict[str, Any]:
            return {"token": "tok_1", "expires_at": int(time.time()) + 300}

    with caplog.at_level(logging.WARNING, logger="awen.agent_runtime.write_tools"):
        async with httpx.AsyncClient(transport=httpx.MockTransport(_raise_connect)) as write_http:
            wc = WriteClient("https://write.example.com", http_client=write_http)
            tok_prov = WriteTokenProvider(StaticTokAwen())
            async with AwenClient("http://127.0.0.1:1", RUNTIME_SECRET) as awen_client:
                res = await execute_tool_call(
                    client=awen_client,
                    agent_id="agt_1",
                    workspace_id="ws_1",
                    trigger_id="trg_net",
                    trigger_channel_id="ch_1",
                    trigger_thread_root_id="msg_1",
                    send_mode="direct",
                    allowed_tools=frozenset({"read_page"}),
                    tool_use=ToolUseBlock(id="tu_net", name="read_page", input={"document_id": "doc_1"}),
                    write_client=wc,
                    write_token_provider=tok_prov,
                )
    assert res.block.is_error is True
    assert json.loads(res.block.content)["code"] == "write_http_error"
    assert any(rec.levelno == logging.WARNING and rec.exc_info is None for rec in caplog.records)

    # 3. AgentRuntimeWorker.aclose closes write_client and client even if providers.aclose fails.
    closed: list[str] = []

    class BoomProviders:
        async def aclose(self) -> None:
            closed.append("providers")
            raise RuntimeError("providers boom")

    class TrackClient:
        def __init__(self, label: str) -> None:
            self.label = label

        async def aclose(self) -> None:
            closed.append(self.label)

    cfg = RuntimeConfig(awen_url="http://127.0.0.1:8080", write_url="https://write.example.com", runtime_secret="sec")
    worker = AgentRuntimeWorker(cfg, providers=BoomProviders())  # type: ignore[arg-type]
    worker.write_client = TrackClient("write_client")  # type: ignore[assignment]
    worker._owns_write_client = True
    worker.client = TrackClient("awen_client")  # type: ignore[assignment]
    worker._owns_client = True

    with pytest.raises(RuntimeError, match="providers boom"):
        await worker.aclose()
    assert closed == ["providers", "write_client", "awen_client"]
