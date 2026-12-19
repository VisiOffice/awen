"""Async HTTP client for awen-server using runtime secret + X-Awen-Act-As impersonation."""

from __future__ import annotations

from typing import Any
from urllib.parse import quote

import httpx


class AwenAPIError(Exception):
    """Raised when awen-server returns a non-2xx HTTP status."""

    def __init__(
        self,
        status_code: int,
        message: str,
        method: str = "",
        path: str = "",
        *,
        code: str = "",
        admin_notice: bool = False,
    ) -> None:
        self.status_code = status_code
        self.message = message
        self.method = method
        self.path = path
        self.code = code
        self.admin_notice = bool(admin_notice)
        super().__init__(f"Awen API {method} {path} failed ({status_code}): {message}")


class AwenClient:
    """Thin async wrapper around Awen v1 REST endpoints for the hosted runtime."""

    def __init__(
        self,
        base_url: str,
        runtime_secret: str,
        *,
        workspace_id: str = "",
        http_client: httpx.AsyncClient | None = None,
        timeout: float = 15.0,
    ) -> None:
        self._base_url = base_url.rstrip("/")
        self._runtime_secret = runtime_secret
        self._workspace_id = workspace_id.strip()
        self._owns_client = http_client is None
        self._client = http_client or httpx.AsyncClient(base_url=self._base_url, timeout=timeout)
        self._workspace_slugs: dict[str, str] = {}

    async def aclose(self) -> None:
        if self._owns_client:
            await self._client.aclose()

    async def __aenter__(self) -> AwenClient:
        return self

    async def __aexit__(self, *args: Any) -> None:
        await self.aclose()

    def _headers(self, act_as: str | None = None) -> dict[str, str]:
        hdrs = {
            "Authorization": f"Bearer {self._runtime_secret}",
            "Content-Type": "application/json",
        }
        if act_as:
            hdrs["X-Awen-Act-As"] = act_as
            if self._workspace_id:
                hdrs["X-Awen-Workspace"] = self._workspace_id
        return hdrs

    async def _request(
        self,
        method: str,
        path: str,
        *,
        act_as: str | None = None,
        params: dict[str, Any] | None = None,
        json_body: dict[str, Any] | None = None,
        timeout: float | None = None,
    ) -> Any:
        url = path if self._owns_client else f"{self._base_url}{path}"
        kwargs: dict[str, Any] = {
            "headers": self._headers(act_as),
            "params": params,
        }
        if json_body is not None:
            kwargs["json"] = json_body
        if timeout is not None:
            kwargs["timeout"] = timeout

        resp = await self._client.request(method, url, **kwargs)
        if resp.status_code >= 400:
            err_msg = resp.text
            err_code = ""
            admin_notice = False
            try:
                parsed = resp.json()
                if isinstance(parsed, dict):
                    raw_err = parsed.get("error")
                    if isinstance(raw_err, dict):
                        if isinstance(raw_err.get("message"), str) and raw_err["message"].strip():
                            err_msg = raw_err["message"].strip()
                        if isinstance(raw_err.get("code"), str) and raw_err["code"].strip():
                            err_code = raw_err["code"].strip()
                    elif raw_err is not None:
                        err_msg = str(raw_err)
                    raw_msg = parsed.get("message")
                    if isinstance(raw_msg, str) and raw_msg.strip():
                        err_msg = raw_msg.strip()
                    raw_code = parsed.get("code")
                    if isinstance(raw_code, str) and raw_code.strip():
                        err_code = raw_code.strip()
                    if isinstance(parsed.get("admin_notice"), bool):
                        admin_notice = parsed["admin_notice"]
            except Exception:
                pass
            raise AwenAPIError(
                resp.status_code,
                err_msg,
                method=method,
                path=path,
                code=err_code,
                admin_notice=admin_notice,
            )
        if not resp.content:
            return {}
        return resp.json()

    # --- Runtime discovery (no X-Awen-Act-As) ---

    async def list_runtime_agents(self, workspace_id: str = "") -> list[dict[str, Any]]:
        params = {"workspace_id": workspace_id} if workspace_id else None
        data = await self._request("GET", "/v1/runtime/agents", params=params)
        return list(data.get("agents") or [])

    # --- Agent-impersonated endpoints ---

    async def poll_trigger(self, agent_id: str, *, wait_secs: int = 30) -> dict[str, Any]:
        clamped = max(0, min(60, int(wait_secs)))
        read_timeout = float(clamped) + 15.0
        return await self._request(
            "GET",
            "/v1/agents/me/triggers",
            act_as=agent_id,
            params={"wait": clamped},
            timeout=read_timeout,
        )

    async def ack_trigger(self, agent_id: str, trigger_id: str, result: str) -> dict[str, Any]:
        return await self._request(
            "POST",
            f"/v1/agents/me/triggers/{trigger_id}/ack",
            act_as=agent_id,
            json_body={"result": result},
        )

    async def get_profile(self, agent_id: str) -> dict[str, Any]:
        return await self._request("GET", "/v1/agents/me/profile", act_as=agent_id)

    async def get_me(self, agent_id: str) -> dict[str, Any]:
        return await self._request("GET", "/v1/me", act_as=agent_id)

    async def list_actors(self, agent_id: str, workspace_id: str) -> list[dict[str, Any]]:
        data = await self._request("GET", f"/v1/workspaces/{workspace_id}/actors", act_as=agent_id)
        return list(data.get("actors") or [])

    async def list_channels(self, agent_id: str, workspace_id: str) -> list[dict[str, Any]]:
        data = await self._request("GET", f"/v1/workspaces/{workspace_id}/channels", act_as=agent_id)
        return list(data.get("channels") or [])

    async def list_messages(
        self,
        agent_id: str,
        channel_id: str,
        *,
        thread_root_id: str = "",
        limit: int = 30,
        before_seq: int = 0,
    ) -> dict[str, Any]:
        params: dict[str, Any] = {"limit": max(1, min(200, int(limit)))}
        if thread_root_id:
            params["thread_root_id"] = thread_root_id
        if before_seq > 0:
            params["before_seq"] = before_seq
        return await self._request(
            "GET",
            f"/v1/channels/{channel_id}/messages",
            act_as=agent_id,
            params=params,
        )

    async def search(
        self,
        agent_id: str,
        workspace_id: str,
        query: str,
        *,
        channel_id: str = "",
    ) -> list[dict[str, Any]]:
        params: dict[str, Any] = {"q": query}
        if channel_id:
            params["channel_id"] = channel_id
        data = await self._request(
            "GET",
            f"/v1/workspaces/{workspace_id}/search",
            act_as=agent_id,
            params=params,
        )
        return list(data.get("hits") or [])

    async def post_message(
        self,
        agent_id: str,
        channel_id: str,
        body: str,
        *,
        thread_root_id: str = "",
        client_nonce: str = "",
        proactive: bool = False,
    ) -> dict[str, Any]:
        payload: dict[str, Any] = {"body": body}
        if thread_root_id:
            payload["thread_root_id"] = thread_root_id
        if client_nonce:
            payload["client_nonce"] = client_nonce
        if proactive:
            payload["proactive"] = True
        return await self._request(
            "POST",
            f"/v1/channels/{channel_id}/messages",
            act_as=agent_id,
            json_body=payload,
        )

    async def create_draft(
        self,
        agent_id: str,
        channel_id: str,
        body: str,
        *,
        thread_root_id: str = "",
        proactive: bool = False,
    ) -> dict[str, Any]:
        payload: dict[str, Any] = {"channel_id": channel_id, "body": body}
        if thread_root_id:
            payload["thread_root_id"] = thread_root_id
        if proactive:
            payload["proactive"] = True
        return await self._request(
            "POST",
            "/v1/agents/me/drafts",
            act_as=agent_id,
            json_body=payload,
        )

    async def create_suggestion(
        self,
        agent_id: str,
        channel_id: str,
        summary: str,
        proposed_action: str,
        *,
        thread_root_id: str = "",
    ) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "channel_id": channel_id,
            "summary": summary,
            "proposed_action": proposed_action,
        }
        if thread_root_id:
            payload["thread_root_id"] = thread_root_id
        return await self._request(
            "POST",
            "/v1/agents/me/suggestions",
            act_as=agent_id,
            json_body=payload,
        )

    async def get_channel_autonomy(self, agent_id: str, channel_id: str) -> dict[str, Any]:
        return await self._request(
            "GET",
            f"/v1/agents/me/channels/{channel_id}/autonomy",
            act_as=agent_id,
        )

    async def add_reaction(self, agent_id: str, message_id: str, emoji: str) -> dict[str, Any]:
        return await self._request(
            "POST",
            f"/v1/messages/{message_id}/reactions",
            act_as=agent_id,
            json_body={"emoji": emoji},
        )

    async def set_status(
        self,
        agent_id: str,
        channel_id: str,
        state: str,
        *,
        detail: str = "",
        thread_root_id: str = "",
    ) -> dict[str, Any]:
        payload: dict[str, Any] = {"channel_id": channel_id, "state": state}
        if detail:
            payload["detail"] = detail[:200]
        if thread_root_id:
            payload["thread_root_id"] = thread_root_id
        return await self._request(
            "POST",
            "/v1/agents/me/status",
            act_as=agent_id,
            json_body=payload,
        )

    async def start_jam(self, agent_id: str, channel_id: str, *, title: str = "") -> dict[str, Any]:
        payload: dict[str, Any] = {}
        if title:
            payload["title"] = title
        return await self._request(
            "POST",
            f"/v1/channels/{channel_id}/jams",
            act_as=agent_id,
            json_body=payload,
        )

    async def get_jam_transcripts(self, agent_id: str, jam_id: str) -> list[dict[str, Any]]:
        encoded_jam_id = quote(jam_id, safe="")
        data = await self._request(
            "GET",
            f"/v1/jams/{encoded_jam_id}/transcripts",
            act_as=agent_id,
        )
        return list(data.get("transcripts") or [])

    async def request_write_token(
        self,
        agent_id: str,
        trigger_id: str,
        scope: str,
    ) -> dict[str, Any]:
        """Request a short-lived VisiWrite bearer token for `trigger_id` and `scope` (#81)."""
        return await self._request(
            "POST",
            "/v1/runtime/write-token",
            act_as=agent_id,
            json_body={"trigger_id": trigger_id, "scope": scope},
        )

    async def get_nightly_summary_config(self, workspace_id: str) -> dict[str, Any]:
        return await self._request("GET", f"/v1/runtime/workspaces/{workspace_id}/nightly-summary")

    async def get_public_activity(
        self,
        workspace_id: str,
        *,
        agent_id: str = "",
        since: int = 0,
        limit: int = 200,
    ) -> dict[str, Any]:
        params: dict[str, Any] = {"since": max(0, int(since)), "limit": max(1, min(500, int(limit)))}
        if agent_id:
            params["agent_id"] = agent_id
        return await self._request(
            "GET",
            f"/v1/runtime/workspaces/{workspace_id}/public-activity",
            params=params,
        )

    async def create_nightly_summary_run(
        self,
        workspace_id: str,
        *,
        agent_actor_id: str,
        trigger_id: str,
        cutoff_from: int,
        cutoff_to: int,
    ) -> dict[str, Any]:
        return await self._request(
            "POST",
            f"/v1/runtime/workspaces/{workspace_id}/nightly-summary/runs",
            json_body={
                "agent_actor_id": agent_actor_id,
                "trigger_id": trigger_id,
                "cutoff_from": int(cutoff_from),
                "cutoff_to": int(cutoff_to),
            },
        )

    async def update_nightly_summary_run(
        self,
        workspace_id: str,
        run_id: str,
        payload: dict[str, Any],
    ) -> dict[str, Any]:
        return await self._request(
            "PATCH",
            f"/v1/runtime/workspaces/{workspace_id}/nightly-summary/runs/{run_id}",
            json_body=payload,
        )
