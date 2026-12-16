#!/usr/bin/env python3
"""End-to-end stdio MCP test driving `build/awen mcp` against `build/awen-server`.

Verifies:
1. MCP `initialize` with `clientInfo.name` records runtime client identity on the server
   (`GET /v1/agents/:id/profile` `client_name` and `GET /v1/workspaces/:ws/presence` `agent_clients`).
2. `tools/list` exposes `awen_wait_for_trigger`, `awen_ack_trigger`, `awen_reply`,
   `awen_set_status`, and `awen_create_draft` with loop guidance.
3. `awen_wait_for_trigger` returns a clear `no_trigger` result when the wait window expires.
4. While `awen_wait_for_trigger` is long-polling, `ping` responds immediately (non-blocking stdio).
5. A human `@mention` wakes the long-polling `awen_wait_for_trigger` and delivers the trigger + context.
6. Full loop: `awen_set_status` (working) -> `awen_reply` -> `awen_create_draft` ->
   `awen_set_status` (idle) -> `awen_ack_trigger` (done).
7. `notifications/cancelled` unblocks an in-flight `awen_wait_for_trigger` promptly.
8. Closing stdin (EOF) during a 30s `awen_wait_for_trigger` exits cleanly without blocking.
"""

import json
import os
import select
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request


ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SERVER_BIN = os.path.join(ROOT, "build", "awen-server")
CLI_BIN = os.path.join(ROOT, "build", "awen")


def find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def http_json(base_url: str, method: str, path: str, token: str = "", payload=None):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(base_url + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            raw = resp.read().decode("utf-8")
            return resp.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8")
        return e.code, json.loads(raw) if raw else {}


def wait_for_health(base_url: str, timeout: float = 5.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            st, body = http_json(base_url, "GET", "/v1/health")
            if st == 200 and body.get("ok"):
                return
        except Exception:
            pass
        time.sleep(0.05)
    raise RuntimeError(f"awen-server failed to become healthy at {base_url}")


class McpClient:
    def __init__(self, base_url: str, token: str, extra_env=None):
        env = os.environ.copy()
        env["AWEN_URL"] = base_url
        env["AWEN_TOKEN"] = token
        if extra_env:
            env.update(extra_env)
        self.proc = subprocess.Popen(
            [CLI_BIN, "mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
            env=env,
        )

    def send(self, obj: dict):
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(obj) + "\n")
        self.proc.stdin.flush()

    def recv(self, timeout: float = 5.0) -> dict:
        assert self.proc.stdout is not None
        fd = self.proc.stdout.fileno()
        ready, _, _ = select.select([fd], [], [], timeout)
        if not ready:
            raise TimeoutError(f"timed out waiting {timeout}s for MCP stdout line")
        line = self.proc.stdout.readline()
        if not line:
            raise EOFError("unexpected EOF from awen mcp stdout")
        return json.loads(line)

    def close_stdin(self):
        assert self.proc.stdin is not None
        if not self.proc.stdin.closed:
            self.proc.stdin.close()

    def terminate(self):
        try:
            self.close_stdin()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=2)


def main():
    if not os.path.exists(SERVER_BIN) or not os.path.exists(CLI_BIN):
        raise SystemExit(
            f"Missing binaries ({SERVER_BIN}, {CLI_BIN}). Build server and cli first."
        )

    port = find_free_port()
    base_url = f"http://127.0.0.1:{port}"
    srv_env = os.environ.copy()
    srv_env["AWEN_HOST"] = "127.0.0.1"
    srv_env["AWEN_PORT"] = str(port)
    srv_env.pop("AWEN_DATABASE_URL", None)

    srv_proc = subprocess.Popen(
        [SERVER_BIN],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=srv_env,
    )
    mcp = None
    try:
        wait_for_health(base_url)

        # 1. Bootstrap workspace + human owner
        st, boot = http_json(
            base_url,
            "POST",
            "/v1/auth/bootstrap",
            payload={
                "slug": "mcp-e2e",
                "workspace_name": "MCP E2E",
                "handle": "alice",
                "display_name": "Alice",
            },
        )
        assert st == 201, f"bootstrap failed: {st} {boot}"
        ws_id = boot["workspace"]["id"]
        human_token = boot["token"]
        st, chs = http_json(base_url, "GET", f"/v1/workspaces/{ws_id}/channels", token=human_token)
        assert st == 200 and len(chs["channels"]) > 0, f"list channels failed: {st} {chs}"
        general_ch_id = chs["channels"][0]["id"]

        # 2. Spawn external agent @builder and add it to #general
        st, spawned = http_json(
            base_url,
            "POST",
            f"/v1/workspaces/{ws_id}/agents",
            token=human_token,
            payload={
                "handle": "builder",
                "display_name": "Builder",
                "runtime": "external",
                "send_mode": "direct",
            },
        )
        assert st == 201, f"spawn agent failed: {st} {spawned}"
        agent_id = spawned["actor"]["id"]
        agent_token = spawned["token"]
        assert spawned["profile"]["runtime"] == "external"

        st, mem = http_json(
            base_url,
            "POST",
            f"/v1/channels/{general_ch_id}/members",
            token=human_token,
            payload={"actor_id": agent_id, "role": "member"},
        )
        assert st in (200, 201), f"add channel member failed: {st} {mem}"

        # 3. Launch `build/awen mcp` and send `initialize` with clientInfo.name
        mcp = McpClient(base_url, agent_token)
        mcp.send(
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {
                    "protocolVersion": "2024-11-05",
                    "capabilities": {},
                    "clientInfo": {"name": "Claude Code", "version": "1.0.0"},
                },
            }
        )
        init_resp = mcp.recv(timeout=5.0)
        assert init_resp["id"] == 1
        assert init_resp["result"]["serverInfo"]["name"] == "awen-mcp"

        # Runtime identity should be immediately recorded on profile + presence
        st, prof = http_json(base_url, "GET", f"/v1/agents/{agent_id}/profile", token=human_token)
        assert st == 200, f"get profile failed: {st} {prof}"
        assert prof.get("client_name") == "Claude Code", f"expected client_name='Claude Code', got {prof}"
        assert prof.get("runtime") == "external"

        st, pres = http_json(base_url, "GET", f"/v1/workspaces/{ws_id}/presence", token=human_token)
        assert st == 200, f"get presence failed: {st} {pres}"
        assert pres.get("agent_clients", {}).get(agent_id) == "Claude Code", f"unexpected presence: {pres}"

        mcp.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

        # 4. tools/list includes all trigger-loop tools with loop instructions
        mcp.send({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
        tools_resp = mcp.recv(timeout=5.0)
        assert tools_resp["id"] == 2
        tools = {t["name"]: t for t in tools_resp["result"]["tools"]}
        for required in (
            "awen_wait_for_trigger",
            "awen_ack_trigger",
            "awen_reply",
            "awen_set_status",
            "awen_create_draft",
        ):
            assert required in tools, f"missing MCP tool: {required}"
        wait_desc = tools["awen_wait_for_trigger"]["description"]
        assert "awen_ack_trigger" in wait_desc and "awen_set_status" in wait_desc, (
            f"wait tool description should explain loop: {wait_desc}"
        )

        # 5. awen_wait_for_trigger with empty inbox returns a clear no_trigger result
        mcp.send(
            {
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": {"name": "awen_wait_for_trigger", "arguments": {"wait_seconds": 1}},
            }
        )
        no_trig_resp = mcp.recv(timeout=5.0)
        assert no_trig_resp["id"] == 3
        assert no_trig_resp["result"]["isError"] is False
        no_trig_payload = json.loads(no_trig_resp["result"]["content"][0]["text"])
        assert no_trig_payload["status"] == "no_trigger"
        assert no_trig_payload["trigger"] is None

        # 6. Start a long-running awen_wait_for_trigger (15s); verify concurrent `ping` replies
        #    immediately and then a human @mention wakes the long-poll.
        mcp.send(
            {
                "jsonrpc": "2.0",
                "id": 10,
                "method": "tools/call",
                "params": {"name": "awen_wait_for_trigger", "arguments": {"wait_seconds": 15}},
            }
        )
        time.sleep(0.15)

        t0 = time.monotonic()
        mcp.send({"jsonrpc": "2.0", "id": 11, "method": "ping"})
        ping_resp = mcp.recv(timeout=2.0)
        ping_elapsed = time.monotonic() - t0
        assert ping_resp["id"] == 11 and ping_resp["result"] == {}, f"unexpected ping resp: {ping_resp}"
        assert ping_elapsed < 1.5, f"ping blocked on long-poll ({ping_elapsed:.2f}s)"

        # Human @mentions @builder in #general
        st, posted = http_json(
            base_url,
            "POST",
            f"/v1/channels/{general_ch_id}/messages",
            token=human_token,
            payload={"body": "Hey @builder can you verify the deployment?"},
        )
        assert st == 201, f"human post failed: {st} {posted}"
        mention_msg_id = posted["id"]

        trig_resp = mcp.recv(timeout=3.0)
        assert trig_resp["id"] == 10, f"expected trigger response id=10, got {trig_resp}"
        assert trig_resp["result"]["isError"] is False
        delivery = json.loads(trig_resp["result"]["content"][0]["text"])
        trigger = delivery["trigger"]
        ctx = delivery["context"]
        assert trigger["kind"] == "mention"
        assert trigger["channel_id"] == general_ch_id
        assert trigger["thread_root_id"] == mention_msg_id
        assert trigger["message_id"] == mention_msg_id
        assert ctx["message"]["body"] == "Hey @builder can you verify the deployment?"
        assert ctx["author"]["handle"] == "alice"

        trigger_id = trigger["id"]

        # 7. awen_set_status (working)
        mcp.send(
            {
                "jsonrpc": "2.0",
                "id": 12,
                "method": "tools/call",
                "params": {
                    "name": "awen_set_status",
                    "arguments": {
                        "channel_id": general_ch_id,
                        "thread_root_id": mention_msg_id,
                        "state": "working",
                        "detail": "Checking deployment status",
                    },
                },
            }
        )
        st_resp = mcp.recv(timeout=3.0)
        assert st_resp["id"] == 12 and st_resp["result"]["isError"] is False
        st, statuses = http_json(
            base_url, "GET", f"/v1/channels/{general_ch_id}/agent-statuses", token=human_token
        )
        assert st == 200 and len(statuses["statuses"]) == 1
        assert statuses["statuses"][0]["state"] == "working"

        # 8. awen_reply in the trigger's thread
        mcp.send(
            {
                "jsonrpc": "2.0",
                "id": 13,
                "method": "tools/call",
                "params": {
                    "name": "awen_reply",
                    "arguments": {
                        "channel_id": trigger["channel_id"],
                        "thread_root_id": trigger["thread_root_id"],
                        "body": "Deployment is healthy and all checks passed.",
                    },
                },
            }
        )
        reply_resp = mcp.recv(timeout=3.0)
        assert reply_resp["id"] == 13 and reply_resp["result"]["isError"] is False
        reply_msg = json.loads(reply_resp["result"]["content"][0]["text"])
        assert reply_msg["thread_root_id"] == mention_msg_id
        assert reply_msg["author_id"] == agent_id

        # 9. awen_create_draft in the trigger's thread
        mcp.send(
            {
                "jsonrpc": "2.0",
                "id": 14,
                "method": "tools/call",
                "params": {
                    "name": "awen_create_draft",
                    "arguments": {
                        "channel_id": trigger["channel_id"],
                        "thread_root_id": trigger["thread_root_id"],
                        "body": "Proposed follow-up rollout notes",
                    },
                },
            }
        )
        draft_resp = mcp.recv(timeout=3.0)
        assert draft_resp["id"] == 14 and draft_resp["result"]["isError"] is False
        st, drafts = http_json(base_url, "GET", f"/v1/channels/{general_ch_id}/drafts", token=human_token)
        assert st == 200 and len(drafts["drafts"]) == 1
        assert drafts["drafts"][0]["thread_root_id"] == mention_msg_id

        # 10. awen_set_status (idle)
        mcp.send(
            {
                "jsonrpc": "2.0",
                "id": 15,
                "method": "tools/call",
                "params": {
                    "name": "awen_set_status",
                    "arguments": {
                        "channel_id": general_ch_id,
                        "thread_root_id": mention_msg_id,
                        "state": "idle",
                    },
                },
            }
        )
        idle_resp = mcp.recv(timeout=3.0)
        assert idle_resp["id"] == 15 and idle_resp["result"]["isError"] is False

        # 11. awen_ack_trigger validation error + valid ack (done)
        mcp.send(
            {
                "jsonrpc": "2.0",
                "id": 155,
                "method": "tools/call",
                "params": {
                    "name": "awen_ack_trigger",
                    "arguments": {"id": trigger_id, "result": "bogus"},
                },
            }
        )
        bad_ack = mcp.recv(timeout=3.0)
        assert bad_ack["id"] == 155 and bad_ack["result"]["isError"] is True

        mcp.send(
            {
                "jsonrpc": "2.0",
                "id": 16,
                "method": "tools/call",
                "params": {
                    "name": "awen_ack_trigger",
                    "arguments": {"id": trigger_id, "result": "done"},
                },
            }
        )
        ack_resp = mcp.recv(timeout=3.0)
        assert ack_resp["id"] == 16 and ack_resp["result"]["isError"] is False
        acked = json.loads(ack_resp["result"]["content"][0]["text"])
        assert acked["id"] == trigger_id and acked["state"] == "done"

        # 12. notifications/cancelled cancels an in-flight 30s wait promptly
        mcp.send(
            {
                "jsonrpc": "2.0",
                "id": 20,
                "method": "tools/call",
                "params": {"name": "awen_wait_for_trigger", "arguments": {"wait_seconds": 30}},
            }
        )
        time.sleep(0.15)
        mcp.send(
            {
                "jsonrpc": "2.0",
                "method": "notifications/cancelled",
                "params": {"requestId": 20, "reason": "user cancelled"},
            }
        )
        time.sleep(0.15)
        mcp.send({"jsonrpc": "2.0", "id": 21, "method": "ping"})
        ping2 = mcp.recv(timeout=2.0)
        assert ping2["id"] == 21, f"expected ping id=21 (cancelled id=20 must not emit reply), got {ping2}"

        # 13. Closing stdin during an active 30s long-poll shuts down cleanly (< 2s)
        mcp.send(
            {
                "jsonrpc": "2.0",
                "id": 30,
                "method": "tools/call",
                "params": {"name": "awen_wait_for_trigger", "arguments": {"wait_seconds": 30}},
            }
        )
        time.sleep(0.15)
        t_close = time.monotonic()
        mcp.close_stdin()
        rc = mcp.proc.wait(timeout=3.0)
        shutdown_elapsed = time.monotonic() - t_close
        assert rc == 0, f"expected clean exit code 0 on stdin EOF, got {rc}"
        assert shutdown_elapsed < 2.0, f"shutdown blocked on long-poll ({shutdown_elapsed:.2f}s)"

        # Clean shutdown clears reported client_name on the server
        st, prof_after_eof = http_json(base_url, "GET", f"/v1/agents/{agent_id}/profile", token=human_token)
        assert st == 200 and not prof_after_eof.get("client_name"), (
            f"expected client_name cleared after clean MCP shutdown, got {prof_after_eof}"
        )

        # 14. Second MCP session with AWEN_CLIENT_NAME overrides MCP clientInfo.name
        mcp2 = McpClient(base_url, agent_token, extra_env={"AWEN_CLIENT_NAME": "Codex"})
        try:
            mcp2.send(
                {
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "initialize",
                    "params": {
                        "protocolVersion": "2024-11-05",
                        "clientInfo": {"name": "Claude Code", "version": "1.0.0"},
                    },
                }
            )
            r = mcp2.recv(timeout=3.0)
            assert r["id"] == 1
            st, prof2 = http_json(base_url, "GET", f"/v1/agents/{agent_id}/profile", token=human_token)
            assert st == 200 and prof2.get("client_name") == "Codex", f"expected Codex override, got {prof2}"
        finally:
            mcp2.terminate()

        print(
            f"PASS: MCP external agent E2E (14 checks passed; ping={ping_elapsed*1000:.1f}ms, shutdown={shutdown_elapsed*1000:.1f}ms)"
        )
    finally:
        if mcp is not None:
            mcp.terminate()
        srv_proc.terminate()
        try:
            srv_proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            srv_proc.kill()
            srv_proc.wait(timeout=2)


if __name__ == "__main__":
    main()
