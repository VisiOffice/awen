"""Async HTTP client for Awen runtime Sync/STT endpoints."""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any

import httpx


class AwenAPIError(RuntimeError):
    """Raised when awen-server returns an HTTP error status."""

    def __init__(self, status_code: int, message: str, path: str = "") -> None:
        self.status_code = status_code
        self.message = message
        self.path = path
        super().__init__(f"Awen API {status_code} ({path}): {message}")


@dataclass(slots=True)
class SyncInfo:
    id: str
    workspace_id: str
    channel_id: str
    livekit_room: str
    title: str
    status: str
    started_by: str
    started_at: int
    transcribing: bool = False

    @classmethod
    def from_dict(cls, d: dict[str, Any]) -> SyncInfo:
        return cls(
            id=str(d["id"]),
            workspace_id=str(d["workspace_id"]),
            channel_id=str(d["channel_id"]),
            livekit_room=str(d["livekit_room"]),
            title=str(d.get("title", "")),
            status=str(d.get("status", "active")),
            started_by=str(d.get("started_by", "")),
            started_at=int(d.get("started_at", 0)),
            transcribing=bool(d.get("transcribing", False)),
        )


@dataclass(slots=True)
class SubscriberTokenInfo:
    jam: SyncInfo
    livekit_url: str
    token: str = field(repr=False)
    identity: str


class AwenRuntimeClient:
    """Authenticates with `AWEN_RUNTIME_SECRET` (no `X-Awen-Act-As`) for Sync STT operations."""

    def __init__(
        self,
        base_url: str,
        runtime_secret: str,
        *,
        timeout: float = 15.0,
        transport: httpx.AsyncBaseTransport | None = None,
    ) -> None:
        self.base_url = base_url.rstrip("/")
        self.runtime_secret = runtime_secret
        self._http = httpx.AsyncClient(
            base_url=self.base_url,
            timeout=timeout,
            transport=transport,
        )

    async def aclose(self) -> None:
        await self._http.aclose()

    def _headers(self, workspace_id: str = "") -> dict[str, str]:
        hdrs = {
            "Authorization": f"Bearer {self.runtime_secret}",
            "Content-Type": "application/json",
        }
        if workspace_id:
            hdrs["X-Awen-Workspace"] = workspace_id
        return hdrs

    @staticmethod
    def _raise_for_error(resp: httpx.Response, path: str) -> None:
        if resp.status_code >= 400:
            msg = resp.text
            try:
                body = resp.json()
                if isinstance(body, dict) and "error" in body:
                    msg = str(body["error"])
            except Exception:
                pass
            raise AwenAPIError(resp.status_code, msg, path)

    async def list_active_syncs(self, workspace_id: str = "") -> list[SyncInfo]:
        path = "/v1/runtime/jams"
        params = {"workspace_id": workspace_id} if workspace_id else None
        resp = await self._http.get(path, params=params, headers=self._headers(workspace_id))
        self._raise_for_error(resp, path)
        data = resp.json()
        raw_jams = data.get("jams") or []
        return [SyncInfo.from_dict(item) for item in raw_jams]

    async def mint_subscriber_token(
        self,
        jam_id: str,
        *,
        workspace_id: str = "",
        identity: str = "",
        display_name: str = "Awen Transcription",
    ) -> SubscriberTokenInfo:
        path = f"/v1/runtime/jams/{jam_id}/token"
        payload: dict[str, Any] = {"display_name": display_name}
        if identity:
            payload["identity"] = identity
        resp = await self._http.post(path, json=payload, headers=self._headers(workspace_id))
        self._raise_for_error(resp, path)
        data = resp.json()
        return SubscriberTokenInfo(
            jam=SyncInfo.from_dict(data["jam"]),
            livekit_url=str(data["livekit_url"]),
            token=str(data["token"]),
            identity=str(data["identity"]),
        )

    async def set_transcribing(
        self,
        jam_id: str,
        transcribing: bool,
        *,
        workspace_id: str = "",
    ) -> SyncInfo:
        path = f"/v1/runtime/jams/{jam_id}/transcribing"
        resp = await self._http.post(
            path,
            json={"transcribing": bool(transcribing)},
            headers=self._headers(workspace_id),
        )
        self._raise_for_error(resp, path)
        return SyncInfo.from_dict(resp.json())

    async def post_transcript(
        self,
        jam_id: str,
        *,
        speaker_actor_id: str,
        speaker_label: str,
        text: str,
        start_ms: int,
        end_ms: int,
        is_final: bool,
        workspace_id: str = "",
    ) -> dict[str, Any]:
        path = f"/v1/jams/{jam_id}/transcripts"
        payload = {
            "speaker_actor_id": speaker_actor_id,
            "speaker_label": speaker_label,
            "text": text,
            "start_ms": int(start_ms),
            "end_ms": int(end_ms),
            "is_final": bool(is_final),
        }
        resp = await self._http.post(path, json=payload, headers=self._headers(workspace_id))
        self._raise_for_error(resp, path)
        return dict(resp.json())
