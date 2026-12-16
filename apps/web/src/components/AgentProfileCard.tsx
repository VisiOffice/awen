import { useEffect, useState } from "react";
import {
  Activity,
  Bot,
  Cpu,
  MessageCircle,
  PauseCircle,
  Settings,
  ShieldCheck,
  User,
  Wrench,
  X,
} from "lucide-react";
import type { AwenApi } from "../lib/api";
import {
  effectiveAllowedTools,
  formatAutonomy,
  formatRuntime,
  formatSendMode,
  formatSingleAgentStatus,
} from "../lib/agents";
import type { Actor, AgentProfile, AgentStatus } from "../lib/types";

interface AgentProfileCardProps {
  api: AwenApi;
  agent: Actor;
  cachedProfile?: AgentProfile;
  actorsById: Record<string, Actor>;
  isPaused: boolean;
  liveStatus?: AgentStatus;
  canManage: boolean;
  onProfileLoaded: (profile: AgentProfile) => void;
  onOpenDirectMessage: (agent: Actor) => void;
  onOpenSettings: (agent: Actor) => void;
  onClose: () => void;
}

export function AgentProfileCard({
  api,
  agent,
  cachedProfile,
  actorsById,
  isPaused,
  liveStatus,
  canManage,
  onProfileLoaded,
  onOpenDirectMessage,
  onOpenSettings,
  onClose,
}: AgentProfileCardProps) {
  const [profile, setProfile] = useState<AgentProfile | null>(cachedProfile ?? null);
  const [loading, setLoading] = useState(!cachedProfile);
  const [error, setError] = useState("");

  useEffect(() => {
    setProfile(cachedProfile ?? null);
  }, [agent.id, cachedProfile]);

  useEffect(() => {
    let cancelled = false;
    setLoading(!cachedProfile);
    setError("");
    api
      .getAgentProfile(agent.id)
      .then((prof) => {
        if (cancelled) return;
        setProfile(prof);
        onProfileLoaded(prof);
      })
      .catch((err) => {
        if (!cancelled) {
          setError(err instanceof Error ? err.message : "Failed to load agent profile");
        }
      })
      .finally(() => {
        if (!cancelled) setLoading(false);
      });
    return () => {
      cancelled = true;
    };
  }, [api, agent.id]);

  const owner = agent.owner_actor_id ? actorsById[agent.owner_actor_id] : undefined;
  const isRevoked = agent.status === "revoked";
  const effectivePaused = !isRevoked && (profile ? !profile.enabled : isPaused);
  const tools = effectiveAllowedTools(profile);
  const usingDefaultTools = !profile || profile.allowed_tools === null;

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <div
        className="modal-card agent-profile-card"
        style={{ maxWidth: 520 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div className="modal-header" style={{ marginBottom: 12 }}>
          <div style={{ display: "flex", alignItems: "center", gap: 11, minWidth: 0 }}>
            <div className="avatar lg agent" style={{ flexShrink: 0 }}>
              <Bot size={18} />
            </div>
            <div style={{ minWidth: 0 }}>
              <div style={{ display: "flex", alignItems: "center", gap: 6, flexWrap: "wrap" }}>
                <h3 className="modal-title" style={{ margin: 0 }}>
                  {agent.display_name}
                </h3>
                <span className="badge badge-agent">
                  <Bot size={10} /> AI
                </span>
                {isRevoked ? (
                  <span className="admin-status-badge revoked">Revoked</span>
                ) : effectivePaused ? (
                  <span className="badge badge-paused">
                    <PauseCircle size={10} /> Paused
                  </span>
                ) : liveStatus ? (
                  <span className="badge badge-working">
                    <Activity size={10} /> Working
                  </span>
                ) : (
                  <span className="admin-status-badge active">Active</span>
                )}
              </div>
              <div style={{ fontSize: 12, color: "var(--text-muted)", marginTop: 2 }}>
                @{agent.handle}
              </div>
            </div>
          </div>
          <button type="button" className="icon-btn" onClick={onClose} aria-label="Close">
            <X size={16} />
          </button>
        </div>

        <div className="agent-profile-body">
          {liveStatus && !effectivePaused && !isRevoked && (
            <div className="agent-live-banner">
              <span className="agent-status-dot" />
              <span>{formatSingleAgentStatus(liveStatus, actorsById)}</span>
            </div>
          )}

          {effectivePaused && (
            <div className="agent-paused-banner">
              <PauseCircle size={14} />
              <span>This agent is paused. It cannot post status updates or run scheduled automations until resumed.</span>
            </div>
          )}

          {error && <div className="error-banner">{error}</div>}

          <div className="agent-meta-grid">
            <div className="admin-meta-card">
              <span className="admin-meta-label">
                <User size={11} /> Owner
              </span>
              <span className="agent-meta-value">
                {owner ? `${owner.display_name} (@${owner.handle})` : agent.owner_actor_id || "—"}
              </span>
            </div>
            <div className="admin-meta-card">
              <span className="admin-meta-label">
                <ShieldCheck size={11} /> Autonomy
              </span>
              <span className="agent-meta-value">
                {loading && !profile ? "Loading..." : formatAutonomy(profile?.autonomy)}
              </span>
            </div>
            <div className="admin-meta-card">
              <span className="admin-meta-label">
                <Cpu size={11} /> Runtime
              </span>
              <span className="agent-meta-value">
                {loading && !profile ? "Loading..." : formatRuntime(profile?.runtime)}
              </span>
            </div>
            <div className="admin-meta-card">
              <span className="admin-meta-label">Send mode</span>
              <span className="agent-meta-value">
                {loading && !profile ? "Loading..." : formatSendMode(profile?.send_mode)}
              </span>
            </div>
            <div className="admin-meta-card">
              <span className="admin-meta-label">Model</span>
              <span className="agent-meta-value">
                {loading && !profile ? (
                  "Loading..."
                ) : profile?.model ? (
                  <code className="admin-code">{profile.model}</code>
                ) : (
                  "Workspace default"
                )}
              </span>
            </div>
            <div className="admin-meta-card">
              <span className="admin-meta-label">Daily turn budget</span>
              <span className="agent-meta-value">
                {loading && !profile
                  ? "Loading..."
                  : profile?.daily_turn_budget !== null && profile?.daily_turn_budget !== undefined
                    ? `${profile.daily_turn_budget} turns / day`
                    : "Unlimited"}
              </span>
            </div>
          </div>

          <div className="agent-profile-section">
            <div className="agent-section-label">Role &amp; Instructions</div>
            <div className="agent-instructions-box">
              {loading && !profile ? (
                <span style={{ color: "var(--text-muted)" }}>Loading instructions...</span>
              ) : profile?.instructions?.trim() ? (
                profile.instructions
              ) : (
                <span style={{ color: "var(--text-muted)" }}>No instructions configured yet.</span>
              )}
            </div>
          </div>

          <div className="agent-profile-section">
            <div className="agent-section-label" style={{ display: "flex", alignItems: "center", justifyContent: "space-between" }}>
              <span style={{ display: "inline-flex", alignItems: "center", gap: 5 }}>
                <Wrench size={12} /> Allowed tools
              </span>
              <span style={{ fontSize: 11, fontWeight: 500, color: "var(--text-muted)" }}>
                {loading && !profile
                  ? "Loading..."
                  : usingDefaultTools
                    ? "Safe default set"
                    : tools.length === 0
                      ? "All tools denied"
                      : `Custom (${tools.length})`}
              </span>
            </div>
            <div className="agent-tools-chips">
              {loading && !profile ? (
                <span style={{ fontSize: 12, color: "var(--text-muted)" }}>Loading allowed tools...</span>
              ) : tools.length === 0 ? (
                <span style={{ fontSize: 12, color: "var(--text-muted)" }}>No tools enabled.</span>
              ) : (
                tools.map((t) => (
                  <code key={t} className="agent-tool-chip">
                    {t}
                  </code>
                ))
              )}
            </div>
          </div>
        </div>

        <div className="agent-profile-footer">
          {!isRevoked && (
            <button
              type="button"
              className="btn"
              onClick={() => {
                onClose();
                onOpenDirectMessage(agent);
              }}
            >
              <MessageCircle size={14} />
              <span>Message Agent</span>
            </button>
          )}
          <div style={{ flex: 1 }} />
          {canManage && !isRevoked && (
            <button
              type="button"
              className="btn btn-primary"
              onClick={() => {
                onClose();
                onOpenSettings(agent);
              }}
            >
              <Settings size={14} />
              <span>Agent Settings</span>
            </button>
          )}
        </div>
      </div>
    </div>
  );
}
