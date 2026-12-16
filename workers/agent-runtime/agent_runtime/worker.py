"""Long-polling multi-agent supervisor worker with bounded asyncio concurrency."""

from __future__ import annotations

import argparse
import asyncio
from collections import deque
import logging
import signal
import sys
from typing import Any

from .awen_client import AwenAPIError, AwenClient
from .config import RuntimeConfig
from .providers import ProviderRegistry
from .runner import ChannelRateLimiter, TurnResult, handle_trigger
from .write_client import WriteClient, WriteTokenProvider

logger = logging.getLogger("awen.agent_runtime.worker")


class AgentRuntimeWorker:
    """Discovers active hosted enabled agents and long-polls their trigger inboxes concurrently."""

    def __init__(
        self,
        config: RuntimeConfig,
        *,
        client: AwenClient | None = None,
        providers: ProviderRegistry | None = None,
        write_client: WriteClient | None = None,
        write_token_provider: WriteTokenProvider | None = None,
        max_completed_turns: int = 200,
    ) -> None:
        self.config = config
        self._owns_client = client is None
        self.client = client or AwenClient(
            config.awen_url,
            config.runtime_secret,
            workspace_id=config.workspace_id,
        )
        self.providers = providers or ProviderRegistry(config)
        self._owns_write_client = write_client is None and bool(config.write_url)
        self.write_client = write_client or (WriteClient(config.write_url) if config.write_url else None)
        self.write_token_provider = write_token_provider or WriteTokenProvider(self.client)
        self._semaphore = asyncio.Semaphore(config.concurrency)
        self._rate_limiter = ChannelRateLimiter(config.channel_rate_limit_per_min)
        self._stop_event = asyncio.Event()
        self._poll_tasks: dict[str, asyncio.Task[None]] = {}
        self._actors: dict[str, dict[str, Any]] = {}
        self._in_flight: set[asyncio.Task[TurnResult]] = set()
        self.completed_turns: deque[TurnResult] = deque(maxlen=max(0, max_completed_turns))

    def request_stop(self) -> None:
        self._stop_event.set()

    async def aclose(self) -> None:
        self.request_stop()
        for task in list(self._poll_tasks.values()):
            task.cancel()
        if self._poll_tasks:
            await asyncio.gather(*self._poll_tasks.values(), return_exceptions=True)
        self._poll_tasks.clear()

        if self._in_flight:
            await asyncio.gather(*list(self._in_flight), return_exceptions=True)
            self._in_flight.clear()

        try:
            await self.providers.aclose()
        finally:
            try:
                if self._owns_write_client and self.write_client is not None:
                    await self.write_client.aclose()
            finally:
                if self._owns_client:
                    await self.client.aclose()

    async def sync_agents_once(self) -> set[str]:
        """Refresh the list of active hosted enabled agents and reconcile poll tasks."""
        entries = await self.client.list_runtime_agents(workspace_id=self.config.workspace_id)
        desired: dict[str, dict[str, Any]] = {}
        for entry in entries:
            actor = entry.get("actor") or {}
            aid = str(actor.get("id") or "")
            if aid:
                desired[aid] = actor

        # Update cached actor metadata and launch pollers for newly discovered agents.
        for aid, actor in desired.items():
            self._actors[aid] = actor
            existing = self._poll_tasks.get(aid)
            if existing is None or existing.done():
                logger.info(
                    "Starting trigger poller for agent @%s (%s)",
                    actor.get("handle", ""),
                    aid,
                )
                self._poll_tasks[aid] = asyncio.create_task(
                    self._poll_agent_loop(aid),
                    name=f"poll-{aid}",
                )

        # Stop pollers for agents that were paused, switched to external, or revoked.
        for aid in list(self._poll_tasks.keys()):
            if aid not in desired:
                logger.info("Stopping trigger poller for inactive/paused agent %s", aid)
                task = self._poll_tasks.pop(aid)
                task.cancel()
                self._actors.pop(aid, None)

        return set(desired.keys())

    async def _poll_agent_loop(self, agent_id: str) -> None:
        backoff = 0.5
        while not self._stop_event.is_set():
            # Acquire a concurrency slot BEFORE polling so triggers are never
            # claimed server-side while all worker slots are saturated.
            await self._semaphore.acquire()
            handed_off = False
            sleep_backoff: float | None = None
            try:
                if self._stop_event.is_set():
                    return
                delivery = await self.client.poll_trigger(
                    agent_id,
                    wait_secs=self.config.poll_wait_secs,
                )
                backoff = 0.5
                if delivery and delivery.get("trigger"):
                    actor = self._actors.get(agent_id, {"id": agent_id})
                    task = asyncio.create_task(
                        self._run_bounded_turn(actor, delivery),
                        name=f"turn-{delivery['trigger'].get('id', '')}",
                    )
                    self._in_flight.add(task)
                    task.add_done_callback(self._in_flight.discard)
                    handed_off = True
            except asyncio.CancelledError:
                raise
            except AwenAPIError as exc:
                if exc.status_code in (401, 403):
                    logger.warning(
                        "Poller for agent %s received HTTP %d (%s); stopping poller",
                        agent_id,
                        exc.status_code,
                        exc.message,
                    )
                    return
                logger.warning("Poll error for agent %s: %s", agent_id, exc)
                sleep_backoff = backoff
                backoff = min(backoff * 2.0, 15.0)
            except Exception as exc:
                logger.warning("Unexpected poll error for agent %s: %s", agent_id, exc)
                sleep_backoff = backoff
                backoff = min(backoff * 2.0, 15.0)
            finally:
                if not handed_off:
                    self._semaphore.release()

            if sleep_backoff is not None:
                await self._sleep_or_stop(sleep_backoff)

    async def _run_bounded_turn(self, actor: dict[str, Any], delivery: dict[str, Any]) -> TurnResult:
        try:
            res = await handle_trigger(
                client=self.client,
                providers=self.providers,
                config=self.config,
                actor=actor,
                delivery=delivery,
                rate_limiter=self._rate_limiter,
                write_client=self.write_client,
                write_token_provider=self.write_token_provider,
            )
            self.completed_turns.append(res)
            return res
        finally:
            self._semaphore.release()

    async def _sleep_or_stop(self, seconds: float) -> None:
        try:
            await asyncio.wait_for(self._stop_event.wait(), timeout=seconds)
        except asyncio.TimeoutError:
            pass

    async def run(self) -> None:
        """Run discovery + per-agent long-pollers until `request_stop()` is called."""
        logger.info(
            "Starting Awen hosted agent runtime url=%s default_model=%s concurrency=%d poll_wait=%ds",
            self.config.awen_url,
            self.config.default_model,
            self.config.concurrency,
            self.config.poll_wait_secs,
        )
        try:
            while not self._stop_event.is_set():
                try:
                    await self.sync_agents_once()
                except Exception as exc:
                    logger.warning("Agent discovery failed: %s", exc)
                await self._sleep_or_stop(self.config.discovery_interval_secs)
        finally:
            await self.aclose()


def _configure_logging(level: str) -> None:
    logging.basicConfig(
        level=getattr(logging, level.upper(), logging.INFO),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    # Clamp HTTP wire loggers so DEBUG never leaks Authorization / runtime secret headers.
    for noisy in ("httpx", "httpcore", "httpx2", "httpcore2"):
        logging.getLogger(noisy).setLevel(logging.WARNING)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Awen hosted AI agent runtime worker")
    parser.add_argument("--awen-url", default="", help="Override AWEN_URL")
    parser.add_argument("--workspace-id", default="", help="Optional workspace ID filter")
    parser.add_argument("--default-model", default="", help="Override AWEN_DEFAULT_MODEL")
    parser.add_argument("--concurrency", type=int, default=0, help="Override AWEN_RUNTIME_CONCURRENCY")
    parser.add_argument("--poll-wait", type=int, default=-1, help="Override AWEN_RUNTIME_POLL_WAIT")
    args = parser.parse_args(argv)

    cfg = RuntimeConfig.from_env()
    updates: dict[str, Any] = {}
    if args.awen_url:
        updates["awen_url"] = args.awen_url.rstrip("/")
    if args.workspace_id:
        updates["workspace_id"] = args.workspace_id
    if args.default_model:
        updates["default_model"] = args.default_model
    if args.concurrency > 0:
        updates["concurrency"] = args.concurrency
    if args.poll_wait >= 0:
        updates["poll_wait_secs"] = max(0, min(60, args.poll_wait))
    if updates:
        cfg = RuntimeConfig(**{**cfg.__dict__, **updates})

    if not cfg.runtime_secret:
        print("Error: AWEN_RUNTIME_SECRET is required", file=sys.stderr)
        return 1

    _configure_logging(cfg.log_level)

    async def _run() -> None:
        worker = AgentRuntimeWorker(cfg)
        loop = asyncio.get_running_loop()
        for sig in (signal.SIGINT, signal.SIGTERM):
            try:
                loop.add_signal_handler(sig, worker.request_stop)
            except NotImplementedError:
                pass
        await worker.run()

    asyncio.run(_run())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
