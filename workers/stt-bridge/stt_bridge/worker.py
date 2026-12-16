"""Multi-Sync STT bridge supervisor with active Sync discovery and bounded concurrency."""

from __future__ import annotations

import argparse
import asyncio
from collections import deque
import logging
import signal
import sys
import time

from .audio import AudioSourceFactory
from .awen_client import AwenAPIError, AwenRuntimeClient, SyncInfo
from .config import BridgeConfig
from .providers import StreamingSTTProvider, create_provider
from .session import SyncTranscriptionSession

logger = logging.getLogger("awen.stt_bridge.worker")


class STTBridgeWorker:
    """Discovers active Syncs from awen-server and runs bounded live transcription sessions."""

    def __init__(
        self,
        config: BridgeConfig,
        *,
        client: AwenRuntimeClient | None = None,
        provider: StreamingSTTProvider | None = None,
        audio_source_factory: AudioSourceFactory | None = None,
    ) -> None:
        self.config = config
        self._owns_client = client is None
        self.client = client or AwenRuntimeClient(config.awen_url, config.runtime_secret)
        self.provider = provider or create_provider(config)
        self._audio_source_factory = audio_source_factory
        self._stop_event = asyncio.Event()
        self._sessions: dict[str, SyncTranscriptionSession] = {}
        self._tasks: dict[str, asyncio.Task[None]] = {}
        self._empty_cooldowns: dict[str, float] = {}
        self.completed_sessions: deque[SyncTranscriptionSession] = deque(
            maxlen=max(1, config.max_completed_sessions)
        )

    def request_stop(self) -> None:
        self._stop_event.set()
        for sess in self._sessions.values():
            sess.request_stop()

    @property
    def active_sync_ids(self) -> set[str]:
        return {jid for jid, task in self._tasks.items() if not task.done()}

    async def reconcile_once(self) -> set[str]:
        """Polls active Syncs, launches sessions up to concurrency cap, tears down ended Syncs."""
        active_list = await self.client.list_active_syncs(workspace_id=self.config.workspace_id)
        desired: dict[str, SyncInfo] = {s.id: s for s in active_list if s.status == "active"}
        now = time.monotonic()

        # Clean up finished tasks first.
        for jid in list(self._tasks.keys()):
            if self._tasks[jid].done():
                self._tasks.pop(jid, None)
                sess = self._sessions.pop(jid, None)
                if sess is not None:
                    self.completed_sessions.append(sess)
                    if (
                        sess.ended_due_to_empty_room
                        and jid in desired
                        and self.config.empty_room_cooldown_secs > 0
                        and jid not in self._empty_cooldowns
                    ):
                        self._empty_cooldowns[jid] = now + self.config.empty_room_cooldown_secs

        # Clear empty-room cooldowns once expired or once the Sync has ended.
        for jid in list(self._empty_cooldowns.keys()):
            if jid not in desired or self._empty_cooldowns[jid] <= now:
                self._empty_cooldowns.pop(jid, None)

        # Tear down sessions for Syncs that have ended.
        ended_tasks: list[asyncio.Task[None]] = []
        for jid in list(self._tasks.keys()):
            if jid not in desired:
                logger.info("Sync %s ended; tearing down transcription session", jid)
                sess = self._sessions.pop(jid, None)
                if sess is not None:
                    sess.request_stop()
                    self.completed_sessions.append(sess)
                task = self._tasks.pop(jid)
                ended_tasks.append(task)

        if ended_tasks:
            try:
                await asyncio.wait_for(
                    asyncio.gather(*ended_tasks, return_exceptions=True),
                    timeout=max(0.01, self.config.teardown_timeout_secs),
                )
            except asyncio.TimeoutError:
                logger.warning(
                    "Timed out after %.1fs tearing down %d ended Sync session(s); cancelling",
                    self.config.teardown_timeout_secs,
                    len(ended_tasks),
                )
                for task in ended_tasks:
                    if not task.done():
                        task.cancel()

        # Start sessions for newly discovered active Syncs while respecting bounded concurrency.
        for jid, sync in desired.items():
            if jid in self._tasks:
                sess = self._sessions.get(jid)
                if sess is not None and sess.is_connected and not sync.transcribing:
                    await sess.ensure_transcribing_asserted()
                continue
            if jid in self._empty_cooldowns:
                continue
            if len(self._tasks) >= self.config.max_concurrent_syncs:
                logger.warning(
                    "Concurrency cap reached (%d/%d); deferring Sync %s",
                    len(self._tasks),
                    self.config.max_concurrent_syncs,
                    jid,
                )
                break
            logger.info(
                "Starting live transcription for Sync %s (room=%s, provider=%s)",
                sync.id,
                sync.livekit_room,
                self.provider.name,
            )
            sess = SyncTranscriptionSession(
                sync,
                config=self.config,
                client=self.client,
                provider=self.provider,
                audio_source_factory=self._audio_source_factory,
            )
            self._sessions[jid] = sess
            self._tasks[jid] = asyncio.create_task(
                self._run_session_wrapper(jid, sess),
                name=f"sync-session-{jid}",
            )

        return set(desired.keys())

    async def _run_session_wrapper(self, jam_id: str, sess: SyncTranscriptionSession) -> None:
        try:
            await sess.run()
        except asyncio.CancelledError:
            raise
        except Exception:
            logger.exception("Unhandled error in Sync %s transcription session", jam_id)
        finally:
            if sess.ended_due_to_empty_room and self.config.empty_room_cooldown_secs > 0:
                self._empty_cooldowns[jam_id] = time.monotonic() + self.config.empty_room_cooldown_secs

    async def run_forever(self) -> None:
        """Continuously discovers active Syncs and manages live transcription until stopped."""
        backoff = self.config.initial_backoff_secs
        while not self._stop_event.is_set():
            try:
                await self.reconcile_once()
                backoff = self.config.initial_backoff_secs
                await self._sleep_or_stop(self.config.poll_interval_secs)
            except asyncio.CancelledError:
                raise
            except AwenAPIError as exc:
                logger.warning("Failed to list active Syncs (HTTP %d): %s", exc.status_code, exc.message)
                await self._sleep_or_stop(backoff)
                backoff = min(backoff * 2.0, self.config.max_backoff_secs)
            except Exception as exc:
                logger.warning("Unexpected error polling active Syncs: %s", exc)
                await self._sleep_or_stop(backoff)
                backoff = min(backoff * 2.0, self.config.max_backoff_secs)

    async def aclose(self) -> None:
        self.request_stop()
        tasks = list(self._tasks.values())
        for jid, sess in list(self._sessions.items()):
            self.completed_sessions.append(sess)
            self._sessions.pop(jid, None)
        self._tasks.clear()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)
        if self._owns_client:
            await self.client.aclose()

    async def _sleep_or_stop(self, seconds: float) -> None:
        if seconds <= 0:
            return
        try:
            await asyncio.wait_for(self._stop_event.wait(), timeout=seconds)
        except asyncio.TimeoutError:
            pass


async def run_live_worker(config: BridgeConfig) -> int:
    if not config.runtime_secret:
        print("Error: --runtime-secret or AWEN_RUNTIME_SECRET is required for live mode", file=sys.stderr)
        return 1
    if config.stt_provider == "deepgram" and not config.deepgram_api_key:
        print("Error: DEEPGRAM_API_KEY is required when STT_PROVIDER=deepgram", file=sys.stderr)
        return 1

    worker = STTBridgeWorker(config)
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, worker.request_stop)
        except NotImplementedError:
            pass

    logger.info(
        "Awen live STT bridge started (awen=%s, provider=%s, concurrency=%d)",
        config.awen_url,
        config.stt_provider,
        config.max_concurrent_syncs,
    )
    try:
        await worker.run_forever()
    finally:
        await worker.aclose()
    return 0


def build_arg_parser() -> argparse.ArgumentParser:
    cfg = BridgeConfig.from_env()
    parser = argparse.ArgumentParser(description="Awen live STT transcription worker for Syncs")
    parser.add_argument("--awen-url", default=cfg.awen_url)
    parser.add_argument("--runtime-secret", default=cfg.runtime_secret)
    parser.add_argument("--workspace-id", default=cfg.workspace_id)
    parser.add_argument("--provider", default=cfg.stt_provider, choices=["deepgram", "fake", "faster-whisper"])
    parser.add_argument("--poll-interval", type=float, default=cfg.poll_interval_secs)
    parser.add_argument("--max-concurrent-syncs", type=int, default=cfg.max_concurrent_syncs)
    parser.add_argument("--no-interim", action="store_true", help="Disable ephemeral interim transcript broadcasts")
    parser.add_argument("--log-level", default="INFO")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_arg_parser().parse_args(argv)
    logging.basicConfig(
        level=getattr(logging, str(args.log_level).upper(), logging.INFO),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    cfg = BridgeConfig.from_env()
    cfg.awen_url = args.awen_url.rstrip("/")
    cfg.runtime_secret = args.runtime_secret
    cfg.workspace_id = args.workspace_id
    cfg.stt_provider = args.provider
    cfg.poll_interval_secs = args.poll_interval
    cfg.max_concurrent_syncs = max(1, args.max_concurrent_syncs)
    if args.no_interim:
        cfg.emit_interim = False
    return asyncio.run(run_live_worker(cfg))
