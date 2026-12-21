import { useEffect, useMemo, useState } from "react";
import {
  Activity,
  Bot,
  ExternalLink,
  FileText,
  Hash,
  Lock,
  MessageCircle,
  Paperclip,
  PauseCircle,
  Pin,
  PinOff,
  Search,
  Settings,
  UserMinus,
  UserPlus,
  Users,
  X,
} from "lucide-react";
import type { AwenApi } from "../lib/api";
import {
  AUTONOMY_OPTIONS,
  formatAgentStatusVerb,
  formatAutonomy,
  getAgentRoleSummary,
} from "../lib/agents";
import type {
  Actor,
  AgentAutonomy,
  AgentProfile,
  AgentStatus,
  Attachment,
  Channel,
  ChannelAutonomyResponse,
  ChannelMemberInfo,
  ChannelPin,
  CustomEmoji,
} from "../lib/types";
import { UNKNOWN_ACTOR_NAME } from "../lib/types";
import { MarkdownBody } from "./MarkdownBody";

export type ChannelDetailsTab = "pins" | "members" | "files";

interface ChannelDetailsDrawerProps {
  api: AwenApi;
  channel: Channel;
  activeTab: ChannelDetailsTab;
  onTabChange: (tab: ChannelDetailsTab) => void;
  pins: ChannelPin[];
  actorsById: Record<string, Actor>;
  agentProfilesById?: Record<string, AgentProfile>;
  pausedAgentIds?: Set<string>;
  agentStatuses?: AgentStatus[];
  customEmojiMap?: Record<string, CustomEmoji>;
  meId?: string;
  isWorkspaceAdmin?: boolean;
  membersRefreshTick: number;
  filesRefreshTick: number;
  autonomyVersion?: number;
  onUnpin: (messageId: string) => Promise<void>;
  onOpenAddMember: () => void;
  onOpenDirectMessage: (actor: Actor) => void;
  onInspectAgent?: (actorId: string) => void;
  onOpenAgentSettings?: (actor: Actor) => void;
  onJumpToMessage?: (messageId: string) => void;
  onMentionClick?: (handle: string) => void;
  onChannelClick?: (channelName: string) => void;
  onOpenImage?: (attachment: Attachment, allImages?: Attachment[]) => void;
  onClose: () => void;
}

function formatDateTime(unixSec: number): string {
  if (!unixSec) return "";
  const d = new Date(unixSec * 1000);
  return d.toLocaleString([], { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" });
}

function formatBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

export function ChannelDetailsDrawer({
  api,
  channel,
  activeTab,
  onTabChange,
  pins,
  actorsById,
  agentProfilesById = {},
  pausedAgentIds,
  agentStatuses = [],
  customEmojiMap,
  meId,
  isWorkspaceAdmin = false,
  membersRefreshTick,
  filesRefreshTick,
  autonomyVersion = 0,
  onUnpin,
  onOpenAddMember,
  onOpenDirectMessage,
  onInspectAgent,
  onOpenAgentSettings,
  onJumpToMessage,
  onMentionClick,
  onChannelClick,
  onOpenImage,
  onClose,
}: ChannelDetailsDrawerProps) {
  const [members, setMembers] = useState<ChannelMemberInfo[]>([]);
  const [membersLoading, setMembersLoading] = useState(false);
  const [memberFilter, setMemberFilter] = useState("");
  const [removingId, setRemovingId] = useState<string | null>(null);
  const [memberError, setMemberError] = useState("");

  const [files, setFiles] = useState<Attachment[]>([]);
  const [filesLoading, setFilesLoading] = useState(false);
  const [unpinningId, setUnpinningId] = useState<string | null>(null);

  const [autonomyByAgentId, setAutonomyByAgentId] = useState<Record<string, ChannelAutonomyResponse>>({});
  const [savingAutonomyAgentIds, setSavingAutonomyAgentIds] = useState<Set<string>>(() => new Set());

  useEffect(() => {
    let cancelled = false;
    setMembersLoading(true);
    setMemberError("");
    api
      .listChannelMembers(channel.id)
      .then((res) => {
        if (!cancelled) setMembers(res.members ?? []);
      })
      .catch((err) => {
        if (!cancelled) {
          setMembers([]);
          setMemberError(err instanceof Error ? err.message : "Failed to load members");
        }
      })
      .finally(() => {
        if (!cancelled) setMembersLoading(false);
      });
    return () => {
      cancelled = true;
    };
  }, [api, channel.id, membersRefreshTick]);

  useEffect(() => {
    let cancelled = false;
    setFilesLoading(true);
    api
      .listChannelFiles(channel.id)
      .then((res) => {
        if (!cancelled) setFiles(res.files ?? []);
      })
      .catch(() => {
        if (!cancelled) setFiles([]);
      })
      .finally(() => {
        if (!cancelled) setFilesLoading(false);
      });
    return () => {
      cancelled = true;
    };
  }, [api, channel.id, filesRefreshTick]);

  useEffect(() => {
    setMemberFilter("");
    setMemberError("");
    setAutonomyByAgentId({});
    setSavingAutonomyAgentIds(new Set());
  }, [channel.id]);

  const activeAgentIdsKey = useMemo(
    () =>
      members
        .filter((m) => m.actor.kind === "agent" && m.actor.status === "active")
        .map((m) => m.actor.id)
        .sort()
        .join(","),
    [members],
  );

  useEffect(() => {
    if (activeTab !== "members" || !activeAgentIdsKey) return;
    const ids = activeAgentIdsKey.split(",").filter(Boolean);
    let cancelled = false;
    Promise.all(
      ids.map((agentId) =>
        api
          .getAgentChannelAutonomy(agentId, channel.id)
          .then((res) => [agentId, res] as const)
          .catch(() => null),
      ),
    ).then((entries) => {
      if (cancelled) return;
      const next: Record<string, ChannelAutonomyResponse> = {};
      for (const entry of entries) {
        if (entry) next[entry[0]] = entry[1];
      }
      setAutonomyByAgentId(next);
    });
    return () => {
      cancelled = true;
    };
  }, [api, channel.id, activeTab, activeAgentIdsKey, autonomyVersion]);

  async function handleAgentChannelAutonomyChange(agentId: string, nextValue: string) {
    setSavingAutonomyAgentIds((prev) => {
      const next = new Set(prev);
      next.add(agentId);
      return next;
    });
    setMemberError("");
    try {
      const resp =
        nextValue === ""
          ? await api.clearAgentChannelAutonomy(agentId, channel.id)
          : await api.setAgentChannelAutonomy(agentId, channel.id, nextValue as AgentAutonomy);
      setAutonomyByAgentId((prev) => ({ ...prev, [agentId]: resp }));
    } catch (err) {
      setMemberError(err instanceof Error ? err.message : "Failed to update channel autonomy");
    } finally {
      setSavingAutonomyAgentIds((prev) => {
        if (!prev.has(agentId)) return prev;
        const next = new Set(prev);
        next.delete(agentId);
        return next;
      });
    }
  }

  const filteredMembers = useMemo(() => {
    const q = memberFilter.trim().toLowerCase();
    if (!q) return members;
    return members.filter(
      (m) =>
        m.actor.display_name.toLowerCase().includes(q) ||
        m.actor.handle.toLowerCase().includes(q) ||
        m.role.toLowerCase().includes(q),
    );
  }, [members, memberFilter]);

  const humanMembers = useMemo(
    () => filteredMembers.filter((m) => m.actor.kind !== "agent"),
    [filteredMembers],
  );
  const agentMembers = useMemo(
    () => filteredMembers.filter((m) => m.actor.kind === "agent"),
    [filteredMembers],
  );

  const liveStatusByAgent = useMemo(() => {
    const map: Record<string, AgentStatus> = {};
    for (const st of agentStatuses) {
      if (st.state !== "idle") map[st.actor_id] = st;
    }
    return map;
  }, [agentStatuses]);

  const imageFiles = useMemo(
    () => files.filter((f) => f.mime_type.startsWith("image/") && Boolean(f.download_url)),
    [files],
  );
  const docFiles = useMemo(
    () => files.filter((f) => !f.mime_type.startsWith("image/") || !f.download_url),
    [files],
  );

  async function handleRemoveMember(actorId: string) {
    setRemovingId(actorId);
    setMemberError("");
    try {
      await api.removeChannelMember(channel.id, actorId);
      setMembers((prev) => prev.filter((m) => m.actor.id !== actorId));
    } catch (err) {
      setMemberError(err instanceof Error ? err.message : "Failed to remove member");
    } finally {
      setRemovingId(null);
    }
  }

  async function handleUnpin(messageId: string) {
    setUnpinningId(messageId);
    try {
      await onUnpin(messageId);
    } finally {
      setUnpinningId(null);
    }
  }

  const isGroupDm = channel.kind === "group_dm";
  const isDm = channel.kind === "dm" || isGroupDm;
  const isPrivate = channel.kind === "private";

  return (
    <aside className="drawer" aria-label="Channel Details">
      <div className="drawer-header">
        <div style={{ minWidth: 0 }}>
          <div style={{ display: "flex", alignItems: "center", gap: 6, fontWeight: 700, fontSize: 14 }}>
            {isGroupDm ? <Users size={15} /> : isDm ? <MessageCircle size={15} /> : isPrivate ? <Lock size={15} /> : <Hash size={15} />}
            <span style={{ overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>
              {channel.name}
            </span>
          </div>
          <div
            style={{
              fontSize: 11.5,
              color: "var(--text-muted)",
              overflow: "hidden",
              textOverflow: "ellipsis",
              whiteSpace: "nowrap",
            }}
          >
            {channel.topic || (isPrivate ? "Private channel" : isGroupDm ? "Group DM" : isDm ? "Direct message" : "Public channel")}
          </div>
        </div>
        <button type="button" className="icon-btn" title="Close details" onClick={onClose}>
          <X size={16} />
        </button>
      </div>

      <div className="details-tabs" role="tablist" aria-label="Channel details sections">
        <button
          type="button"
          role="tab"
          aria-selected={activeTab === "pins"}
          className={`details-tab ${activeTab === "pins" ? "active" : ""}`}
          onClick={() => onTabChange("pins")}
        >
          <Pin size={13} />
          <span>Pins</span>
          {pins.length > 0 && <span className="details-tab-count">{pins.length}</span>}
        </button>
        <button
          type="button"
          role="tab"
          aria-selected={activeTab === "members"}
          className={`details-tab ${activeTab === "members" ? "active" : ""}`}
          onClick={() => onTabChange("members")}
        >
          <Users size={13} />
          <span>Members</span>
          {members.length > 0 && <span className="details-tab-count">{members.length}</span>}
        </button>
        <button
          type="button"
          role="tab"
          aria-selected={activeTab === "files"}
          className={`details-tab ${activeTab === "files" ? "active" : ""}`}
          onClick={() => onTabChange("files")}
        >
          <Paperclip size={13} />
          <span>Files</span>
          {files.length > 0 && <span className="details-tab-count">{files.length}</span>}
        </button>
      </div>

      <div className="drawer-body">
        {activeTab === "pins" && (
          <>
            {pins.length === 0 ? (
              <div className="details-empty">
                <Pin size={22} />
                <div className="details-empty-title">No pinned messages yet</div>
                <p>Hover any message in this channel and click the pin icon to keep key decisions and links handy.</p>
              </div>
            ) : (
              pins.map((pin) => {
                const msg = pin.message;
                const author = actorsById[msg.author_id];
                const pinnedBy = actorsById[pin.pinned_by];
                const isAgent = author?.kind === "agent";
                return (
                  <div key={pin.message_id} className="pin-card">
                    <div className="pin-card-head">
                      <div style={{ display: "flex", alignItems: "center", gap: 8, minWidth: 0 }}>
                        <div className={`avatar ${isAgent ? "agent" : ""}`}>
                          {isAgent ? <Bot size={13} /> : (author?.display_name ?? "?").slice(0, 1).toUpperCase()}
                        </div>
                        <div style={{ minWidth: 0 }}>
                          <div style={{ display: "flex", alignItems: "center", gap: 5 }}>
                            <span className="message-author" style={{ fontSize: 13 }}>
                              {author?.display_name ?? UNKNOWN_ACTOR_NAME}
                            </span>
                            {isAgent && (
                              <span className="badge badge-agent">
                                <Bot size={9} /> Agent
                              </span>
                            )}
                          </div>
                          <div style={{ fontSize: 11, color: "var(--text-muted)" }}>
                            {formatDateTime(msg.created_at)}
                          </div>
                        </div>
                      </div>
                      <button
                        type="button"
                        className="icon-btn"
                        title="Unpin message"
                        disabled={unpinningId === pin.message_id}
                        onClick={() => void handleUnpin(pin.message_id)}
                      >
                        <PinOff size={13} />
                      </button>
                    </div>

                    {msg.body && (
                      <div style={{ marginTop: 6 }}>
                        <MarkdownBody
                          text={msg.body}
                          customEmojiMap={customEmojiMap}
                          onMentionClick={onMentionClick}
                          onChannelClick={onChannelClick}
                        />
                      </div>
                    )}

                    {msg.attachments && msg.attachments.length > 0 && (
                      <div className="attachments-grid" style={{ marginTop: 6 }}>
                        {msg.attachments.map((att) =>
                          att.mime_type.startsWith("image/") && att.download_url ? (
                            <a
                              key={att.id}
                              href={att.download_url}
                              target="_blank"
                              rel="noreferrer"
                              className="attachment-image-link"
                              style={{ maxWidth: "100%" }}
                              title={att.filename}
                              onClick={(e) => {
                                if (onOpenImage && !e.metaKey && !e.ctrlKey && !e.shiftKey) {
                                  e.preventDefault();
                                  onOpenImage(att);
                                }
                              }}
                            >
                              <img src={att.download_url} alt={att.filename} loading="lazy" />
                            </a>
                          ) : (
                            <a
                              key={att.id}
                              href={att.download_url || "#"}
                              target="_blank"
                              rel="noreferrer"
                              className="attachment-file-card"
                            >
                              <FileText size={13} color="#7c6cff" />
                              <span>{att.filename}</span>
                            </a>
                          ),
                        )}
                      </div>
                    )}

                    <div className="pin-card-foot">
                      <span>
                        Pinned by {pinnedBy?.display_name ?? pin.pinned_by} · {formatDateTime(pin.pinned_at)}
                      </span>
                      {onJumpToMessage && (
                        <button
                          type="button"
                          className="pin-jump-btn"
                          onClick={() => onJumpToMessage(pin.message_id)}
                        >
                          Jump
                        </button>
                      )}
                    </div>
                  </div>
                );
              })
            )}
          </>
        )}

        {activeTab === "members" && (
          <>
            <div className="details-section-bar">
              <div>
                <div style={{ fontSize: 12.5, fontWeight: 600 }}>
                  {members.length} {members.length === 1 ? "member" : "members"}
                </div>
                <div style={{ fontSize: 11.5, color: "var(--text-muted)" }}>
                  {isPrivate
                    ? "Private channel · invited humans & agents"
                    : isDm
                      ? "Direct message participants"
                      : "Public channel · all workspace members"}
                </div>
              </div>
              {!isDm && (
                <button type="button" className="btn btn-sm btn-primary" onClick={onOpenAddMember}>
                  <UserPlus size={13} /> Add Member
                </button>
              )}
            </div>

            {memberError && <div className="error-banner" style={{ marginBottom: 0 }}>{memberError}</div>}

            {members.length > 5 && (
              <div className="details-search-wrap">
                <Search size={13} color="var(--text-muted)" />
                <input
                  className="details-search-input"
                  placeholder="Filter members..."
                  value={memberFilter}
                  onChange={(e) => setMemberFilter(e.target.value)}
                />
              </div>
            )}

            {membersLoading && members.length === 0 ? (
              <div style={{ fontSize: 12.5, color: "var(--text-muted)", padding: 8 }}>Loading members...</div>
            ) : filteredMembers.length === 0 ? (
              <div className="details-empty">
                <Users size={22} />
                <div className="details-empty-title">No matching members</div>
              </div>
            ) : (
              <div className="details-member-list">
                {agentMembers.length > 0 && (
                  <>
                    <div className="details-group-label">Agents ({agentMembers.length})</div>
                    {agentMembers.map((m) => {
                      const profile = agentProfilesById[m.actor.id];
                      const autonomyInfo = autonomyByAgentId[m.actor.id];
                      const profileAutonomy = profile?.autonomy ?? autonomyInfo?.profile_autonomy ?? "on_request";
                      const overrideValue = autonomyInfo?.override ?? "";
                      const effectiveAutonomy = overrideValue || profileAutonomy;
                      const isPaused =
                        m.actor.status === "active" &&
                        (profile ? !profile.enabled : Boolean(pausedAgentIds?.has(m.actor.id)));
                      const liveSt = !isPaused ? liveStatusByAgent[m.actor.id] : undefined;
                      const owner = m.actor.owner_actor_id ? actorsById[m.actor.owner_actor_id] : undefined;
                      const roleLine = getAgentRoleSummary(profile, 58);
                      const canManage =
                        m.actor.status === "active" &&
                        Boolean(meId && (isWorkspaceAdmin || m.actor.owner_actor_id === meId));
                      return (
                        <div key={m.actor.id} className="details-agent-member-item">
                          <div className="details-member-row">
                            <button
                              type="button"
                              className="details-member-main"
                              title={`Inspect ${m.actor.display_name}`}
                              onClick={() => {
                                if (onInspectAgent) onInspectAgent(m.actor.id);
                                else onOpenDirectMessage(m.actor);
                              }}
                            >
                              <span className="avatar-wrap">
                                <div className="avatar agent">
                                  <Bot size={13} />
                                </div>
                                <span
                                  className={`presence-dot sm ${isPaused ? "paused" : liveSt ? "working" : "agent"}`}
                                />
                              </span>
                              <div style={{ minWidth: 0, flex: 1 }}>
                                <div style={{ display: "flex", alignItems: "center", gap: 5, flexWrap: "wrap" }}>
                                  <span className="details-member-name">{m.actor.display_name}</span>
                                  <span className="badge badge-agent">
                                    <Bot size={9} /> AI
                                  </span>
                                  {isPaused ? (
                                    <span className="badge badge-paused">
                                      <PauseCircle size={9} /> Paused
                                    </span>
                                  ) : liveSt ? (
                                    <span className="badge badge-working">
                                      <Activity size={9} /> {formatAgentStatusVerb(liveSt.state)}…
                                    </span>
                                  ) : null}
                                </div>
                                <div style={{ fontSize: 11.5, color: "var(--text-muted)", overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>
                                  @{m.actor.handle}
                                  {` · ${formatAutonomy(effectiveAutonomy)}${overrideValue ? " (override)" : ""}`}
                                  {owner ? ` · by @${owner.handle}` : ""}
                                </div>
                                {roleLine && (
                                  <div className="details-member-role-line">{roleLine}</div>
                                )}
                              </div>
                            </button>
                            {canManage && onOpenAgentSettings && (
                              <button
                                type="button"
                                className="icon-btn"
                                title={`Agent settings for ${m.actor.display_name}`}
                                onClick={() => onOpenAgentSettings(m.actor)}
                              >
                                <Settings size={13} />
                              </button>
                            )}
                            {isPrivate && (
                              <button
                                type="button"
                                className="icon-btn details-remove-btn"
                                title={`Remove ${m.actor.display_name}`}
                                disabled={removingId === m.actor.id}
                                onClick={() => void handleRemoveMember(m.actor.id)}
                              >
                                <UserMinus size={14} />
                              </button>
                            )}
                          </div>
                          {canManage && (
                            <div className="details-agent-autonomy-row">
                              <span className="details-agent-autonomy-label">Channel autonomy</span>
                              <select
                                className="select details-autonomy-select"
                                aria-label={`Channel autonomy for ${m.actor.display_name}`}
                                value={overrideValue}
                                disabled={savingAutonomyAgentIds.has(m.actor.id)}
                                onChange={(e) =>
                                  void handleAgentChannelAutonomyChange(m.actor.id, e.target.value)
                                }
                              >
                                <option value="">Default ({formatAutonomy(profileAutonomy)})</option>
                                {AUTONOMY_OPTIONS.map((opt) => (
                                  <option key={opt.value} value={opt.value}>
                                    {opt.label}
                                  </option>
                                ))}
                              </select>
                            </div>
                          )}
                        </div>
                      );
                    })}
                  </>
                )}

                {humanMembers.length > 0 && (
                  <>
                    {agentMembers.length > 0 && (
                      <div className="details-group-label" style={{ marginTop: 8 }}>
                        People ({humanMembers.length})
                      </div>
                    )}
                    {humanMembers.map((m) => {
                      const isSelf = m.actor.id === meId;
                      return (
                        <div key={m.actor.id} className="details-member-row">
                          <button
                            type="button"
                            className="details-member-main"
                            title={isSelf ? "You" : `Direct message ${m.actor.display_name}`}
                            onClick={() => {
                              if (!isSelf) onOpenDirectMessage(m.actor);
                            }}
                          >
                            <div className="avatar">
                              {m.actor.display_name.slice(0, 1).toUpperCase()}
                            </div>
                            <div style={{ minWidth: 0, flex: 1 }}>
                              <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
                                <span className="details-member-name">
                                  {m.actor.display_name}
                                  {isSelf ? " (you)" : ""}
                                </span>
                                {(m.role === "owner" || m.role === "admin") && (
                                  <span className="details-role-pill">{m.role}</span>
                                )}
                              </div>
                              <div style={{ fontSize: 11.5, color: "var(--text-muted)" }}>@{m.actor.handle}</div>
                            </div>
                          </button>

                          {isPrivate && (
                            <button
                              type="button"
                              className="icon-btn details-remove-btn"
                              title={isSelf ? "Leave private channel" : `Remove ${m.actor.display_name}`}
                              disabled={removingId === m.actor.id}
                              onClick={() => void handleRemoveMember(m.actor.id)}
                            >
                              <UserMinus size={14} />
                            </button>
                          )}
                        </div>
                      );
                    })}
                  </>
                )}
              </div>
            )}
          </>
        )}

        {activeTab === "files" && (
          <>
            {filesLoading && files.length === 0 ? (
              <div style={{ fontSize: 12.5, color: "var(--text-muted)", padding: 8 }}>Loading shared files...</div>
            ) : files.length === 0 ? (
              <div className="details-empty">
                <Paperclip size={22} />
                <div className="details-empty-title">No shared files yet</div>
                <p>Images and documents uploaded in this channel will be collected here for quick access.</p>
              </div>
            ) : (
              <>
                {imageFiles.length > 0 && (
                  <div>
                    <div className="details-group-label">Images ({imageFiles.length})</div>
                    <div className="details-image-grid">
                      {imageFiles.map((img) => {
                        const uploader = actorsById[img.uploader_id];
                        return (
                          <a
                            key={img.id}
                            href={img.download_url}
                            target="_blank"
                            rel="noreferrer"
                            className="details-image-tile"
                            title={`${img.filename} · ${formatBytes(img.byte_size)} · ${uploader?.display_name ?? img.uploader_id}`}
                            onClick={(e) => {
                              if (onOpenImage && !e.metaKey && !e.ctrlKey && !e.shiftKey) {
                                e.preventDefault();
                                onOpenImage(img, imageFiles);
                              }
                            }}
                          >
                            <img src={img.download_url} alt={img.filename} loading="lazy" />
                            <span className="details-image-caption">{img.filename}</span>
                          </a>
                        );
                      })}
                    </div>
                  </div>
                )}

                {docFiles.length > 0 && (
                  <div>
                    <div className="details-group-label">Files ({docFiles.length})</div>
                    <div className="details-file-list">
                      {docFiles.map((file) => {
                        const uploader = actorsById[file.uploader_id];
                        return (
                          <a
                            key={file.id}
                            href={file.download_url || "#"}
                            target="_blank"
                            rel="noreferrer"
                            className="details-file-card"
                          >
                            <div className="details-file-icon">
                              <FileText size={16} color="#7c6cff" />
                            </div>
                            <div style={{ minWidth: 0, flex: 1 }}>
                              <div className="details-file-name">{file.filename}</div>
                              <div className="details-file-meta">
                                {formatBytes(file.byte_size)} · {uploader?.display_name ?? file.uploader_id} ·{" "}
                                {formatDateTime(file.created_at)}
                              </div>
                            </div>
                            <ExternalLink size={13} color="var(--text-muted)" />
                          </a>
                        );
                      })}
                    </div>
                  </div>
                )}
              </>
            )}
          </>
        )}
      </div>
    </aside>
  );
}
