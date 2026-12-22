import type {
  Actor,
  AgentAutonomy,
  AgentProfile,
  AgentRuntime,
  AgentSendMode,
  AgentStatus,
  AgentStatusState,
} from "./types";
import { UNKNOWN_ACTOR_NAME } from "./types";

export interface AgentToolOption {
  id: string;
  label: string;
  description: string;
  defaultSafe: boolean;
  /** Only workspace admins may grant it; the server refuses it from anyone else. */
  adminOnly?: boolean;
}

export const DEFAULT_AGENT_ALLOWED_TOOLS: readonly string[] = [
  "read_messages",
  "read_sync_transcript",
  "search",
  "reply_in_thread",
  "react",
  "set_status",
  "create_draft",
  "create_suggestion",
  "search_pages",
  "read_page",
  "search_glossary",
];

export const AGENT_TOOL_OPTIONS: readonly AgentToolOption[] = [
  {
    id: "read_messages",
    label: "Read messages",
    description: "Read channel history and threads where the agent is a member",
    defaultSafe: true,
  },
  {
    id: "read_sync_transcript",
    label: "Read Sync transcripts",
    description: "Read spoken transcripts from Syncs in channels where the agent is a member",
    defaultSafe: true,
  },
  {
    id: "search",
    label: "Search",
    description: "Search messages and Sync transcripts in accessible channels",
    defaultSafe: true,
  },
  {
    id: "reply_in_thread",
    label: "Reply in thread",
    description: "Post replies inside an existing thread",
    defaultSafe: true,
  },
  {
    id: "react",
    label: "React",
    description: "Add and remove emoji reactions on messages",
    defaultSafe: true,
  },
  {
    id: "set_status",
    label: "Set live status",
    description: "Broadcast ephemeral activity indicators (thinking, searching, replying)",
    defaultSafe: true,
  },
  {
    id: "create_draft",
    label: "Create drafts",
    description: "Propose draft messages for human review and approval",
    defaultSafe: true,
  },
  {
    id: "create_suggestion",
    label: "Suggest actions",
    description: "Offer a suggestion card that a person can accept or dismiss",
    defaultSafe: true,
  },
  {
    id: "search_pages",
    label: "Search pages",
    description: "Search VisiWrite pages the agent and the person asking can both read",
    defaultSafe: true,
  },
  {
    id: "read_page",
    label: "Read pages",
    description: "Read a VisiWrite page the agent and the person asking can both read",
    defaultSafe: true,
  },
  {
    id: "search_glossary",
    label: "Search glossary",
    description: "Look up team glossary terms in VisiWrite",
    defaultSafe: true,
  },
  {
    id: "post_message",
    label: "Post messages",
    description: "Post top-level messages directly to channels without approval",
    defaultSafe: false,
  },
  {
    id: "start_jam",
    label: "Start Syncs",
    description: "Start or join live audio/video Syncs in channels",
    defaultSafe: false,
  },
  {
    id: "create_automation",
    label: "Create automations",
    description: "Create or modify scheduled recurring automations",
    defaultSafe: false,
  },
  {
    id: "edit_page",
    label: "Edit pages",
    description: "Make small, sourced edits to VisiWrite pages",
    defaultSafe: false,
  },
  {
    id: "create_page",
    label: "Create pages",
    description: "Create new VisiWrite pages, with links to the source messages",
    defaultSafe: false,
  },
  {
    id: "page_history",
    label: "Page history",
    description: "Read a VisiWrite page's change history",
    defaultSafe: false,
  },
  {
    id: "undo_page_change",
    label: "Undo own page edits",
    description: "Undo the agent's own changes to a VisiWrite page",
    defaultSafe: false,
  },
  {
    id: "save_glossary_term",
    label: "Save glossary terms",
    description: "Add or update sourced glossary terms in VisiWrite",
    defaultSafe: false,
  },
  {
    id: "delete_glossary_term",
    label: "Delete glossary terms",
    description: "Remove incorrect glossary terms when a person asks",
    defaultSafe: false,
  },
];

// Lets an external-runtime bridge agent (e.g. VisiComms connected with a manual token) post and
// update customer-thread cards (`external_thread`). Bridges set up through one-click connect
// don't need it. Admin-only on the server; never in the default set.
export const EXTERNAL_THREADS_TOOL: AgentToolOption = {
  id: "external_threads",
  label: "Customer threads (bridge)",
  description:
    "Post and update customer-conversation cards from a connected app such as VisiComms. External runtime only; workspace admins only.",
  defaultSafe: false,
  adminOnly: true,
};

export const AUTONOMY_OPTIONS: ReadonlyArray<{
  value: AgentAutonomy;
  label: string;
  shortLabel: string;
  description: string;
}> = [
  {
    value: "on_request",
    label: "Only when asked",
    shortLabel: "Only when asked",
    description: "Acts only when @mentioned, DMed, or assigned.",
  },
  {
    value: "suggest",
    label: "Suggest",
    shortLabel: "Suggest",
    description: "Watches its channels and proposes actions for a person to approve.",
  },
  {
    value: "act",
    label: "Act",
    shortLabel: "Act",
    description: "May speak up and post proactively in its channels.",
  },
];

export const SEND_MODE_OPTIONS: ReadonlyArray<{
  value: AgentSendMode;
  label: string;
  shortLabel: string;
  description: string;
}> = [
  {
    value: "draft",
    label: "Draft for approval",
    shortLabel: "Draft for approval",
    description: "Posts a pending draft card that a human sends, edits, or discards.",
  },
  {
    value: "direct",
    label: "Post directly",
    shortLabel: "Post directly",
    description: "Posts messages directly to the timeline under its own identity.",
  },
];

export const RUNTIME_OPTIONS: ReadonlyArray<{
  value: AgentRuntime;
  label: string;
  description: string;
}> = [
  {
    value: "hosted",
    label: "Hosted",
    description: "Runs on the workspace hosted agent runtime with its configured model.",
  },
  {
    value: "external",
    label: "External (MCP / CLI)",
    description: "Driven externally via bearer token, Claude Code, Codex, or custom MCP client.",
  },
];

export const MODEL_SUGGESTIONS: readonly string[] = [
  "anthropic/claude-opus-5-5",
  "anthropic/claude-sonnet-5-5",
  "anthropic/claude-haiku-5-5",
];

export const CRON_PRESETS: ReadonlyArray<{ label: string; schedule: string }> = [
  { label: "Hourly", schedule: "@hourly" },
  { label: "Daily 9am", schedule: "0 9 * * *" },
  { label: "Weekdays 9am", schedule: "0 9 * * 1-5" },
  { label: "Mon 9am", schedule: "0 9 * * 1" },
  { label: "Weekly", schedule: "@weekly" },
];

export function formatAutonomy(autonomy?: AgentAutonomy | string): string {
  switch (autonomy) {
    case "on_request":
      return "Only when asked";
    case "suggest":
      return "Suggest";
    case "act":
      return "Act";
    default:
      return autonomy || "Only when asked";
  }
}

export function formatSendMode(sendMode?: AgentSendMode | string): string {
  switch (sendMode) {
    case "draft":
      return "Draft for approval";
    case "direct":
      return "Post directly";
    default:
      return sendMode || "Draft for approval";
  }
}

export function formatRuntime(runtime?: AgentRuntime | string): string {
  switch (runtime) {
    case "hosted":
      return "Hosted runtime";
    case "external":
      return "External (MCP / CLI)";
    default:
      return runtime || "Hosted runtime";
  }
}

export function getAgentRoleSummary(profile?: AgentProfile | null, maxLen = 72): string {
  const role = profile?.role?.trim();
  const source =
    role ||
    profile?.instructions
      ?.split(/\r?\n/)
      .map((line) => line.trim())
      .find((line) => line.length > 0) ||
    "";
  if (!source) return "";
  if (source.length <= maxLen) return source;
  return `${source.slice(0, maxLen - 1).trimEnd()}…`;
}

export function effectiveAllowedTools(profile?: AgentProfile | null): string[] {
  if (!profile || profile.allowed_tools === null || profile.allowed_tools === undefined) {
    return [...DEFAULT_AGENT_ALLOWED_TOOLS];
  }
  return [...profile.allowed_tools];
}

export function isUsingDefaultAllowedTools(tools: string[]): boolean {
  if (tools.length !== DEFAULT_AGENT_ALLOWED_TOOLS.length) return false;
  const set = new Set(tools);
  return DEFAULT_AGENT_ALLOWED_TOOLS.every((t) => set.has(t));
}

export function formatAgentStatusVerb(state: AgentStatusState): string {
  switch (state) {
    case "thinking":
      return "thinking";
    case "searching":
      return "searching";
    case "replying":
      return "replying";
    case "working":
      return "working";
    default:
      return state;
  }
}

export function formatSingleAgentStatus(
  status: AgentStatus,
  actorsById: Record<string, Actor>,
): string {
  const actor = actorsById[status.actor_id];
  const name = actor?.display_name ?? UNKNOWN_ACTOR_NAME;
  const detail = status.detail?.trim();
  if (detail) {
    return `${name} is ${formatAgentStatusVerb(status.state)} — ${detail}`;
  }
  return `${name} is ${formatAgentStatusVerb(status.state)}…`;
}

export function agentStatusKey(status: {
  actor_id: string;
  channel_id: string;
  thread_root_id?: string;
}): string {
  return `${status.actor_id}:${status.channel_id}:${status.thread_root_id ?? ""}`;
}
