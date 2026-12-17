// Run with: pnpm test:worker (Node 23.6+ runs TypeScript directly).
import { test } from "node:test";
import assert from "node:assert/strict";
import worker, { toServer, SECRET_HEADER, CLIENT_IP_HEADER } from "./index.ts";

test("server paths go to the server, everything else is the page", () => {
  for (const p of ["/up", "/v1/health", "/v1/ws", "/v1/workspaces", "/auth/login", "/auth/callback",
    "/auth/backchannel-logout", "/api/auth/session"]) {
    assert.equal(toServer(p), true, p);
  }
  for (const p of ["/", "/index.html", "/assets/index-abc.js", "/acme/c/general", "/v1", "/auth", "/upload"]) {
    assert.equal(toServer(p), false, p);
  }
});

type Captured = { url: string; init: RequestInit };

function env(secret?: string) {
  return {
    API_ORIGIN: "https://chat-api.example",
    AWEN_ORIGIN_SECRET: secret,
    ASSETS: { fetch: async () => new Response("page") },
  };
}

async function proxied(request: Request, secret = "s3cret"): Promise<Captured> {
  const seen: Captured[] = [];
  const realFetch = globalThis.fetch;
  globalThis.fetch = (async (url: URL, init: RequestInit) => {
    seen.push({ url: String(url), init });
    return new Response(null, { status: 204 });
  }) as typeof fetch;
  try {
    await worker.fetch(request, env(secret));
  } finally {
    globalThis.fetch = realFetch;
  }
  assert.equal(seen.length, 1);
  return seen[0];
}

test("the page is served from assets", async () => {
  const res = await worker.fetch(new Request("https://chat.example/acme/c/general"), env("x"));
  assert.equal(await res.text(), "page");
});

test("server requests carry the secret and the visitor's IP, replacing spoofed values", async () => {
  const { url, init } = await proxied(new Request("https://chat.example/v1/me?x=1", {
    headers: { [SECRET_HEADER]: "forged", [CLIENT_IP_HEADER]: "6.6.6.6", "CF-Connecting-IP": "203.0.113.7" },
  }));
  const h = new Headers(init.headers);
  assert.equal(url, "https://chat-api.example/v1/me?x=1");
  assert.equal(h.get(SECRET_HEADER), "s3cret");
  assert.equal(h.get(CLIENT_IP_HEADER), "203.0.113.7");
  assert.equal(h.get("X-Forwarded-Host"), "chat.example");
  assert.equal(init.redirect, "manual");
});

test("a forged client IP is dropped when Cloudflare gives none", async () => {
  const { init } = await proxied(new Request("https://chat.example/api/auth/session", {
    headers: { [CLIENT_IP_HEADER]: "6.6.6.6" },
  }));
  assert.equal(new Headers(init.headers).get(CLIENT_IP_HEADER), null);
});

test("WebSocket upgrades keep their headers", async () => {
  const { init } = await proxied(new Request("https://chat.example/v1/ws?workspace_id=w", {
    headers: { Upgrade: "websocket", Connection: "Upgrade", "Sec-WebSocket-Key": "k" },
  }));
  const h = new Headers(init.headers);
  assert.equal(h.get("Upgrade"), "websocket");
  assert.equal(h.get("Sec-WebSocket-Key"), "k");
});

test("without the secret the Worker refuses instead of passing requests on", async () => {
  const res = await worker.fetch(new Request("https://chat.example/v1/health"), env(undefined));
  assert.equal(res.status, 503);
});
