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
      actor_id: string;
      online?: boolean;
      payload?: { actor_id: string; online: boolean };
      ts: number;
    }
  | { op: "pong"; ts: number };
