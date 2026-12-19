import { useCallback, useEffect, useMemo, useState, type FormEvent } from "react";
import {
  Archive,
  ArchiveRestore,
  BookOpen,
  Bot,
  Check,
  ExternalLink,
  Hash,
  Lock,
  PauseCircle,
  Play,
  Plus,
  RefreshCw,
  ScrollText,
  Settings,
  Shield,
  ShieldAlert,
  UserX,
  X,
} from "lucide-react";
import type { AwenApi } from "../lib/api";
import { formatAutonomy, formatSendMode } from "../lib/agents";
import type {
  Actor,
  AgentProfile,
  AuditLogEntry,
  Channel,
  NightlySummaryConfig,
  NightlySummaryRun,
  Workspace,
} from "../lib/types";

type AdminTab = "agents" | "memory" | "archived" | "audit" | "settings";

function formatTimestamp(unixSec: number): string {
  if (!unixSec) return "";
  try {
    return new Date(unixSec * 1000).toLocaleString(undefined, {
      month: "short",
      day: "numeric",
      hour: "2-digit",
      minute: "2-digit",
    });
  } catch {
    return String(unixSec);
  }
}

function actionLabel(action: string): { label: string; tone: "neutral" | "warn" | "danger" | "ok" } {
  switch (action) {
    case "agent.created":
      return { label: "Agent Spawned", tone: "ok" };
    case "agent.profile_updated":
      return { label: "Agent Updated", tone: "neutral" };
    case "actor.revoked":
      return { label: "Actor Revoked", tone: "danger" };
    case "message.moderated_delete":
      return { label: "Message Moderated", tone: "danger" };
    case "channel.archived":
      return { label: "Channel Archived", tone: "warn" };
    case "channel.unarchived":
      return { label: "Channel Unarchived", tone: "ok" };
    case "workspace.updated":
      return { label: "Workspace Renamed", tone: "neutral" };
    default:
      return { label: action, tone: "neutral" };
  }
}

export function AdminModal({
  api,
  workspace,
  me,
  isAdmin,
  actors,
  actorsById,
  agentProfilesById = {},
  pausedAgentIds,
  onOpenSpawnAgent,
  onOpenAgentSettings,
  onInspectAgent,
  onActorRevoked,
  onChannelUnarchived,
  onWorkspaceUpdated,
  onClose,
}: {
  api: AwenApi;
  workspace: Workspace;
  me: Actor | null;
  isAdmin: boolean;
  actors: Actor[];
  actorsById: Record<string, Actor>;
  agentProfilesById?: Record<string, AgentProfile>;
  pausedAgentIds?: Set<string>;
  onOpenSpawnAgent: () => void;
  onOpenAgentSettings?: (agent: Actor) => void;
  onInspectAgent?: (actorId: string) => void;
  onActorRevoked: (revokedActorIds: string[]) => void;
  onChannelUnarchived: (ch: Channel) => void;
  onWorkspaceUpdated: (ws: Workspace) => void;
  onClose: () => void;
}) {
  const [tab, setTab] = useState<AdminTab>("agents");
  const [error, setError] = useState("");

  // Agents state
  const [revokingId, setRevokingId] = useState<string | null>(null);

  // Archived channels state
  const [archivedChannels, setArchivedChannels] = useState<Channel[]>([]);
  const [loadingArchived, setLoadingArchived] = useState(false);
  const [unarchivingId, setUnarchivingId] = useState<string | null>(null);

  // Audit log state
  const [auditLogs, setAuditLogs] = useState<AuditLogEntry[]>([]);
  const [loadingAudit, setLoadingAudit] = useState(false);
  const [auditForbidden, setAuditForbidden] = useState(false);

  // Workspace settings state
  const [wsName, setWsName] = useState(workspace.name);
  const [savingSettings, setSavingSettings] = useState(false);
  const [savedSettings, setSavedSettings] = useState(false);

  // Nightly summary (Team Memory — #79) state
  const [nsConfig, setNsConfig] = useState<NightlySummaryConfig | null>(null);
  const [nsRuns, setNsRuns] = useState<NightlySummaryRun[]>([]);
  const [nsWriteUrl, setNsWriteUrl] = useState("");
  const [loadingNs, setLoadingNs] = useState(false);
  const [nsEnabled, setNsEnabled] = useState(false);
  const [nsAgentId, setNsAgentId] = useState("");
  const [nsCron, setNsCron] = useState("0 2 * * *");
  const [nsTimezone, setNsTimezone] = useState("UTC");
  const [nsMaxRunTokens, setNsMaxRunTokens] = useState("40000");
  const [nsMaxChTokens, setNsMaxChTokens] = useState("8000");
  const [savingNs, setSavingNs] = useState(false);
  const [savedNs, setSavedNs] = useState(false);
  const [runningNs, setRunningNs] = useState(false);
  const [ranNsNotice, setRanNsNotice] = useState("");

  useEffect(() => {
    setWsName(workspace.name);
  }, [workspace.id, workspace.name]);

  const agents = useMemo(() => {
    return actors
      .filter((a) => a.kind === "agent")
      .slice()
      .sort((a, b) => {
        if (a.status !== b.status) return a.status === "active" ? -1 : 1;
        return b.created_at - a.created_at;
      });
  }, [actors]);

  const activeAgentCount = useMemo(
    () => agents.filter((a) => a.status === "active").length,
    [agents],
  );

  const loadNightlySummary = useCallback(async () => {
    setLoadingNs(true);
    setError("");
    try {
      const res = await api.getNightlySummary(workspace.id);
      setNsConfig(res.config);
      setNsRuns(res.runs ?? []);
      setNsWriteUrl(res.write_url ?? "");
      setNsEnabled(Boolean(res.config.enabled));
      setNsAgentId(res.config.agent_actor_id ?? "");
      setNsCron(res.config.cron_expr || "0 2 * * *");
      setNsTimezone(res.config.timezone || "UTC");
      setNsMaxRunTokens(String(res.config.max_tokens_per_run || 40000));
      setNsMaxChTokens(String(res.config.max_tokens_per_channel || 8000));
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to load nightly summary settings");
    } finally {
      setLoadingNs(false);
    }
  }, [api, workspace.id]);

  useEffect(() => {
    if (tab === "memory" && isAdmin) {
      void loadNightlySummary();
    }
  }, [tab, isAdmin, loadNightlySummary]);

  async function handleSaveNightlySummary(e: FormEvent) {
    e.preventDefault();
    setSavingNs(true);
    setSavedNs(false);
    setError("");
    try {
      const updated = await api.updateNightlySummary(workspace.id, {
        enabled: nsEnabled,
        agent_actor_id: nsAgentId.trim() || null,
        cron_expr: nsCron.trim() || "0 2 * * *",
        timezone: nsTimezone.trim() || "UTC",
        max_tokens_per_run: Number(nsMaxRunTokens) || 40000,
        max_tokens_per_channel: Number(nsMaxChTokens) || 8000,
      });
      setNsConfig(updated);
      setSavedNs(true);
      window.setTimeout(() => setSavedNs(false), 2000);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to save nightly summary settings");
    } finally {
      setSavingNs(false);
    }
  }

  async function handleRunNightlyNow() {
    setRunningNs(true);
    setRanNsNotice("");
    setError("");
    try {
      await api.runNightlySummaryNow(workspace.id);
      setRanNsNotice("Nightly summary run dispatched.");
      void loadNightlySummary();
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to trigger nightly summary");
    } finally {
      setRunningNs(false);
    }
  }

  const loadArchivedChannels = useCallback(async () => {
    setLoadingArchived(true);
    setError("");
    try {
      const res = await api.listChannels(workspace.id, true);
      const list = (res.channels ?? [])
        .filter((c) => Boolean(c.archived_at && c.archived_at > 0))
        .sort((a, b) => (b.archived_at ?? 0) - (a.archived_at ?? 0));
      setArchivedChannels(list);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to load archived channels");
    } finally {
      setLoadingArchived(false);
    }
  }, [api, workspace.id]);

  const loadAuditLogs = useCallback(async () => {
    setLoadingAudit(true);
    setAuditForbidden(false);
    setError("");
    try {
      const res = await api.listAuditLogs(workspace.id, 100);
      setAuditLogs(res.audit_logs ?? []);
    } catch (err) {
      const msg = err instanceof Error ? err.message : "Failed to load audit log";
      if (msg.toLowerCase().includes("forbidden")) {
        setAuditForbidden(true);
        setAuditLogs([]);
      } else {
        setError(msg);
      }
    } finally {
      setLoadingAudit(false);
    }
  }, [api, workspace.id]);

  useEffect(() => {
    if (tab === "archived") {
      void loadArchivedChannels();
    } else if (tab === "audit") {
      void loadAuditLogs();
    }
  }, [tab, loadArchivedChannels, loadAuditLogs]);

  async function handleRevokeAgent(agent: Actor) {
    setError("");
    setRevokingId(agent.id);
    try {
      const res = await api.revokeActor(workspace.id, agent.id);
      onActorRevoked(res.revoked_actor_ids ?? [agent.id]);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to revoke agent");
    } finally {
      setRevokingId(null);
    }
  }

  async function handleUnarchive(ch: Channel) {
    setError("");
    setUnarchivingId(ch.id);
    try {
      const updated = await api.updateChannel(ch.id, { archived: false });
      setArchivedChannels((prev) => prev.filter((c) => c.id !== ch.id));
      onChannelUnarchived(updated);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to unarchive channel");
    } finally {
      setUnarchivingId(null);
    }
  }

  async function handleRenameWorkspace(e: FormEvent) {
    e.preventDefault();
    const trimmed = wsName.trim();
    if (!trimmed) {
      setError("Workspace name cannot be empty.");
      return;
    }
    setError("");
    setSavingSettings(true);
    setSavedSettings(false);
    try {
      const updated = await api.updateWorkspace(workspace.id, trimmed);
      onWorkspaceUpdated(updated);
      setSavedSettings(true);
      window.setTimeout(() => setSavedSettings(false), 2000);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to rename workspace");
    } finally {
      setSavingSettings(false);
    }
  }

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <div
        className="modal-card admin-modal"
        style={{ maxWidth: 680 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div className="modal-header" style={{ marginBottom: 8 }}>
          <h3 className="modal-title" style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <Shield size={17} color="var(--accent)" />
            <span>Workspace &amp; Agent Admin · {workspace.name}</span>
          </h3>
          <button type="button" className="icon-btn" onClick={onClose} aria-label="Close">
            <X size={16} />
          </button>
        </div>

        <div className="admin-tabs" role="tablist">
          <button
            type="button"
            role="tab"
            aria-selected={tab === "agents"}
            className={`admin-tab ${tab === "agents" ? "active" : ""}`}
            onClick={() => {
              setError("");
              setTab("agents");
            }}
          >
            <Bot size={14} />
            <span>AI Agents</span>
            <span className="admin-tab-count">{activeAgentCount}</span>
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={tab === "memory"}
            className={`admin-tab ${tab === "memory" ? "active" : ""}`}
            onClick={() => {
              setError("");
              setTab("memory");
            }}
          >
            <BookOpen size={14} />
            <span>Nightly Memory</span>
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={tab === "archived"}
            className={`admin-tab ${tab === "archived" ? "active" : ""}`}
            onClick={() => {
              setError("");
              setTab("archived");
            }}
          >
            <Archive size={14} />
            <span>Archived Channels</span>
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={tab === "audit"}
            className={`admin-tab ${tab === "audit" ? "active" : ""}`}
            onClick={() => {
              setError("");
              setTab("audit");
            }}
          >
            <ScrollText size={14} />
            <span>Audit Log</span>
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={tab === "settings"}
            className={`admin-tab ${tab === "settings" ? "active" : ""}`}
            onClick={() => {
              setError("");
              setTab("settings");
            }}
          >
            <Settings size={14} />
            <span>Settings</span>
          </button>
        </div>

        {error && <div className="error-banner">{error}</div>}

        {tab === "agents" && (
          <div className="admin-pane">
            <div className="admin-pane-header">
              <div>
                <div className="admin-pane-title">Workspace AI Agents</div>
                <div className="admin-pane-sub">
                  First-class agent identities linked to their human owner. Revoking immediately disconnects active sessions and invalidates bearer tokens.
                </div>
              </div>
              <button
                type="button"
                className="btn btn-primary"
                style={{ flexShrink: 0 }}
                onClick={onOpenSpawnAgent}
              >
                <Plus size={14} />
                <span>Spawn Agent</span>
              </button>
            </div>

            <div className="admin-list">
              {agents.length === 0 ? (
                <div className="admin-empty">
                  No AI agents in this workspace yet. Click <strong>Spawn Agent</strong> to mint a dedicated agent identity and MCP token.
                </div>
              ) : (
                agents.map((agent) => {
                  const owner = agent.owner_actor_id ? actorsById[agent.owner_actor_id] : undefined;
                  const profile = agentProfilesById[agent.id];
                  const isActive = agent.status === "active";
                  const isPaused =
                    isActive &&
                    (profile ? !profile.enabled : Boolean(pausedAgentIds?.has(agent.id)));
                  const canManage =
                    isActive &&
                    Boolean(me && (isAdmin || agent.owner_actor_id === me.id));
                  return (
                    <div key={agent.id} className={`admin-row ${!isActive ? "revoked" : ""}`}>
                      <div className="avatar agent" style={{ flexShrink: 0 }}>
                        <Bot size={15} />
                      </div>
                      <div className="admin-row-main">
                        <div className="admin-row-top">
                          <button
                            type="button"
                            className="admin-row-name author-link"
                            onClick={() => onInspectAgent?.(agent.id)}
                          >
                            {agent.display_name}
                          </button>
                          <code className="admin-code">@{agent.handle}</code>
                          <span className="badge badge-agent">AI</span>
                          {!isActive ? (
                            <span className="admin-status-badge revoked">Revoked</span>
                          ) : isPaused ? (
                            <span className="badge badge-paused">
                              <PauseCircle size={10} /> Paused
                            </span>
                          ) : (
                            <span className="admin-status-badge active">Active</span>
                          )}
                        </div>
                        <div className="admin-row-meta">
                          <span>
                            Owner:{" "}
                            <strong>
                              {owner ? `${owner.display_name} (@${owner.handle})` : agent.owner_actor_id || "—"}
                            </strong>
                          </span>
                          {profile && (
                            <>
                              <span>·</span>
                              <span>{formatAutonomy(profile.autonomy)}</span>
                              <span>·</span>
                              <span>{formatSendMode(profile.send_mode)}</span>
                            </>
                          )}
                          <span>·</span>
                          <span>Created {formatTimestamp(agent.created_at)}</span>
                        </div>
                      </div>
                      <div style={{ display: "flex", alignItems: "center", gap: 6, flexShrink: 0 }}>
                        {canManage && onOpenAgentSettings && (
                          <button
                            type="button"
                            className="btn"
                            style={{ padding: "6px 10px", fontSize: 12 }}
                            onClick={() => onOpenAgentSettings(agent)}
                          >
                            <Settings size={13} />
                            <span>Settings</span>
                          </button>
                        )}
                        {canManage && (
                          <button
                            type="button"
                            className="btn btn-danger"
                            style={{ padding: "6px 10px", fontSize: 12 }}
                            disabled={revokingId === agent.id}
                            onClick={() => void handleRevokeAgent(agent)}
                          >
                            <UserX size={13} />
                            <span>{revokingId === agent.id ? "Revoking..." : "Revoke"}</span>
                          </button>
                        )}
                      </div>
                    </div>
                  );
                })
              )}
            </div>
          </div>
        )}

        {tab === "archived" && (
          <div className="admin-pane">
            <div className="admin-pane-header">
              <div>
                <div className="admin-pane-title">Archived Channels</div>
                <div className="admin-pane-sub">
                  Restore archived channels back to the workspace sidebar with their full message history intact.
                </div>
              </div>
              <button
                type="button"
                className="btn"
                onClick={() => void loadArchivedChannels()}
                disabled={loadingArchived}
              >
                <RefreshCw size={13} />
                <span>Refresh</span>
              </button>
            </div>

            <div className="admin-list">
              {loadingArchived ? (
                <div className="admin-empty">Loading archived channels...</div>
              ) : archivedChannels.length === 0 ? (
                <div className="admin-empty">No archived channels in this workspace.</div>
              ) : (
                archivedChannels.map((ch) => (
                  <div key={ch.id} className="admin-row">
                    <div className="admin-ch-icon">
                      {ch.kind === "private" ? <Lock size={14} /> : <Hash size={14} />}
                    </div>
                    <div className="admin-row-main">
                      <div className="admin-row-top">
                        <span className="admin-row-name">#{ch.name}</span>
                        <span className="admin-status-badge neutral">{ch.kind}</span>
                      </div>
                      <div className="admin-row-meta">
                        {ch.topic && <span>{ch.topic}</span>}
                        {ch.topic && <span>·</span>}
                        <span>Archived {formatTimestamp(ch.archived_at ?? 0)}</span>
                      </div>
                    </div>
                    <button
                      type="button"
                      className="btn"
                      style={{ padding: "6px 10px", fontSize: 12 }}
                      disabled={unarchivingId === ch.id}
                      onClick={() => void handleUnarchive(ch)}
                    >
                      <ArchiveRestore size={13} />
                      <span>{unarchivingId === ch.id ? "Restoring..." : "Unarchive"}</span>
                    </button>
                  </div>
                ))
              )}
            </div>
          </div>
        )}

        {tab === "audit" && (
          <div className="admin-pane">
            <div className="admin-pane-header">
              <div>
                <div className="admin-pane-title">Workspace Audit Log</div>
                <div className="admin-pane-sub">
                  Reverse-chronological record of moderation actions, channel archival, agent lifecycle, and workspace changes.
                </div>
              </div>
              <button
                type="button"
                className="btn"
                onClick={() => void loadAuditLogs()}
                disabled={loadingAudit}
              >
                <RefreshCw size={13} />
                <span>Refresh</span>
              </button>
            </div>

            <div className="admin-list">
              {loadingAudit ? (
                <div className="admin-empty">Loading audit log...</div>
              ) : auditForbidden ? (
                <div className="admin-empty" style={{ display: "flex", alignItems: "center", justifyContent: "center", gap: 8 }}>
                  <ShieldAlert size={16} color="var(--warning)" />
                  <span>Workspace admin or owner role is required to view the audit log.</span>
                </div>
              ) : auditLogs.length === 0 ? (
                <div className="admin-empty">No audit events recorded yet.</div>
              ) : (
                auditLogs.map((entry) => {
                  const actor = actorsById[entry.actor_id];
                  const meta = actionLabel(entry.action);
                  return (
                    <div key={entry.id} className="admin-row audit-row">
                      <div className="admin-row-main">
                        <div className="admin-row-top">
                          <span className={`audit-action-pill ${meta.tone}`}>{meta.label}</span>
                          <span className="admin-row-name" style={{ fontSize: 12.5 }}>
                            {actor ? `${actor.display_name} (@${actor.handle})` : entry.actor_id}
                          </span>
                          <span className="audit-time">{formatTimestamp(entry.created_at)}</span>
                        </div>
                        <div className="admin-row-meta" style={{ marginTop: 4 }}>
                          <span style={{ color: "var(--text-primary)" }}>{entry.detail || entry.action}</span>
                          {entry.target_id && (
                            <>
                              <span>·</span>
                              <code className="admin-code">{entry.target_id}</code>
                            </>
                          )}
                        </div>
                      </div>
                    </div>
                  );
                })
              )}
            </div>
          </div>
        )}

        {tab === "memory" && (
          <div className="admin-pane">
            <div className="admin-pane-header">
              <div>
                <div className="admin-pane-title">Nightly Team Memory Summary</div>
                <div className="admin-pane-sub">
                  Reads public, non-archived channels only and updates VisiWrite channel notes, cross-channel topics, people&apos;s &ldquo;Working on&rdquo; sections, and Glossary terms. Human edits are never overwritten.
                </div>
              </div>
              <div style={{ display: "flex", gap: 6 }}>
                <button
                  type="button"
                  className="btn btn-sm"
                  disabled={!isAdmin || loadingNs}
                  onClick={() => void loadNightlySummary()}
                >
                  <RefreshCw size={12} /> Refresh
                </button>
                <button
                  type="button"
                  className="btn btn-primary btn-sm"
                  disabled={!isAdmin || runningNs || !nsConfig?.automation_id}
                  onClick={() => void handleRunNightlyNow()}
                >
                  <Play size={12} /> {runningNs ? "Running..." : "Run now"}
                </button>
              </div>
            </div>

            {!isAdmin ? (
              <div style={{ fontSize: 12.5, color: "var(--text-muted)", padding: "12px 0" }}>
                Only workspace owners and admins can configure Nightly Summary runs.
              </div>
            ) : (
              <>
                {ranNsNotice && (
                  <div style={{ fontSize: 12, color: "var(--accent)", marginBottom: 8 }}>{ranNsNotice}</div>
                )}
                <form onSubmit={handleSaveNightlySummary} className="admin-settings-form" style={{ marginBottom: 14 }}>
                  <label style={{ display: "flex", alignItems: "center", gap: 8, fontSize: 13, marginBottom: 10, cursor: "pointer" }}>
                    <input
                      type="checkbox"
                      checked={nsEnabled}
                      onChange={(e) => setNsEnabled(e.target.checked)}
                    />
                    <span>Enable nightly summary schedule</span>
                  </label>

                  <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 10, marginBottom: 10 }}>
                    <div className="field" style={{ margin: 0 }}>
                      <label>Runner Agent</label>
                      <select
                        className="input"
                        value={nsAgentId}
                        onChange={(e) => setNsAgentId(e.target.value)}
                      >
                        <option value="">Select an active agent...</option>
                        {agents
                          .filter((a) => a.status === "active")
                          .map((a) => (
                            <option key={a.id} value={a.id}>
                              @{a.handle} ({a.display_name})
                            </option>
                          ))}
                      </select>
                    </div>
                    <div className="field" style={{ margin: 0 }}>
                      <label>Cron Schedule (5-field)</label>
                      <input
                        className="input"
                        value={nsCron}
                        onChange={(e) => setNsCron(e.target.value)}
                        placeholder="0 2 * * *"
                      />
                    </div>
                    <div className="field" style={{ margin: 0 }}>
                      <label>Timezone</label>
                      <input
                        className="input"
                        value={nsTimezone}
                        onChange={(e) => setNsTimezone(e.target.value)}
                        placeholder="UTC"
                      />
                    </div>
                    <div className="field" style={{ margin: 0 }}>
                      <label>Token Caps (Run / Channel)</label>
                      <div style={{ display: "flex", gap: 6 }}>
                        <input
                          className="input"
                          type="number"
                          min={1000}
                          value={nsMaxRunTokens}
                          onChange={(e) => setNsMaxRunTokens(e.target.value)}
                          title="Max tokens per run"
                        />
                        <input
                          className="input"
                          type="number"
                          min={500}
                          value={nsMaxChTokens}
                          onChange={(e) => setNsMaxChTokens(e.target.value)}
                          title="Max tokens per channel"
                        />
                      </div>
                    </div>
                  </div>

                  <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 8 }}>
                    <div style={{ fontSize: 11.5, color: "var(--text-muted)" }}>
                      {nsConfig?.last_run_at
                        ? `Last run: ${formatTimestamp(nsConfig.last_run_at)}`
                        : "No runs recorded yet."}
                    </div>
                    <button type="submit" className="btn btn-primary btn-sm" disabled={savingNs}>
                      {savedNs ? (
                        <>
                          <Check size={13} /> Saved
                        </>
                      ) : (
                        <span>{savingNs ? "Saving..." : "Save Schedule"}</span>
                      )}
                    </button>
                  </div>
                </form>

                <div className="tools-group-label" style={{ marginBottom: 6 }}>Recent Runs ({nsRuns.length})</div>
                {nsRuns.length === 0 ? (
                  <div style={{ fontSize: 12, color: "var(--text-muted)", padding: "8px 0" }}>
                    No nightly summary runs yet. Configure an agent above and click <strong>Run now</strong> to test.
                  </div>
                ) : (
                  <div style={{ display: "flex", flexDirection: "column", gap: 8, maxHeight: 240, overflowY: "auto" }}>
                    {nsRuns.map((run) => (
                      <div
                        key={run.id}
                        style={{
                          padding: "8px 10px",
                          borderRadius: 8,
                          background: "var(--bg-subtle)",
                          border: "1px solid var(--border)",
                          fontSize: 12,
                        }}
                      >
                        <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", marginBottom: 4 }}>
                          <span style={{ fontWeight: 600 }}>
                            {formatTimestamp(run.started_at)} · <code style={{ fontSize: 11 }}>{run.status}</code>
                          </span>
                          <span style={{ color: "var(--text-muted)", fontSize: 11 }}>
                            {run.channels_scanned} scanned · {run.channels_skipped} skipped · {run.tokens_used.toLocaleString()} tokens
                          </span>
                        </div>

                        {run.changes && run.changes.length > 0 && (
                          <div style={{ display: "flex", flexDirection: "column", gap: 3, marginTop: 4 }}>
                            {run.changes.map((chg, idx) => {
                              const href =
                                chg.url ||
                                (nsWriteUrl && chg.document_id
                                  ? `${nsWriteUrl.replace(/\/+$/, "")}/docs/${encodeURIComponent(chg.document_id)}`
                                  : "");
                              return (
                                <div key={`${chg.document_id}-${idx}`} style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 8 }}>
                                  <span>
                                    {href ? (
                                      <a href={href} target="_blank" rel="noreferrer" style={{ color: "var(--accent)", display: "inline-flex", alignItems: "center", gap: 4 }}>
                                        <span>{chg.title || chg.document_id}</span>
                                        <ExternalLink size={11} />
                                      </a>
                                    ) : (
                                      <span>{chg.title || chg.document_id}</span>
                                    )}
                                  </span>
                                  <code style={{ fontSize: 10.5, color: "var(--text-muted)" }}>
                                    {chg.kind} · {chg.status}
                                  </code>
                                </div>
                              );
                            })}
                          </div>
                        )}

                        {run.errors && run.errors.length > 0 && (
                          <div style={{ marginTop: 6, color: "var(--danger, #f87171)", fontSize: 11.5 }}>
                            {run.errors.map((err, i) => (
                              <div key={i}>• {err}</div>
                            ))}
                          </div>
                        )}
                      </div>
                    ))}
                  </div>
                )}
              </>
            )}
          </div>
        )}

        {tab === "settings" && (
          <div className="admin-pane">
            <div className="admin-pane-header">
              <div>
                <div className="admin-pane-title">Workspace Settings</div>
                <div className="admin-pane-sub">
                  Manage workspace display name and review governance details.
                </div>
              </div>
            </div>

            <form onSubmit={handleRenameWorkspace} className="admin-settings-form">
              <div className="field">
                <label>Workspace Name</label>
                <div style={{ display: "flex", gap: 8 }}>
                  <input
                    className="input"
                    value={wsName}
                    onChange={(e) => setWsName(e.target.value)}
                    maxLength={80}
                    disabled={!isAdmin || savingSettings}
                    placeholder="Workspace display name"
                  />
                  <button
                    type="submit"
                    className="btn btn-primary"
                    disabled={!isAdmin || savingSettings || !wsName.trim() || wsName.trim() === workspace.name}
                    style={{ flexShrink: 0 }}
                  >
                    {savedSettings ? (
                      <>
                        <Check size={14} />
                        <span>Saved</span>
                      </>
                    ) : (
                      <span>{savingSettings ? "Saving..." : "Save Name"}</span>
                    )}
                  </button>
                </div>
                {!isAdmin && (
                  <div style={{ fontSize: 11.5, color: "var(--text-muted)", marginTop: 6 }}>
                    Only workspace owners and admins can rename this workspace.
                  </div>
                )}
              </div>

              <div className="admin-meta-grid">
                <div className="admin-meta-card">
                  <span className="admin-meta-label">Slug</span>
                  <code className="admin-code">{workspace.slug}</code>
                </div>
                <div className="admin-meta-card">
                  <span className="admin-meta-label">Workspace ID</span>
                  <code className="admin-code">{workspace.id}</code>
                </div>
                <div className="admin-meta-card">
                  <span className="admin-meta-label">Your Role</span>
                  <span style={{ fontSize: 13, fontWeight: 600, textTransform: "capitalize" }}>
                    {workspace.role || (isAdmin ? "Owner (Local)" : "Member")}
                  </span>
                </div>
                <div className="admin-meta-card">
                  <span className="admin-meta-label">Governance Mode</span>
                  <span style={{ fontSize: 13, fontWeight: 600 }}>
                    {workspace.external_org_id ? "Managed Organisation" : "Standalone Workspace"}
                  </span>
                </div>
              </div>
            </form>
          </div>
        )}
      </div>
    </div>
  );
}
