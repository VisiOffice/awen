"""Async HTTP client for VisiWrite agent API and cached per-trigger token provider (#78)."""

from __future__ import annotations

import asyncio
from dataclasses import dataclass
from datetime import datetime, timezone
import logging
import time
from typing import Any, Callable, Protocol
from urllib.parse import quote

import httpx

logger = logging.getLogger("awen.agent_runtime.write_client")

VALID_WRITE_SCOPES: frozenset[str] = frozenset({"wiki:read", "wiki:write"})
DEFAULT_TOKEN_REFRESH_MARGIN_SECS = 15.0


class WriteTokenError(Exception):
    """Raised when obtaining a short-lived VisiWrite bearer token fails."""


class WriteAPIError(Exception):
    """Raised when VisiWrite returns a non-2xx HTTP status."""

    def __init__(
        self,
        status_code: int,
        message: str,
        *,
        code: str = "",
        details: dict[str, Any] | None = None,
        method: str = "",
        path: str = "",
    ) -> None:
        self.status_code = status_code
        self.code = code
        self.message = message
        self.details: dict[str, Any] = dict(details) if isinstance(details, dict) else {}
        self.method = method
        self.path = path
        code_suffix = f" [{code}]" if code else ""
        super().__init__(f"VisiWrite API {method} {path} failed ({status_code}{code_suffix}): {message}")


class WriteTokenRequester(Protocol):
    """Minimal protocol satisfied by `AwenClient` for requesting Write tokens."""

    async def request_write_token(
        self,
        agent_id: str,
        trigger_id: str,
        scope: str,
    ) -> dict[str, Any]: ...


@dataclass(frozen=True)
class _CachedToken:
    token: str
    expires_at: float

    def __repr__(self) -> str:
        return f"_CachedToken(token='<redacted>', expires_at={self.expires_at!r})"


def _parse_expires_at(data: dict[str, Any], now: float) -> float:
    """Parse `expires_at` (Unix seconds, Unix ms, or ISO-8601) or `expires_in` from token response."""
    raw = data.get("expires_at")
    if isinstance(raw, (int, float)) and not isinstance(raw, bool):
        val = float(raw)
        # Guard against millisecond epochs just in case.
        if val > 1e12:
            val /= 1000.0
        return val
    if isinstance(raw, str):
        text = raw.strip()
        if text:
            try:
                val = float(text)
                if val > 1e12:
                    val /= 1000.0
                return val
            except ValueError:
                pass
            try:
                iso = text[:-1] + "+00:00" if text.endswith("Z") else text
                dt = datetime.fromisoformat(iso)
                if dt.tzinfo is None:
                    dt = dt.replace(tzinfo=timezone.utc)
                return dt.timestamp()
            except ValueError as exc:
                raise WriteTokenError(f"Unparseable expires_at value from write-token endpoint: {raw!r}") from exc

    expires_in = data.get("expires_in")
    if isinstance(expires_in, (int, float)) and not isinstance(expires_in, bool):
        return now + max(0.0, float(expires_in))

    raise WriteTokenError("write-token response missing valid expires_at")


class WriteTokenProvider:
    """Requests and caches short-lived VisiWrite tokens per `(agent_id, trigger_id, scope)`.

    Tokens are refreshed shortly before `expires_at` and are NEVER logged.
    """

    def __init__(
        self,
        awen_client: WriteTokenRequester,
        *,
        refresh_margin_secs: float = DEFAULT_TOKEN_REFRESH_MARGIN_SECS,
        clock: Callable[[], float] | None = None,
        max_cache_entries: int = 512,
    ) -> None:
        self._awen_client = awen_client
        self._refresh_margin_secs = max(0.0, float(refresh_margin_secs))
        self._clock = clock or time.time
        self._max_cache_entries = max(16, int(max_cache_entries))
        self._cache: dict[tuple[str, str, str], _CachedToken] = {}
        self._locks: dict[tuple[str, str, str], asyncio.Lock] = {}

    def _is_fresh(self, entry: _CachedToken, now: float) -> bool:
        return now + self._refresh_margin_secs < entry.expires_at

    def _prune_expired(self, now: float) -> None:
        expired = [k for k, v in self._cache.items() if not self._is_fresh(v, now)]
        for k in expired:
            self._cache.pop(k, None)
            lock = self._locks.get(k)
            if lock is not None and not lock.locked():
                self._locks.pop(k, None)

        if len(self._cache) > self._max_cache_entries:
            # Drop earliest-expiring entries first.
            overflow = len(self._cache) - self._max_cache_entries
            by_exp = sorted(self._cache.items(), key=lambda kv: kv[1].expires_at)
            for k, _ in by_exp[:overflow]:
                self._cache.pop(k, None)
                lock = self._locks.get(k)
                if lock is not None and not lock.locked():
                    self._locks.pop(k, None)

    async def get_token(self, agent_id: str, trigger_id: str, scope: str) -> str:
        """Return a valid bearer token for `(agent_id, trigger_id, scope)`."""
        if scope not in VALID_WRITE_SCOPES:
            raise ValueError(f"Unsupported VisiWrite token scope: {scope!r}")
        if not agent_id or not trigger_id:
            raise WriteTokenError("agent_id and trigger_id are required to request a VisiWrite token")

        key = (agent_id, trigger_id, scope)
        now = float(self._clock())
        cached = self._cache.get(key)
        if cached is not None and self._is_fresh(cached, now):
            return cached.token

        lock = self._locks.setdefault(key, asyncio.Lock())
        async with lock:
            now = float(self._clock())
            cached = self._cache.get(key)
            if cached is not None and self._is_fresh(cached, now):
                return cached.token

            logger.debug(
                "Requesting VisiWrite token agent_id=%s trigger_id=%s scope=%s",
                agent_id,
                trigger_id,
                scope,
            )
            data = await self._awen_client.request_write_token(agent_id, trigger_id, scope)
            if not isinstance(data, dict):
                raise WriteTokenError("Unexpected non-object response from write-token endpoint")

            token = str(data.get("token") or "").strip()
            if not token:
                raise WriteTokenError("write-token endpoint returned an empty token")

            expires_at = _parse_expires_at(data, now)
            self._prune_expired(now)
            self._cache[key] = _CachedToken(token=token, expires_at=expires_at)
            return token

    def invalidate_trigger(self, agent_id: str, trigger_id: str) -> None:
        """Remove cached tokens for a completed trigger."""
        for scope in VALID_WRITE_SCOPES:
            key = (agent_id, trigger_id, scope)
            self._cache.pop(key, None)
            lock = self._locks.get(key)
            if lock is not None and not lock.locked():
                self._locks.pop(key, None)


def _extract_write_error(resp: httpx.Response) -> tuple[str, str, dict[str, Any]]:
    """Extract `(code, message, details)` from a VisiWrite error response."""
    code = ""
    message = resp.text
    details: dict[str, Any] = {}
    try:
        parsed = resp.json()
    except Exception:
        return code, message, details

    if not isinstance(parsed, dict):
        return code, message, details

    details = parsed
    raw_code = parsed.get("code")
    if isinstance(raw_code, str) and raw_code.strip():
        code = raw_code.strip()

    raw_err = parsed.get("error")
    if isinstance(raw_err, dict):
        if not code and isinstance(raw_err.get("code"), str):
            code = raw_err["code"].strip()
        if isinstance(raw_err.get("message"), str) and raw_err["message"].strip():
            message = raw_err["message"].strip()
    elif isinstance(raw_err, str) and raw_err.strip():
        if not code and raw_err.strip() in (
            "stale_revision",
            "no_match",
            "multiple_matches",
            "not_permitted",
            "human_edited",
        ):
            code = raw_err.strip()
        message = raw_err.strip()

    raw_msg = parsed.get("message")
    if isinstance(raw_msg, str) and raw_msg.strip():
        message = raw_msg.strip()

    return code, message, details


class WriteClient:
    """Thin async HTTP client for the VisiWrite Agent API (takes a bearer token per call)."""

    def __init__(
        self,
        base_url: str,
        *,
        http_client: httpx.AsyncClient | None = None,
        timeout: float = 15.0,
    ) -> None:
        self._base_url = base_url.strip().rstrip("/")
        self._owns_client = http_client is None
        self._client = http_client or httpx.AsyncClient(base_url=self._base_url or "http://invalid.local", timeout=timeout)

    @property
    def base_url(self) -> str:
        return self._base_url

    async def aclose(self) -> None:
        if self._owns_client:
            await self._client.aclose()

    async def __aenter__(self) -> WriteClient:
        return self

    async def __aexit__(self, *args: Any) -> None:
        await self.aclose()

    async def _request(
        self,
        method: str,
        path: str,
        *,
        token: str,
        params: dict[str, Any] | None = None,
        json_body: dict[str, Any] | None = None,
    ) -> Any:
        if not self._base_url:
            raise WriteAPIError(0, "AWEN_WRITE_URL is not configured", code="not_configured", method=method, path=path)
        if not token:
            raise WriteTokenError("Missing VisiWrite bearer token")

        url = path if self._owns_client else f"{self._base_url}{path}"
        headers = {
            "Authorization": f"Bearer {token}",
            "Accept": "application/json",
        }
        kwargs: dict[str, Any] = {
            "headers": headers,
            "params": params,
        }
        if json_body is not None:
            headers["Content-Type"] = "application/json"
            kwargs["json"] = json_body

        resp = await self._client.request(method, url, **kwargs)
        if resp.status_code >= 400:
            code, err_msg, details = _extract_write_error(resp)
            raise WriteAPIError(
                resp.status_code,
                err_msg,
                code=code,
                details=details,
                method=method,
                path=path,
            )
        if not resp.content:
            return {}
        return resp.json()

    async def search_pages(
        self,
        token: str,
        query: str,
        *,
        folder: str = "",
        limit: int = 10,
    ) -> dict[str, Any]:
        """`GET /api/wiki/search?q=...` — searches wiki pages, returning summaries first."""
        params: dict[str, Any] = {"q": query}
        if folder:
            params["folder"] = folder
        if limit > 0:
            params["limit"] = max(1, min(50, int(limit)))
        data = await self._request("GET", "/api/wiki/search", token=token, params=params)
        if isinstance(data, list):
            return {"results": data}
        if isinstance(data, dict):
            return data
        return {"results": []}

    async def read_page(self, token: str, document_id: str) -> dict[str, Any]:
        """`GET /api/documents/{id}/blocks` — returns Markdown blocks with IDs and revisions."""
        doc_path = quote(document_id, safe="")
        data = await self._request("GET", f"/api/documents/{doc_path}/blocks", token=token)
        return data if isinstance(data, dict) else {"blocks": []}

    async def edit_page(
        self,
        token: str,
        document_id: str,
        operations: list[dict[str, Any]],
        *,
        sources: list[dict[str, str]] | None = None,
        summary: str = "",
    ) -> dict[str, Any]:
        """`POST /api/documents/{id}/agent/edit` — apply revision-checked agent operations."""
        doc_path = quote(document_id, safe="")
        payload: dict[str, Any] = {
            "operations": operations,
            "sources": list(sources or []),
        }
        if summary:
            payload["summary"] = summary
        data = await self._request(
            "POST",
            f"/api/documents/{doc_path}/agent/edit",
            token=token,
            json_body=payload,
        )
        return data if isinstance(data, dict) else {}

    async def create_page(
        self,
        token: str,
        *,
        title: str,
        markdown: str,
        folder: str = "",
        summary: str = "",
        idempotency_key: str = "",
        sources: list[dict[str, str]] | None = None,
    ) -> dict[str, Any]:
        """`POST /api/wiki/pages` — create a new wiki page with idempotency key and sources."""
        payload: dict[str, Any] = {
            "title": title,
            "markdown": markdown,
            "sources": list(sources or []),
        }
        if folder:
            payload["folder"] = folder
        if summary:
            payload["summary"] = summary
        if idempotency_key:
            payload["idempotency_key"] = idempotency_key
        data = await self._request(
            "POST",
            "/api/wiki/pages",
            token=token,
            json_body=payload,
        )
        return data if isinstance(data, dict) else {}

    async def page_history(
        self,
        token: str,
        document_id: str,
        *,
        limit: int = 20,
    ) -> dict[str, Any]:
        """`GET /api/documents/{id}/history` — list recent transactions on a page."""
        doc_path = quote(document_id, safe="")
        params: dict[str, Any] = {"limit": max(1, min(50, int(limit)))}
        data = await self._request(
            "GET",
            f"/api/documents/{doc_path}/history",
            token=token,
            params=params,
        )
        if isinstance(data, list):
            return {"transactions": data}
        return data if isinstance(data, dict) else {"transactions": []}

    async def undo_page_change(
        self,
        token: str,
        document_id: str,
        transaction_id: str,
        *,
        sources: list[dict[str, str]] | None = None,
    ) -> dict[str, Any]:
        """`POST /api/documents/{id}/undo` — undo one of the agent's own transactions."""
        doc_path = quote(document_id, safe="")
        payload: dict[str, Any] = {
            "transaction_id": transaction_id,
            "sources": list(sources or []),
        }
        data = await self._request(
            "POST",
            f"/api/documents/{doc_path}/undo",
            token=token,
            json_body=payload,
        )
        return data if isinstance(data, dict) else {}
