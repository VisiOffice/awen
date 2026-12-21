import type { AwenApi } from "./api";

// Profile pictures served by the Awen API need the same auth as any other
// call, so they can't go straight into <img src>. They're fetched once as a
// blob and shown through an object URL. Avatar URLs are immutable (a new
// upload gets a new URL), so a URL's result is cached for the session,
// failures included, so a broken URL isn't refetched on every render.

type Entry =
  | { state: "pending"; promise: Promise<string | null> }
  | { state: "ready"; src: string }
  | { state: "failed" };

let avatarApi: AwenApi | null = null;
let apiVersion = 0;
const cache = new Map<string, Entry>();
const listeners = new Set<() => void>();

function clearCache() {
  for (const entry of cache.values()) {
    if (entry.state === "ready" && entry.src.startsWith("blob:")) URL.revokeObjectURL(entry.src);
  }
  cache.clear();
}

/** Called wherever the app's AwenApi changes (sign-in, sign-out, server switch). */
export function setAvatarApi(api: AwenApi | null) {
  if (api === avatarApi) return;
  avatarApi = api;
  apiVersion += 1;
  clearCache();
  for (const fn of listeners) fn();
}

/** For useSyncExternalStore: avatars re-resolve when the api changes. */
export function subscribeAvatarApi(fn: () => void): () => void {
  listeners.add(fn);
  return () => listeners.delete(fn);
}

export function getAvatarApiVersion(): number {
  return apiVersion;
}

/** True when the URL can be put straight into <img src> (a public, non-Awen URL). */
export function isDirectAvatarUrl(url: string): boolean {
  if (!/^https?:\/\//i.test(url)) return false;
  return avatarApi ? !avatarApi.isServerUrl(url) : true;
}

/** Synchronous cache lookup: a ready src, "failed", or null when not loaded yet. */
export function peekAvatar(url: string): string | "failed" | null {
  const entry = cache.get(url);
  if (!entry || entry.state === "pending") return null;
  return entry.state === "ready" ? entry.src : "failed";
}

/** Load an authed avatar; resolves to an object URL, or null if it can't be loaded. */
export function loadAvatar(url: string): Promise<string | null> {
  const existing = cache.get(url);
  if (existing) {
    if (existing.state === "pending") return existing.promise;
    return Promise.resolve(existing.state === "ready" ? existing.src : null);
  }
  const api = avatarApi;
  if (!api) return Promise.resolve(null);
  const promise = api
    .fetchAvatarBlob(url)
    .then((blob) => {
      if (avatarApi !== api) return null;
      const src = URL.createObjectURL(blob);
      cache.set(url, { state: "ready", src });
      return src;
    })
    .catch(() => {
      if (avatarApi === api) cache.set(url, { state: "failed" });
      return null;
    });
  cache.set(url, { state: "pending", promise });
  return promise;
}

/** Remember that a direct (public) avatar URL failed to load in an <img>. */
export function markAvatarFailed(url: string) {
  cache.set(url, { state: "failed" });
}
