export interface Workspace {
  id: string;
  slug: string;
  name: string;
  external_org_id?: string;
  storage_limit_bytes?: number;
  session_max_age?: number;
  role?: string;
  created_at: number;
}

export interface AuthSessionResponse {
  signedIn: boolean;
  authMode: "local" | "oidc";
  visiofficeOrgs: boolean;
  accountsConsoleUrl?: string;
  accountsSettingsUrl?: string;
  accountsAdminUrl?: string;
  login?: string;
  signup?: string;
  user?: {
    id: string;
    name: string;
    email: string;
  };
  expiresAt?: string;
  workspaces?: Workspace[];
}

/** Shown for an actor whose name isn't loaded yet, never the raw ID. */
export const UNKNOWN_ACTOR_NAME = "Unknown member";

export interface Actor {
  id: string;
  workspace_id: string;
  kind: "human" | "agent";
  handle: string;
  display_name: string;
  avatar_url?: string;
  owner_actor_id?: string;
  status: "active" | "revoked";
  status_text?: string;
  status_emoji?: string;
  dnd_until?: number;
  created_at: number;
}

export type AgentAutonomy = "on_request" | "suggest" | "act";
export type AgentSendMode = "draft" | "direct";
export type AgentRuntime = "hosted" | "external";
export type AgentStatusState = "thinking" | "searching" | "replying" | "working" | "idle";

export interface AgentProfile {
  actor_id: string;
  workspace_id: string;
  role?: string;
  instructions: string;
  model?: string;
  autonomy: AgentAutonomy;
  send_mode: AgentSendMode;
  runtime: AgentRuntime;
  enabled: boolean;
  daily_turn_budget: number | null;
  allowed_tools: string[] | null;
  created_at: number;
  updated_at: number;
  client_name?: string;
  accounts_agent_id?: string | null;
  index_page_ids?: string[];
  playbook_page_ids?: string[];
  daily_log_enabled?: boolean;
}

export interface AgentProfilePatch {
  instructions?: string;
  model?: string | null;
  autonomy?: AgentAutonomy;
  send_mode?: AgentSendMode;
  runtime?: AgentRuntime;
  enabled?: boolean;
  daily_turn_budget?: number | null;
  allowed_tools?: string[] | null;
  index_page_ids?: string[];
  playbook_page_ids?: string[];
  daily_log_enabled?: boolean;
}

export interface WritePageSearchHit {
  id: string;
  title: string;
  summary?: string;
  folder?: string;
  url?: string;
}

export interface NightlySummaryConfig {
  workspace_id: string;
  enabled: boolean;
  agent_actor_id?: string;
  automation_id?: string;
  cron_expr: string;
  timezone: string;
  max_tokens_per_run: number;
  max_tokens_per_channel: number;
  last_run_at: number;
  last_message_cutoff_at: number;
  updated_at: number;
}

export interface NightlySummaryChange {
  document_id: string;
  title: string;
  url?: string;
  kind: string;
  status: string;
}

export interface NightlySummaryRun {
  id: string;
  workspace_id: string;
  agent_actor_id?: string;
  trigger_id?: string;
  status: string;
  started_at: number;
  finished_at: number;
  cutoff_from: number;
  cutoff_to: number;
  channels_scanned: number;
  channels_skipped: number;
  tokens_used: number;
  changes: NightlySummaryChange[];
  errors: string[];
}

export interface AgentCreatePayload extends AgentProfilePatch {
  handle: string;
  display_name?: string;
}

export interface MessageApproval {
  approved_by: string;
  edited: boolean;
  draft_id?: string;
}

export type AgentDraftState =
  | "pending"
  | "sending"
  | "sent"
  | "edited_sent"
  | "discarded"
  | "failed"
  | "voided";

export interface AgentDraft {
  id: string;
  workspace_id: string;
  channel_id: string;
  thread_root_id?: string;
  agent_actor_id: string;
  body: string;
  state: AgentDraftState;
  delivery_mode?: "awen" | "external";
  external_ref?: string;
  internal?: boolean;
  edited?: boolean;
  delivery_error?: string;
  void_reason?: string;
  sending_timed_out?: boolean;
  resolved_by?: string;
  resolved_at?: number;
  message_id?: string;
  created_at: number;
}

export interface DraftSendResponse {
  draft: AgentDraft;
  message?: Message;
}

export type AgentSuggestionState = "pending" | "accepted" | "dismissed" | "expired";

export interface AgentSuggestion {
  id: string;
  workspace_id: string;
  channel_id: string;
  thread_root_id?: string;
  agent_actor_id: string;
  summary: string;
  proposed_action: string;
  state: AgentSuggestionState;
  resolved_by?: string;
  resolved_at?: number;
  created_at: number;
  expires_at?: number;
}

export interface SuggestionAcceptResponse {
  suggestion: AgentSuggestion;
  trigger?: unknown;
}

export interface AgentChannelAutonomy {
  workspace_id: string;
  agent_actor_id: string;
  channel_id: string;
  autonomy: AgentAutonomy;
  updated_by?: string;
  updated_at: number;
}

export interface ChannelAutonomyResponse {
  agent_actor_id: string;
  channel_id: string;
  override?: AgentAutonomy;
  profile_autonomy: AgentAutonomy;
  effective_autonomy: AgentAutonomy;
  updated_by?: string;
  updated_at?: number;
}

export interface AgentAutonomyListResponse {
  agent_actor_id: string;
  profile_autonomy: AgentAutonomy;
  overrides: AgentChannelAutonomy[];
}

export interface AgentStatus {
  actor_id: string;
  channel_id: string;
  thread_root_id?: string;
  state: AgentStatusState;
  detail?: string;
  updated_at: number;
  expires_at?: number;
}

export interface AgentAutomation {
  id: string;
  workspace_id: string;
  agent_actor_id: string;
  schedule: string;
  timezone: string;
  channel_id: string;
  prompt: string;
  enabled: boolean;
  next_run_at: number;
  last_run_at?: number;
  last_result?: string;
  created_by: string;
  created_at: number;
  updated_at: number;
}

export interface AgentAutomationCreate {
  agent_actor_id: string;
  schedule: string;
  timezone: string;
  channel_id: string;
  prompt: string;
  enabled?: boolean;
}

export interface AgentAutomationPatch {
  schedule?: string;
  timezone?: string;
  channel_id?: string;
  prompt?: string;
  enabled?: boolean;
}

export type ChannelNotifLevel = "all" | "mentions" | "muted";

export interface ChannelNotifPref {
  channel_id: string;
  level: ChannelNotifLevel;
  updated_at: number;
}

export interface NotificationPrefsResponse {
  dnd_until: number;
  channels: ChannelNotifPref[];
}

export interface Channel {
  id: string;
  workspace_id: string;
  kind: "public" | "private" | "dm" | "group_dm";
  name: string;
  topic: string;
  dm_key?: string;
  unread_count?: number;
  last_message_seq?: number;
  created_by: string;
  archived_at?: number;
  created_at: number;
}

export interface Attachment {
  id: string;
  workspace_id: string;
  channel_id: string;
  message_id?: string;
  uploader_id: string;
  object_key: string;
  filename: string;
  mime_type: string;
  byte_size: number;
  width?: number;
  height?: number;
  download_url?: string;
  created_at: number;
}

export interface UploadResponse {
  attachment: Attachment;
  upload_url: string;
  download_url: string;
}

export interface LinkUnfurl {
  url: string;
  title?: string;
  description?: string;
  site_name?: string;
  image_url?: string;
}

export type ExternalThreadState = "waiting" | "active" | "resolved";

export interface ExternalThread {
  app: string;
  channel: string;
  label: string;
  state: ExternalThreadState;
  url?: string;
}

export interface Message {
  id: string;
  seq: number;
  workspace_id: string;
  channel_id: string;
  thread_root_id?: string;
  also_send_to_channel?: boolean;
  author_id: string;
  body: string;
  client_nonce?: string;
  reply_count: number;
  last_reply_at?: number;
  thread_participant_ids?: string[];
  attachments?: Attachment[];
  reactions?: Reaction[];
  unfurls?: LinkUnfurl[];
  edited_at?: number;
  deleted_at?: number;
  created_at: number;
  approval?: MessageApproval | null;
  proactive?: boolean;
  external_thread?: ExternalThread | null;
  internal?: boolean;
}

export interface ThreadSummary {
  root: Message;
  channel_id: string;
  channel_name: string;
  channel_kind: Channel["kind"];
  recent_replies: Message[];
  unread: boolean;
}

export interface ActivityItem {
  id: string;
  kind: "mention" | "reaction";
  channel_id: string;
  channel_name: string;
  channel_kind: Channel["kind"];
  actor_id: string;
  emoji?: string;
  message: Message;
  created_at: number;
}

export interface BookmarkItem {
  message_id: string;
  channel_id: string;
  channel_name: string;
  channel_kind: Channel["kind"];
  created_at: number;
  message: Message;
}

export interface Reminder {
  id: string;
  workspace_id: string;
  channel_id: string;
  actor_id: string;
  text: string;
  remind_at: number;
  delivered_at?: number;
  created_at: number;
}

export interface ScheduledMessage {
  id: string;
  workspace_id: string;
  channel_id: string;
  thread_root_id?: string;
  author_id: string;
  body: string;
  send_at: number;
  sent_at?: number;
  canceled_at?: number;
  created_at: number;
}

export interface Reaction {
  message_id: string;
  actor_id: string;
  emoji: string;
  created_at: number;
}

export interface CustomEmoji {
  id: string;
  workspace_id: string;
  shortcode: string;
  object_key?: string;
  image_url: string;
  created_by: string;
  created_at: number;
}

export interface CreateCustomEmojiResponse {
  emoji: CustomEmoji;
  upload_url?: string;
}

export interface ChannelPin {
  workspace_id: string;
  channel_id: string;
  message_id: string;
  pinned_by: string;
  pinned_at: number;
  message: Message;
}

export interface ChannelMemberInfo {
  actor: Actor;
  role: string;
  joined_at: number;
}

export interface Jam {
  id: string;
  workspace_id: string;
  channel_id: string;
  livekit_room: string;
  title: string;
  status: "active" | "ended";
  started_by: string;
  started_at: number;
  ended_at?: number;
}

export interface JamTranscript {
  id: string;
  jam_id: string;
  workspace_id: string;
  channel_id: string;
  speaker_actor_id?: string;
  speaker_label: string;
  text: string;
  start_ms: number;
  end_ms: number;
  is_final: boolean;
  created_at: number;
}

export interface AwenEvent {
  seq: number;
  id: string;
  workspace_id: string;
  channel_id?: string;
  actor_id: string;
  type: string;
  payload_json: string;
  created_at: number;
}

export interface AuditLogEntry {
  id: string;
  workspace_id: string;
  actor_id: string;
  action: string;
  target_id: string;
  detail: string;
  created_at: number;
}

export interface SearchHit {
  source: "message" | "jam_transcript";
  id: string;
  channel_id: string;
  actor_id?: string;
  label?: string;
  snippet: string;
  seq?: number;
  created_at: number;
}

export interface BootstrapResponse {
  workspace: Workspace;
  actor: Actor;
  default_channel: Channel;
  token: string;
}

export interface AgentCreateResponse {
  actor: Actor;
  token: string;
  profile?: AgentProfile;
}

export interface PresenceResponse {
  online_actor_ids: string[];
  /** Online people every one of whose windows is idle. */
  away_actor_ids?: string[];
  paused_agent_ids?: string[];
}

export interface JamJoinResponse {
  jam: Jam;
  livekit_url: string;
  token: string;
}

export interface SessionConfig {
  serverUrl: string; // "" means use same-origin / Vite proxy
  token: string; // "" when authenticated via HttpOnly OIDC cookie
  mode: "cookie" | "token";
}

export type WsServerFrame =
  | { op: "hello"; actor_id: string; workspace_id: string; latest_seq: number }
  | { op: "event"; event: AwenEvent }
  | {
      op: "ephemeral";
      type: string;
      channel_id?: string;
      thread_root_id?: string;
      actor_id: string;
      label?: string;
      online?: boolean;
      away?: boolean;
      state?: AgentStatusState;
      detail?: string;
      payload?: { actor_id: string; online: boolean; away?: boolean } | AgentStatus;
      ts: number;
    }
  | { op: "pong"; ts: number };
