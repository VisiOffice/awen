import { Bot } from "lucide-react";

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

export function ActorAvatar({
  name,
  isAgent = false,
  size = "md",
  clickable = false,
  title,
  onClick,
  className = "",
}: {
  name?: string | null;
  isAgent?: boolean;
  size?: "xs" | "sm" | "md" | "lg";
  clickable?: boolean;
  title?: string;
  onClick?: () => void;
  className?: string;
}) {
  const displayName = (name ?? "").trim() || "?";
  const bg = isAgent ? undefined : avatarColorForName(displayName);
  const iconSize = size === "lg" ? 18 : size === "md" ? 13 : size === "sm" ? 12 : 11;
  const sizeClass = size === "lg" ? "lg" : size === "sm" ? "sm" : size === "xs" ? "xs" : "";
  const classes = `avatar ${sizeClass} ${isAgent ? "agent" : "colored"} ${clickable ? "avatar-clickable" : ""} ${className}`.trim();

  return (
    <div
      className={classes}
      style={bg ? { background: bg } : undefined}
      title={title}
      onClick={onClick}
    >
      {isAgent ? <Bot size={iconSize} /> : formatInitials(displayName)}
    </div>
  );
}
