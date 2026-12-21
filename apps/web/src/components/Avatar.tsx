import { Bot } from "lucide-react";
import { useEffect, useState, useSyncExternalStore } from "react";
import {
  getAvatarApiVersion,
  isDirectAvatarUrl,
  loadAvatar,
  markAvatarFailed,
  peekAvatar,
  subscribeAvatarApi,
} from "../lib/avatars";

// Matches Native Desktop (`apps/desktop/types.odin` avatar_color_for_name) 1:1
// so every teammate has the exact same color and initials across Web and Desktop.
const AVATAR_PALETTE = [
  "#6366f1", // Indigo
  "#0ea5e9", // Sky
  "#10b981", // Emerald
  "#f59e0b", // Amber
  "#ec4899", // Rose
  "#8b5cf6", // Violet
  "#14b8a6", // Teal
  "#f97316", // Orange
] as const;

export function avatarColorForName(name: string): string {
  const input = name || "?";
  let h = 2166136261;
  for (let i = 0; i < input.length; i += 1) {
    h ^= input.charCodeAt(i) & 0xff;
    h = Math.imul(h, 16777619) >>> 0;
  }
  return AVATAR_PALETTE[h % AVATAR_PALETTE.length];
}

export function formatInitials(name?: string | null): string {
  const trimmed = (name ?? "").trim();
  if (!trimmed) return "?";
  const parts = trimmed.split(/\s+/).filter(Boolean);
  if (parts.length >= 2) {
    return `${parts[0][0]}${parts[1][0]}`.toUpperCase();
  }
  return trimmed[0].toUpperCase();
}

/**
 * Resolves an actor's avatar_url to something <img> can show. Returns null while
 * loading, when there is no picture, or when it failed, so the caller falls back
 * to initials. Public absolute URLs are returned as-is; Awen-served ones are
 * fetched with auth and shown through a cached object URL.
 */
function useAvatarSrc(url: string | null | undefined): {
  src: string | null;
  direct: boolean;
  onError: () => void;
} {
  const apiVersion = useSyncExternalStore(subscribeAvatarApi, getAvatarApiVersion, getAvatarApiVersion);
  const clean = (url ?? "").trim();
  const direct = clean !== "" && isDirectAvatarUrl(clean);
  const [resolved, setResolved] = useState<{ url: string; version: number; src: string | null } | null>(null);
  const [directFailed, setDirectFailed] = useState<string | null>(null);

  useEffect(() => {
    if (!clean || direct) return;
    const cached = peekAvatar(clean);
    if (cached !== null) {
      setResolved({ url: clean, version: apiVersion, src: cached === "failed" ? null : cached });
      return;
    }
    let cancelled = false;
    void loadAvatar(clean).then((src) => {
      if (!cancelled) setResolved({ url: clean, version: apiVersion, src });
    });
    return () => {
      cancelled = true;
    };
  }, [clean, direct, apiVersion]);

  if (!clean) return { src: null, direct: false, onError: () => {} };
  if (direct) {
    const failed = directFailed === clean || peekAvatar(clean) === "failed";
    return {
      src: failed ? null : clean,
      direct: true,
      onError: () => {
        markAvatarFailed(clean);
        setDirectFailed(clean);
      },
    };
  }
  // Use the synchronous cache first so a known picture shows on the first paint.
  const peeked = peekAvatar(clean);
  if (peeked !== null) return { src: peeked === "failed" ? null : peeked, direct: false, onError: () => {} };
  const src = resolved && resolved.url === clean && resolved.version === apiVersion ? resolved.src : null;
  return {
    src,
    direct: false,
    onError: () => setResolved({ url: clean, version: apiVersion, src: null }),
  };
}

export function ActorAvatar({
  name,
  isAgent = false,
  avatarUrl,
  size = "md",
  clickable = false,
  title,
  onClick,
  className = "",
}: {
  name?: string | null;
  isAgent?: boolean;
  /** The actor's avatar_url; empty or missing shows initials (or the bot icon for agents). */
  avatarUrl?: string | null;
  size?: "xs" | "sm" | "md" | "lg" | "xl";
  clickable?: boolean;
  title?: string;
  onClick?: () => void;
  className?: string;
}) {
  const displayName = (name ?? "").trim() || "?";
  const { src: photoSrc, direct, onError } = useAvatarSrc(avatarUrl);
  const [loadedSrc, setLoadedSrc] = useState<string | null>(null);
  // Public URLs paint over the initials once the image has actually loaded.
  const showPhoto = Boolean(photoSrc) && (!direct || loadedSrc === photoSrc);
  const bg = isAgent ? undefined : avatarColorForName(displayName);
  const iconSize = size === "xl" ? 28 : size === "lg" ? 18 : size === "md" ? 13 : size === "sm" ? 12 : 11;
  const sizeClass = size === "xl" ? "xl" : size === "lg" ? "lg" : size === "sm" ? "sm" : size === "xs" ? "xs" : "";
  const classes = `avatar ${sizeClass} ${isAgent ? "agent" : "colored"} ${showPhoto ? "has-photo" : ""} ${
    clickable ? "avatar-clickable" : ""
  } ${className}`
    .replace(/\s+/g, " ")
    .trim();

  return (
    <div
      className={classes}
      style={bg && !showPhoto ? { background: bg } : undefined}
      title={title}
      onClick={onClick}
    >
      {photoSrc && (
        <img
          src={photoSrc}
          alt=""
          draggable={false}
          decoding="async"
          referrerPolicy={direct ? "no-referrer" : undefined}
          style={showPhoto ? undefined : { display: "none" }}
          onLoad={() => setLoadedSrc(photoSrc)}
          onError={onError}
        />
      )}
      {!showPhoto && (isAgent ? <Bot size={iconSize} /> : formatInitials(displayName))}
    </div>
  );
}
