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
    usage: "/dm @handle [message]",
    description: "Open a direct message with a person or AI agent",
    requiresArgs: true,
  },
  {
    name: "jam",
    usage: "/jam [title]",
    description: "Start or join a live audio/video Jam in this channel",
  },
  {
    name: "leave",
    usage: "/leave",
    description: "Leave your current Jam",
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
    name: "status",
    usage: "/status [emoji] [text]",
    description: "Set your status (or /status clear)",
  },
  {
    name: "who",
    usage: "/who",
    description: "List workspace people and AI agents",
  },
  {
    name: "search",
    usage: "/search <query>",
    description: "Search messages and Jam transcripts",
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

export interface ComposerTokenMatch {
  trigger: "@" | "#";
  query: string;
  start: number;
  end: number;
}

// Finds an active @mention or #channel token immediately before the caret.
export function findComposerToken(draft: string, caret: number): ComposerTokenMatch | null {
  const pos = Math.max(0, Math.min(caret, draft.length));
  const before = draft.slice(0, pos);
  const match = /(^|[\s([{"'])([@#])([a-zA-Z0-9._-]*)$/.exec(before);
  if (!match) return null;
  const trigger = match[2] as "@" | "#";
  const query = match[3].toLowerCase();
  const start = pos - query.length - 1;
  return { trigger, query, start, end: pos };
}
