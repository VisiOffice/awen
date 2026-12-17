// Awen's web Worker. It serves the built page from Cloudflare and passes the
// server's paths (/v1, including the /v1/ws WebSocket, /auth, /api and /up)
// through to the Awen server, so the browser and the native apps see one
// origin. The sign-in cookie, the OIDC callback, back-channel logout and the
// same-origin checks work unchanged.
//
// Every request it passes on carries the shared secret in
// X-Awen-Origin-Secret. The proxy in front of the server refuses requests
// without it, so the server can't be reached around the Worker.

interface Env {
  /** The Awen server, e.g. https://chat-api.visioffice.app. */
  API_ORIGIN: string;
  /** Set with `wrangler secret put AWEN_ORIGIN_SECRET`, never as a var. */
  AWEN_ORIGIN_SECRET?: string;
  ASSETS: { fetch(request: Request): Promise<Response> };
}

export const SECRET_HEADER = "X-Awen-Origin-Secret";
export const CLIENT_IP_HEADER = "X-Awen-Client-IP";

/** Paths the Awen server answers. Everything else is the single-page app. */
export function toServer(path: string): boolean {
  return (
    path === "/up" ||
    path.startsWith("/v1/") ||
    path.startsWith("/auth/") ||
    path.startsWith("/api/")
  );
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    if (!toServer(url.pathname)) return env.ASSETS.fetch(request);
    if (!env.AWEN_ORIGIN_SECRET) {
      return Response.json({ error: "Awen is not configured: the Worker has no origin secret." }, { status: 503 });
    }

    const headers = new Headers(request.headers);
    headers.set(SECRET_HEADER, env.AWEN_ORIGIN_SECRET); // replaces any a visitor sent
    headers.set("X-Forwarded-Host", url.host);
    headers.set("X-Forwarded-Proto", url.protocol.replace(":", ""));
    // The visitor's address, for the server's rate limits. Without it every
    // request would appear to come from Cloudflare. A value a visitor sent is
    // replaced or dropped.
    const ip = request.headers.get("CF-Connecting-IP");
    if (ip) headers.set(CLIENT_IP_HEADER, ip);
    else headers.delete(CLIENT_IP_HEADER);

    const body = request.method === "GET" || request.method === "HEAD" ? undefined : request.body;
    // WebSocket upgrades (/v1/ws) pass through as they are: the Upgrade header
    // goes with the request and the 101 response comes back. Redirects (sign-in)
    // and Set-Cookie go back to the client unchanged.
    return fetch(new URL(url.pathname + url.search, env.API_ORIGIN), {
      method: request.method,
      headers,
      body,
      redirect: "manual",
    });
  },
};
