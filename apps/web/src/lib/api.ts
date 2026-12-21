import type {
  ActivityItem,
  Actor,
  AgentAutonomy,
  AgentAutonomyListResponse,
  AgentAutomation,
  AgentAutomationCreate,
  AgentAutomationPatch,
  AgentCreatePayload,
  AgentCreateResponse,
  AgentDraft,
  AgentProfile,
  AgentProfilePatch,
  AgentStatus,
  AgentSuggestion,
  Attachment,
  AuditLogEntry,
  AuthSessionResponse,
  AwenEvent,
  BookmarkItem,
  BootstrapResponse,
  Channel,
  ChannelAutonomyResponse,
  ChannelMemberInfo,
  ChannelNotifLevel,
  ChannelNotifPref,
  ChannelPin,
  CreateCustomEmojiResponse,
  CustomEmoji,
  DraftSendResponse,
  Jam,
  JamJoinResponse,
  JamTranscript,
  Message,
  NightlySummaryConfig,
  NightlySummaryRun,
  NotificationPrefsResponse,
  PresenceResponse,
  Reaction,
  Reminder,
  ScheduledMessage,
  SearchHit,
  SuggestionAcceptResponse,
  ThreadSummary,
  UploadResponse,
  Workspace,
  WritePageSearchHit,
} from "./types";

/** Fired on window when a cookie session gets 401: Accounts or the server ended it. */
export const SIGNED_OUT_EVENT = "awen:signed-out";

/** Largest profile picture the server accepts (it drops larger bodies without a clean response). */
export const MAX_AVATAR_BYTES = 2 * 1024 * 1024;

export class AwenApiError extends Error {
  readonly status: number;

  constructor(status: number, message: string) {
    super(message);
    this.name = "AwenApiError";
    this.status = status;
  }
}

export class AwenApi {
  readonly baseUrl: string;
  readonly token: string;

  constructor(serverUrl: string, token: string) {
    this.baseUrl = serverUrl.replace(/\/+$/, "");
    this.token = token;
  }

  private authHeaders(workspaceId?: string): Record<string, string> {
    const headers: Record<string, string> = {};
    if (this.token) {
      headers.Authorization = `Bearer ${this.token}`;
    }
    if (workspaceId) {
      headers["X-Awen-Workspace"] = workspaceId;
    }
    return headers;
  }

  private async send<T>(
    method: string,
    path: string,
    init: { body?: BodyInit; contentType?: string; workspaceId?: string },
  ): Promise<T> {
    const headers = this.authHeaders(init.workspaceId);
    if (init.contentType) {
      headers["Content-Type"] = init.contentType;
    }

    const res = await fetch(`${this.baseUrl}${path}`, {
      method,
      headers,
      credentials: "include",
      body: init.body,
    });

    if (res.status === 401 && !this.token) {
      window.dispatchEvent(new Event(SIGNED_OUT_EVENT));
    }

    const text = await res.text();
    let parsed: { error?: string } = {};
    if (text) {
      try {
        parsed = JSON.parse(text);
      } catch {
        parsed = { error: text };
      }
    }
    if (!res.ok) {
      throw new AwenApiError(res.status, parsed?.error || `HTTP ${res.status}`);
    }
    return parsed as T;
  }

  private request<T>(method: string, path: string, body?: unknown, workspaceId?: string): Promise<T> {
    return this.send<T>(method, path, {
      body: body !== undefined ? JSON.stringify(body) : undefined,
      contentType: "application/json",
      workspaceId,
    });
  }

  /** Upload a new profile picture for the signed-in actor. The body is the raw image bytes. */
  setMyAvatar(workspaceId: string, file: File | Blob) {
    if (file.size > MAX_AVATAR_BYTES) {
      return Promise.reject(new AwenApiError(413, "That image is larger than 2 MB."));
    }
    return this.send<Actor>("PUT", `/v1/workspaces/${workspaceId}/me/avatar`, {
      body: file,
      contentType: file.type || "application/octet-stream",
      workspaceId,
    });
  }

  removeMyAvatar(workspaceId: string) {
    return this.request<Actor>("DELETE", `/v1/workspaces/${workspaceId}/me/avatar`, undefined, workspaceId);
  }

  /**
   * Whether an avatar URL is served by this API (and so needs our auth to load).
   * Relative paths always are; absolute URLs only when they point at our server.
   */
  isServerUrl(url: string): boolean {
    if (!/^[a-z][a-z0-9+.-]*:/i.test(url)) return true;
    try {
      const target = new URL(url);
      const base = new URL(this.baseUrl || window.location.origin, window.location.origin);
      return target.origin === base.origin;
    } catch {
      return false;
    }
  }

  /**
   * Fetch avatar image bytes. Server URLs get the same auth as other API calls;
   * any other absolute URL is fetched anonymously, never with our bearer token.
   */
  async fetchAvatarBlob(url: string): Promise<Blob> {
    let res: Response;
    if (this.isServerUrl(url)) {
      const full = /^[a-z][a-z0-9+.-]*:/i.test(url) ? url : `${this.baseUrl}${url.startsWith("/") ? "" : "/"}${url}`;
      const ws = /\/v1\/workspaces\/([^/]+)\//.exec(url)?.[1];
      res = await fetch(full, {
        headers: this.authHeaders(ws ? decodeURIComponent(ws) : undefined),
        credentials: "include",
      });
    } else {
      res = await fetch(url, { credentials: "omit" });
    }
    if (!res.ok) {
      throw new AwenApiError(res.status, `HTTP ${res.status}`);
    }
    return res.blob();
  }

  getAuthSession() {
    return this.request<AuthSessionResponse>("GET", "/api/auth/session");
  }

  logout() {
    return this.request<{ ok: boolean; signout_url: string }>("POST", "/auth/logout", {});
  }

  listWorkspaces() {
    return this.request<{ workspaces: Workspace[] }>("GET", "/v1/workspaces");
  }

  updateWorkspace(workspaceId: string, name: string) {
    return this.request<Workspace>("PATCH", `/v1/workspaces/${workspaceId}`, { name });
  }

  listAuditLogs(workspaceId: string, limit = 100) {
    return this.request<{ audit_logs: AuditLogEntry[] }>(
      "GET",
      `/v1/workspaces/${workspaceId}/audit-logs?limit=${limit}`,
    );
  }

  health() {
    return this.request<{ ok: boolean; service: string; version: string }>("GET", "/v1/health");
  }

  bootstrap(slug: string, workspace_name: string, handle: string, display_name: string) {
    return this.request<BootstrapResponse>("POST", "/v1/auth/bootstrap", {
      slug,
      workspace_name,
      handle,
      display_name,
    });
  }

  me(workspaceId?: string) {
    return this.request<{ actor: Actor; workspace: Workspace; workspaces?: Workspace[] }>(
      "GET",
      "/v1/me",
      undefined,
      workspaceId,
    );
  }

  updateMyStatus(status_text: string, status_emoji = "", workspaceId?: string) {
    return this.request<Actor>(
      "PATCH",
      "/v1/me/status",
      { status_text, status_emoji },
      workspaceId,
    );
  }

  getNotificationPrefs(workspaceId?: string) {
    return this.request<NotificationPrefsResponse>(
      "GET",
      "/v1/me/notifications",
      undefined,
      workspaceId,
    );
  }

  setChannelNotificationLevel(channelId: string, level: ChannelNotifLevel) {
    return this.request<ChannelNotifPref>(
      "PUT",
      `/v1/channels/${channelId}/notifications`,
      { level },
    );
  }

  setDnd(payload: { dnd_until?: number; minutes?: number }, workspaceId?: string) {
    return this.request<Actor>("PATCH", "/v1/me/dnd", payload, workspaceId);
  }

  getPresence(workspaceId: string) {
    return this.request<PresenceResponse>(
      "GET",
      `/v1/workspaces/${workspaceId}/presence`,
    );
  }

  listActors(workspaceId: string) {
    return this.request<{ actors: Actor[] }>("GET", `/v1/workspaces/${workspaceId}/actors`);
  }

  listEmoji(workspaceId: string) {
    return this.request<{ emoji: CustomEmoji[] }>("GET", `/v1/workspaces/${workspaceId}/emoji`);
  }

  createEmoji(
    workspaceId: string,
    payload: {
      shortcode: string;
      image_url?: string;
      filename?: string;
      mime_type?: string;
      byte_size?: number;
    },
  ) {
    return this.request<CreateCustomEmojiResponse>(
      "POST",
      `/v1/workspaces/${workspaceId}/emoji`,
      payload,
    );
  }

  deleteEmoji(workspaceId: string, shortcode: string) {
    return this.request<{ ok: boolean; id?: string; workspace_id?: string; shortcode?: string }>(
      "DELETE",
      `/v1/workspaces/${workspaceId}/emoji/${encodeURIComponent(shortcode)}`,
    );
  }

  createAgent(workspaceId: string, payload: AgentCreatePayload) {
    return this.request<AgentCreateResponse>("POST", `/v1/workspaces/${workspaceId}/agents`, payload);
  }

  getAgentProfile(actorId: string) {
    return this.request<AgentProfile>("GET", `/v1/agents/${actorId}/profile`);
  }

  updateAgentProfile(actorId: string, patch: AgentProfilePatch) {
    return this.request<AgentProfile>("PATCH", `/v1/agents/${actorId}/profile`, patch);
  }

  listChannelDrafts(channelId: string) {
    return this.request<{ drafts: AgentDraft[] }>("GET", `/v1/channels/${channelId}/drafts`);
  }

  sendDraft(draftId: string, body?: string) {
    const payload = body !== undefined ? { body } : {};
    return this.request<DraftSendResponse>("POST", `/v1/drafts/${draftId}/send`, payload);
  }

  discardDraft(draftId: string) {
    return this.request<AgentDraft>("POST", `/v1/drafts/${draftId}/discard`, {});
  }

  listChannelSuggestions(channelId: string) {
    return this.request<{ suggestions: AgentSuggestion[] }>(
      "GET",
      `/v1/channels/${channelId}/suggestions`,
    );
  }

  acceptSuggestion(suggestionId: string) {
    return this.request<SuggestionAcceptResponse>(
      "POST",
      `/v1/suggestions/${suggestionId}/accept`,
      {},
    );
  }

  dismissSuggestion(suggestionId: string) {
    return this.request<AgentSuggestion>(
      "POST",
      `/v1/suggestions/${suggestionId}/dismiss`,
      {},
    );
  }

  listAgentAutonomy(actorId: string) {
    return this.request<AgentAutonomyListResponse>(
      "GET",
      `/v1/agents/${actorId}/autonomy`,
    );
  }

  getAgentChannelAutonomy(actorId: string, channelId: string) {
    return this.request<ChannelAutonomyResponse>(
      "GET",
      `/v1/agents/${actorId}/channels/${channelId}/autonomy`,
    );
  }

  setAgentChannelAutonomy(actorId: string, channelId: string, autonomy: AgentAutonomy | null) {
    return this.request<ChannelAutonomyResponse>(
      "PUT",
      `/v1/agents/${actorId}/channels/${channelId}/autonomy`,
      { autonomy },
    );
  }

  clearAgentChannelAutonomy(actorId: string, channelId: string) {
    return this.request<ChannelAutonomyResponse>(
      "DELETE",
      `/v1/agents/${actorId}/channels/${channelId}/autonomy`,
    );
  }

  listChannelAgentStatuses(channelId: string) {
    return this.request<{ statuses: AgentStatus[] }>("GET", `/v1/channels/${channelId}/agent-statuses`);
  }

  listAutomations(workspaceId: string, agentActorId?: string) {
    const qs = agentActorId ? `?agent_actor_id=${encodeURIComponent(agentActorId)}` : "";
    return this.request<{ automations: AgentAutomation[] }>(
      "GET",
      `/v1/workspaces/${workspaceId}/automations${qs}`,
    );
  }

  createAutomation(workspaceId: string, payload: AgentAutomationCreate) {
    return this.request<AgentAutomation>("POST", `/v1/workspaces/${workspaceId}/automations`, payload);
  }

  updateAutomation(automationId: string, patch: AgentAutomationPatch) {
    return this.request<AgentAutomation>("PATCH", `/v1/automations/${automationId}`, patch);
  }

  deleteAutomation(automationId: string) {
    return this.request<{ ok: boolean }>("DELETE", `/v1/automations/${automationId}`);
  }

  runAutomationNow(automationId: string) {
    return this.request<{ automation: AgentAutomation; event: AwenEvent }>(
      "POST",
      `/v1/automations/${automationId}/run`,
      {},
    );
  }

  revokeActor(workspaceId: string, actorId: string) {
    return this.request<{ revoked_actor_ids: string[] }>(
      "DELETE",
      `/v1/workspaces/${workspaceId}/actors/${actorId}`,
    );
  }

  listChannels(workspaceId: string, includeArchived = false) {
    const qs = includeArchived ? "?include_archived=true" : "";
    return this.request<{ channels: Channel[] }>("GET", `/v1/workspaces/${workspaceId}/channels${qs}`);
  }

  createChannel(workspaceId: string, name: string, kind: Channel["kind"], topic: string) {
    return this.request<Channel>("POST", `/v1/workspaces/${workspaceId}/channels`, {
      name,
      kind,
      topic,
    });
  }

  updateChannel(channelId: string, patch: { name?: string; topic?: string; archived?: boolean }) {
    return this.request<Channel>("PATCH", `/v1/channels/${channelId}`, patch);
  }

  createOrGetDm(workspaceId: string, participant_actor_ids: string[]) {
    return this.request<Channel>("POST", `/v1/workspaces/${workspaceId}/dms`, {
      participant_actor_ids,
    });
  }

  addChannelMember(channelId: string, actor_id: string, role = "member") {
    return this.request<AwenEvent>("POST", `/v1/channels/${channelId}/members`, {
      actor_id,
      role,
    });
  }

  listChannelMembers(channelId: string) {
    return this.request<{ members: ChannelMemberInfo[] }>("GET", `/v1/channels/${channelId}/members`);
  }

  removeChannelMember(channelId: string, actorId: string) {
    return this.request<AwenEvent>("DELETE", `/v1/channels/${channelId}/members/${actorId}`);
  }

  listChannelPins(channelId: string) {
    return this.request<{ pins: ChannelPin[] }>("GET", `/v1/channels/${channelId}/pins`);
  }

  pinMessage(channelId: string, messageId: string) {
    return this.request<ChannelPin>("POST", `/v1/channels/${channelId}/pins/${messageId}`, {});
  }

  unpinMessage(channelId: string, messageId: string) {
    return this.request<AwenEvent>("DELETE", `/v1/channels/${channelId}/pins/${messageId}`);
  }

  listChannelFiles(channelId: string) {
    return this.request<{ files: Attachment[] }>("GET", `/v1/channels/${channelId}/files`);
  }

  listMessages(
    channelId: string,
    opts?: { thread_root_id?: string; before_seq?: number; around_seq?: number; limit?: number },
  ) {
    const q = new URLSearchParams();
    if (opts?.thread_root_id) q.set("thread_root_id", opts.thread_root_id);
    if (opts?.before_seq) q.set("before_seq", String(opts.before_seq));
    if (opts?.around_seq) q.set("around_seq", String(opts.around_seq));
    if (opts?.limit) q.set("limit", String(opts.limit));
    const qs = q.toString() ? `?${q.toString()}` : "";
    return this.request<{ messages: Message[]; has_more?: boolean }>(
      "GET",
      `/v1/channels/${channelId}/messages${qs}`,
    );
  }

  listThreads(workspaceId: string, limit = 30) {
    return this.request<{ threads: ThreadSummary[] }>("GET", `/v1/workspaces/${workspaceId}/threads?limit=${limit}`);
  }

  listActivity(workspaceId: string, limit = 50) {
    return this.request<{ items: ActivityItem[] }>("GET", `/v1/workspaces/${workspaceId}/activity?limit=${limit}`);
  }

  listBookmarks(workspaceId?: string) {
    return this.request<{ bookmarks: BookmarkItem[] }>("GET", "/v1/me/bookmarks", undefined, workspaceId);
  }

  addBookmark(messageId: string, workspaceId?: string) {
    return this.request<BookmarkItem>("POST", `/v1/me/bookmarks/${messageId}`, {}, workspaceId);
  }

  removeBookmark(messageId: string, workspaceId?: string) {
    return this.request<{ ok: boolean }>("DELETE", `/v1/me/bookmarks/${messageId}`, undefined, workspaceId);
  }

  listStars(workspaceId?: string) {
    return this.request<{ channel_ids: string[] }>("GET", "/v1/me/stars", undefined, workspaceId);
  }

  starChannel(channelId: string, workspaceId?: string) {
    return this.request<{ channel_id: string; starred: boolean }>(
      "POST",
      `/v1/me/stars/${channelId}`,
      {},
      workspaceId,
    );
  }

  unstarChannel(channelId: string, workspaceId?: string) {
    return this.request<{ channel_id: string; starred: boolean }>(
      "DELETE",
      `/v1/me/stars/${channelId}`,
      undefined,
      workspaceId,
    );
  }

  listReminders(workspaceId?: string) {
    return this.request<{ reminders: Reminder[] }>("GET", "/v1/me/reminders", undefined, workspaceId);
  }

  createReminder(
    payload: { channel_id: string; text: string; remind_at: number },
    workspaceId?: string,
  ) {
    return this.request<Reminder>("POST", "/v1/me/reminders", payload, workspaceId);
  }

  deleteReminder(reminderId: string, workspaceId?: string) {
    return this.request<{ ok: boolean }>("DELETE", `/v1/me/reminders/${reminderId}`, undefined, workspaceId);
  }

  listScheduledMessages(workspaceId?: string) {
    return this.request<{ scheduled_messages: ScheduledMessage[] }>(
      "GET",
      "/v1/me/scheduled",
      undefined,
      workspaceId,
    );
  }

  scheduleMessage(
    channelId: string,
    payload: { body: string; send_at: number; thread_root_id?: string },
  ) {
    return this.request<ScheduledMessage>("POST", `/v1/channels/${channelId}/scheduled`, {
      body: payload.body,
      send_at: payload.send_at,
      thread_root_id: payload.thread_root_id ?? "",
    });
  }

  cancelScheduledMessage(scheduledId: string, workspaceId?: string) {
    return this.request<{ ok: boolean }>("DELETE", `/v1/me/scheduled/${scheduledId}`, undefined, workspaceId);
  }

  postMessage(
    channelId: string,
    body: string,
    opts?: {
      thread_root_id?: string;
      also_send_to_channel?: boolean;
      internal?: boolean;
      client_nonce?: string;
      attachment_ids?: string[];
    },
  ) {
    return this.request<Message>("POST", `/v1/channels/${channelId}/messages`, {
      body,
      thread_root_id: opts?.thread_root_id ?? "",
      also_send_to_channel: opts?.internal ? false : (opts?.also_send_to_channel ?? false),
      ...(opts?.internal ? { internal: true } : {}),
      client_nonce: opts?.client_nonce ?? `web_${Date.now()}_${Math.random().toString(36).slice(2, 8)}`,
      attachment_ids: opts?.attachment_ids ?? [],
    });
  }

  createUpload(
    channelId: string,
    meta: { filename: string; mime_type: string; byte_size: number; width?: number; height?: number },
  ) {
    return this.request<UploadResponse>("POST", `/v1/channels/${channelId}/uploads`, meta);
  }

  async uploadFile(channelId: string, file: File): Promise<UploadResponse> {
    const res = await this.createUpload(channelId, {
      filename: file.name || "pasted-file",
      mime_type: file.type || "application/octet-stream",
      byte_size: file.size,
    });
    const put = await fetch(res.upload_url, {
      method: "PUT",
      body: file,
    });
    if (!put.ok) {
      throw new Error(`Object storage upload failed (HTTP ${put.status})`);
    }
    return res;
  }

  editMessage(messageId: string, body: string) {
    return this.request<Message>("PATCH", `/v1/messages/${messageId}`, { body });
  }

  deleteMessage(messageId: string) {
    return this.request<AwenEvent>("DELETE", `/v1/messages/${messageId}`);
  }

  addReaction(messageId: string, emoji: string) {
    return this.request<Reaction>("POST", `/v1/messages/${messageId}/reactions`, { emoji });
  }

  removeReaction(messageId: string, emoji: string) {
    return this.request<AwenEvent>("DELETE", `/v1/messages/${messageId}/reactions/${encodeURIComponent(emoji)}`);
  }

  dismissUnfurls(messageId: string) {
    return this.request<AwenEvent>("DELETE", `/v1/messages/${messageId}/unfurls`);
  }

  sendTyping(channelId: string, opts?: { thread_root_id?: string; label?: string }) {
    const body: Record<string, string> = {};
    if (opts?.thread_root_id) body.thread_root_id = opts.thread_root_id;
    if (opts?.label) body.label = opts.label;
    return this.request<{ ok: boolean }>("POST", `/v1/channels/${channelId}/typing`, body);
  }

  markRead(channelId: string, last_read_seq: number) {
    return this.request("POST", `/v1/channels/${channelId}/read`, {
      last_read_seq,
      manual_unread: false,
    });
  }

  search(workspaceId: string, query: string, channelId?: string) {
    const q = new URLSearchParams({ q: query });
    if (channelId) q.set("channel_id", channelId);
    return this.request<{ hits: SearchHit[] }>("GET", `/v1/workspaces/${workspaceId}/search?${q.toString()}`);
  }

  listEvents(workspaceId: string, afterSeq = 0, limit = 200) {
    return this.request<{ events: AwenEvent[] }>(
      "GET",
      `/v1/workspaces/${workspaceId}/events?after_seq=${afterSeq}&limit=${limit}`,
    );
  }

  getActiveJam(channelId: string) {
    return this.request<{ active: boolean; jam: Jam }>("GET", `/v1/channels/${channelId}/jams`);
  }

  startOrJoinJam(channelId: string, title?: string) {
    return this.request<JamJoinResponse>("POST", `/v1/channels/${channelId}/jams`, {
      title: title ?? "",
    });
  }

  endJam(jamId: string) {
    return this.request<Jam>("POST", `/v1/jams/${jamId}/end`, {});
  }

  listJamTranscripts(jamId: string) {
    return this.request<{ transcripts: JamTranscript[] }>("GET", `/v1/jams/${jamId}/transcripts`);
  }

  postJamTranscript(
    jamId: string,
    payload: {
      speaker_actor_id?: string;
      speaker_label: string;
      text: string;
      start_ms: number;
      end_ms: number;
      is_final?: boolean;
    },
  ) {
    return this.request<JamTranscript>("POST", `/v1/jams/${jamId}/transcripts`, {
      ...payload,
      is_final: payload.is_final ?? true,
    });
  }

  searchAgentWritePages(agentId: string, query: string) {
    const q = new URLSearchParams({ q: query });
    return this.request<{
      results: WritePageSearchHit[] | null;
      write_url?: string;
      configured: boolean;
    }>("GET", `/v1/agents/${agentId}/write-pages/search?${q.toString()}`);
  }

  getNightlySummary(workspaceId: string) {
    return this.request<{
      config: NightlySummaryConfig;
      runs: NightlySummaryRun[];
      write_url?: string;
    }>("GET", `/v1/workspaces/${workspaceId}/nightly-summary`);
  }

  updateNightlySummary(
    workspaceId: string,
    patch: {
      enabled?: boolean;
      agent_actor_id?: string | null;
      cron_expr?: string;
      timezone?: string;
      max_tokens_per_run?: number;
      max_tokens_per_channel?: number;
    },
  ) {
    return this.request<NightlySummaryConfig>("PATCH", `/v1/workspaces/${workspaceId}/nightly-summary`, patch);
  }

  runNightlySummaryNow(workspaceId: string) {
    return this.request<{ dispatched: boolean; automation_id: string; event_seq: number }>(
      "POST",
      `/v1/workspaces/${workspaceId}/nightly-summary/run-now`,
      {},
    );
  }
}
