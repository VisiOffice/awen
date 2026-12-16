export interface SlashCommandDef {
  name: string;
  aliases?: string[];
  usage: string;
  description: string;
  requiresArgs?: boolean;
}

export const SLASH_COMMANDS: SlashCommandDef[] = [
  {
    name: "dm",
    aliases: ["msg"],
    usage: "/dm @handle [@handle2 ...] [message]",
    description: "Open a 1:1 or Group DM with people or AI agents",
    requiresArgs: true,
  },
  {
    name: "sync",
    aliases: ["jam"],
    usage: "/sync [title]",
    description: "Start or join a live audio/video Sync in this channel",
  },
  {
    name: "leave",
    usage: "/leave",
    description: "Leave your current Sync",
  },
  {
    name: "open",
    aliases: ["join"],
    usage: "/open #channel",
    description: "Jump to another channel",
    requiresArgs: true,
  },
  {
    name: "channel",
    usage: "/channel <name> [private]",
    description: "Create a new public or private channel",
    requiresArgs: true,
  },
  {
    name: "topic",
    usage: "/topic <text>",
    description: "Set or clear the current channel's topic",
    requiresArgs: true,
  },
  {
    name: "rename",
    usage: "/rename <new-name>",
    description: "Rename the current channel",
    requiresArgs: true,
  },
  {
    name: "archive",
    usage: "/archive",
    description: "Archive the current channel",
  },
  {
    name: "mute",
    usage: "/mute",
    description: "Mute notifications for the current channel",
  },
  {
    name: "unmute",
    usage: "/unmute",
    description: "Unmute notifications for the current channel",
  },
  {
    name: "dnd",
    usage: "/dnd [30m|1h|2h|off]",
    description: "Pause notifications with Do Not Disturb (30m, 1h, 2h, or off)",
  },
  {
    name: "status",
    usage: "/status [emoji] [text]",
    description: "Set your status (or /status clear)",
  },
  {
    name: "remind",
    aliases: ["reminder"],
    usage: "/remind in 10m <text> | tomorrow 9am <text> | list",
    description: "Set a reminder or list pending reminders",
    requiresArgs: true,
  },
  {
    name: "who",
    usage: "/who",
    description: "List workspace people and AI agents",
  },
  {
    name: "search",
    usage: "/search <query>",
    description: "Search messages and Sync transcripts",
    requiresArgs: true,
  },
  {
    name: "agent",
    usage: "/agent",
    description: "Spawn a new AI agent in this workspace",
  },
  {
    name: "shrug",
    usage: "/shrug [text]",
    description: "Append ¯\\_(ツ)_/¯ to your message",
  },
  {
    name: "me",
    usage: "/me <action>",
    description: "Send an italicized status action",
    requiresArgs: true,
  },
  {
    name: "help",
    usage: "/help",
    description: "Show available slash commands",
  },
];

export function matchSlashAutocomplete(draft: string): SlashCommandDef[] {
  if (!draft.startsWith("/")) return [];
  // Only show command autocomplete while typing the command token (before first space/newline).
  if (/\s/.test(draft)) return [];
  const q = draft.slice(1).toLowerCase();
  if (!q) return SLASH_COMMANDS;
  return SLASH_COMMANDS.filter(
    (cmd) =>
      cmd.name.startsWith(q) ||
      (cmd.aliases ?? []).some((a) => a.startsWith(q)) ||
      cmd.description.toLowerCase().includes(q),
  );
}

export function parseSlashCommand(input: string): { command: string; args: string } | null {
  const trimmed = input.trim();
  if (!trimmed.startsWith("/")) return null;
  const match = /^\/([a-zA-Z0-9_-]+)(?:\s+([\s\S]*))?$/.exec(trimmed);
  if (!match) return null;
  return {
    command: match[1].toLowerCase(),
    args: (match[2] ?? "").trim(),
  };
}

export interface StandardEmojiShortcode {
  shortcode: string;
  emoji: string;
  keywords?: string;
}

export const STANDARD_EMOJI_SHORTCODES: StandardEmojiShortcode[] = [
  { shortcode: "thumbsup", emoji: "👍", keywords: "+1 yes approve ok" },
  { shortcode: "thumbsdown", emoji: "👎", keywords: "-1 no" },
  { shortcode: "rocket", emoji: "🚀", keywords: "launch ship deploy fast" },
  { shortcode: "fire", emoji: "🔥", keywords: "hot lit flame" },
  { shortcode: "eyes", emoji: "👀", keywords: "looking watch review" },
  { shortcode: "check", emoji: "✅", keywords: "white_check_mark done complete yes" },
  { shortcode: "tada", emoji: "🎉", keywords: "party confetti celebrate" },
  { shortcode: "wave", emoji: "👋", keywords: "hello hi bye" },
  { shortcode: "heart", emoji: "❤️", keywords: "love red_heart" },
  { shortcode: "thinking", emoji: "🤔", keywords: "hmm curious" },
  { shortcode: "100", emoji: "💯", keywords: "hundred perfect" },
  { shortcode: "sparkles", emoji: "✨", keywords: "magic clean polish" },
  { shortcode: "smile", emoji: "😄", keywords: "happy joy" },
  { shortcode: "joy", emoji: "😂", keywords: "laugh lol tears" },
  { shortcode: "rofl", emoji: "🤣", keywords: "laugh funny" },
  { shortcode: "blush", emoji: "😊", keywords: "warm smile" },
  { shortcode: "wink", emoji: "😉", keywords: "flirt" },
  { shortcode: "heart_eyes", emoji: "😍", keywords: "love" },
  { shortcode: "sunglasses", emoji: "😎", keywords: "cool" },
  { shortcode: "star_struck", emoji: "🤩", keywords: "amazed" },
  { shortcode: "mind_blown", emoji: "🤯", keywords: "exploding_head wow" },
  { shortcode: "sweat_smile", emoji: "😅", keywords: "phew awkward" },
  { shortcode: "sob", emoji: "😭", keywords: "cry sad" },
  { shortcode: "partying_face", emoji: "🥳", keywords: "party birthday celebrate" },
  { shortcode: "salute", emoji: "🫡", keywords: "yes sir" },
  { shortcode: "melting_face", emoji: "🫠", keywords: "melt" },
  { shortcode: "robot", emoji: "🤖", keywords: "agent bot ai" },
  { shortcode: "clap", emoji: "👏", keywords: "applause bravo" },
  { shortcode: "raised_hands", emoji: "🙌", keywords: "hooray celebrate" },
  { shortcode: "pray", emoji: "🙏", keywords: "thanks please grateful" },
  { shortcode: "handshake", emoji: "🤝", keywords: "deal agree" },
  { shortcode: "ok_hand", emoji: "👌", keywords: "perfect" },
  { shortcode: "muscle", emoji: "💪", keywords: "strong flex" },
  { shortcode: "brain", emoji: "🧠", keywords: "smart idea" },
  { shortcode: "bug", emoji: "🐛", keywords: "issue defect" },
  { shortcode: "wrench", emoji: "🔧", keywords: "fix tool" },
  { shortcode: "zap", emoji: "⚡", keywords: "lightning fast perf" },
  { shortcode: "bulb", emoji: "💡", keywords: "idea tip" },
  { shortcode: "pushpin", emoji: "📌", keywords: "pin important" },
  { shortcode: "memo", emoji: "📝", keywords: "note docs write" },
  { shortcode: "lock", emoji: "🔒", keywords: "secure auth private" },
  { shortcode: "key", emoji: "🔑", keywords: "token secret" },
  { shortcode: "package", emoji: "📦", keywords: "release build" },
  { shortcode: "ship", emoji: "🚢", keywords: "deploy release" },
  { shortcode: "coffee", emoji: "☕", keywords: "break morning" },
  { shortcode: "headphones", emoji: "🎧", keywords: "sync audio focus" },
  { shortcode: "warning", emoji: "⚠️", keywords: "alert caution" },
  { shortcode: "rotating_light", emoji: "🚨", keywords: "siren incident urgent" },
  { shortcode: "x", emoji: "❌", keywords: "cross cancel fail no" },
  { shortcode: "star", emoji: "⭐", keywords: "favorite" },
  { shortcode: "dart", emoji: "🎯", keywords: "target bullseye goal" },
];

export interface ComposerTokenMatch {
  trigger: "@" | "#" | ":";
  query: string;
  start: number;
  end: number;
}

// Finds an active @mention, #channel, or :shortcode token immediately before the caret.
export function findComposerToken(draft: string, caret: number): ComposerTokenMatch | null {
  const pos = Math.max(0, Math.min(caret, draft.length));
  const before = draft.slice(0, pos);
  const refMatch = /(^|[\s([{"'])([@#])([a-zA-Z0-9._-]*)$/.exec(before);
  if (refMatch) {
    const trigger = refMatch[2] as "@" | "#";
    const query = refMatch[3].toLowerCase();
    const start = pos - query.length - 1;
    return { trigger, query, start, end: pos };
  }
  const emojiMatch = /(^|[\s([{"'])(:)([a-zA-Z0-9_-]{1,32})$/.exec(before);
  if (emojiMatch) {
    const query = emojiMatch[3].toLowerCase();
    const start = pos - query.length - 1;
    return { trigger: ":", query, start, end: pos };
  }
  return null;
}

export type ParsedRemindCommand =
  | { kind: "list" }
  | { kind: "create"; remindAt: number; text: string }
  | { kind: "error"; message: string };

const REMIND_USAGE =
  "Usage: /remind in 10m <text>, /remind in 2h <text>, /remind tomorrow 9am <text>, or /remind list";

function parseClockTime(raw: string): { hours: number; minutes: number } | null {
  const lower = raw.trim().toLowerCase();
  if (lower === "noon") return { hours: 12, minutes: 0 };
  if (lower === "midnight") return { hours: 0, minutes: 0 };
  const m = /^(\d{1,2})(?::(\d{2}))?\s*(am|pm)?$/i.exec(lower);
  if (!m) return null;
  let hours = Number(m[1]);
  const minutes = m[2] ? Number(m[2]) : 0;
  const meridiem = m[3]?.toLowerCase();
  if (minutes < 0 || minutes > 59) return null;
  if (meridiem) {
    if (hours < 1 || hours > 12) return null;
    if (meridiem === "am") {
      hours = hours === 12 ? 0 : hours;
    } else {
      hours = hours === 12 ? 12 : hours + 12;
    }
  } else {
    if (hours < 0 || hours > 23) return null;
  }
  return { hours, minutes };
}

function cleanReminderText(raw: string): string {
  const trimmed = raw.trim();
  if (/^to\s+/i.test(trimmed)) {
    return trimmed.replace(/^to\s+/i, "").trim();
  }
  return trimmed;
}

export function parseRemindArgs(args: string, nowMs = Date.now()): ParsedRemindCommand {
  let rest = args.trim();
  if (!rest || rest.toLowerCase() === "list") {
    return { kind: "list" };
  }

  // Allow optional "me" prefix (e.g. "/remind me in 10m check deploy").
  if (/^me\s+/i.test(rest)) {
    rest = rest.replace(/^me\s+/i, "").trim();
    if (!rest || rest.toLowerCase() === "list") {
      return { kind: "list" };
    }
  }

  // 1. Relative duration: "in 10m check deploy", "in 2h review PR", "in 1h30m standup"
  if (/^in\s+/i.test(rest)) {
    let afterIn = rest.replace(/^in\s+/i, "").trim();
    let totalSecs = 0;
    const tokenRe = /^(\d+)\s*(w|wk|wks|week|weeks|d|day|days|h|hr|hrs|hour|hours|m|min|mins|minute|minutes|s|sec|secs|second|seconds)\b\s*/i;
    while (true) {
      const m = tokenRe.exec(afterIn);
      if (!m) break;
      const qty = Number(m[1]);
      const unit = m[2].toLowerCase();
      if (unit.startsWith("w")) totalSecs += qty * 7 * 86400;
      else if (unit.startsWith("d")) totalSecs += qty * 86400;
      else if (unit.startsWith("h")) totalSecs += qty * 3600;
      else if (unit.startsWith("m")) totalSecs += qty * 60;
      else totalSecs += qty;
      afterIn = afterIn.slice(m[0].length);
      if (/^and\s+/i.test(afterIn)) {
        afterIn = afterIn.replace(/^and\s+/i, "");
      }
    }
    if (totalSecs <= 0) {
      return { kind: "error", message: REMIND_USAGE };
    }
    const text = cleanReminderText(afterIn);
    if (!text) {
      return { kind: "error", message: "Please include reminder text, e.g. /remind in 10m check deploy" };
    }
    return {
      kind: "create",
      remindAt: Math.floor(nowMs / 1000) + totalSecs,
      text,
    };
  }

  // 2. "tomorrow [at] [time] <text>" (defaults to 9:00 AM if no time provided)
  if (/^tomorrow\b/i.test(rest)) {
    let afterTomorrow = rest.replace(/^tomorrow\b\s*/i, "").trim();
    afterTomorrow = afterTomorrow.replace(/^at\s+/i, "").trim();

    let hours = 9;
    let minutes = 0;
    const timeMatch = /^(noon|midnight|\d{1,2}(?::\d{2})?\s*(?:am|pm)|\d{1,2}:\d{2})\b\s*/i.exec(afterTomorrow);
    if (timeMatch) {
      const parsed = parseClockTime(timeMatch[1]);
      if (parsed) {
        hours = parsed.hours;
        minutes = parsed.minutes;
        afterTomorrow = afterTomorrow.slice(timeMatch[0].length);
      }
    }
    const text = cleanReminderText(afterTomorrow);
    if (!text) {
      return { kind: "error", message: "Please include reminder text, e.g. /remind tomorrow 9am standup" };
    }
    const target = new Date(nowMs);
    target.setDate(target.getDate() + 1);
    target.setHours(hours, minutes, 0, 0);
    return {
      kind: "create",
      remindAt: Math.floor(target.getTime() / 1000),
      text,
    };
  }

  // 3. "today [at] <time> <text>" or "at <time> <text>"
  const dayPrefixMatch = /^(today(?:\s+at)?|at)\s+/i.exec(rest);
  if (dayPrefixMatch) {
    const isTodayExplicit = dayPrefixMatch[1].toLowerCase().startsWith("today");
    const afterPrefix = rest.slice(dayPrefixMatch[0].length).trim();
    const timeMatch = /^(noon|midnight|\d{1,2}(?::\d{2})?\s*(?:am|pm)|\d{1,2}:\d{2})\b\s*/i.exec(afterPrefix);
    if (!timeMatch) {
      return { kind: "error", message: REMIND_USAGE };
    }
    const parsed = parseClockTime(timeMatch[1]);
    if (!parsed) {
      return { kind: "error", message: REMIND_USAGE };
    }
    const text = cleanReminderText(afterPrefix.slice(timeMatch[0].length));
    if (!text) {
      return { kind: "error", message: "Please include reminder text, e.g. /remind at 3pm check PR" };
    }
    const target = new Date(nowMs);
    target.setHours(parsed.hours, parsed.minutes, 0, 0);
    if (target.getTime() <= nowMs) {
      if (isTodayExplicit) {
        return { kind: "error", message: "That time has already passed today. Try /remind tomorrow ..." };
      }
      target.setDate(target.getDate() + 1);
    }
    return {
      kind: "create",
      remindAt: Math.floor(target.getTime() / 1000),
      text,
    };
  }

  return { kind: "error", message: REMIND_USAGE };
}

export function formatScheduleTime(unixSecs: number): string {
  const date = new Date(unixSecs * 1000);
  const now = new Date();
  const timeStr = date.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });

  const startOfToday = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
  const startOfTarget = new Date(date.getFullYear(), date.getMonth(), date.getDate()).getTime();
  const dayDiff = Math.round((startOfTarget - startOfToday) / 86400000);

  if (dayDiff === 0) return `Today at ${timeStr}`;
  if (dayDiff === 1) return `Tomorrow at ${timeStr}`;
  const dateStr = date.toLocaleDateString([], { month: "short", day: "numeric" });
  return `${dateStr} at ${timeStr}`;
}
