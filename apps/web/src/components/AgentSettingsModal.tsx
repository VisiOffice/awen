import { useCallback, useEffect, useMemo, useRef, useState, type FormEvent } from "react";
import {
  BookOpen,
  Bot,
  CalendarClock,
  Check,
  ExternalLink,
  Hash,
  Lock,
  PauseCircle,
  Pencil,
  Play,
  PlayCircle,
  Plus,
  RefreshCw,
  RotateCcw,
  Search,
  Settings,
  SlidersHorizontal,
  Trash2,
  UserPlus,
  UserX,
  Wrench,
  X,
} from "lucide-react";
import type { AwenApi } from "../lib/api";
import {
  AGENT_TOOL_OPTIONS,
  EXTERNAL_THREADS_TOOL,
  AUTONOMY_OPTIONS,
  CRON_PRESETS,
  DEFAULT_AGENT_ALLOWED_TOOLS,
  MODEL_SUGGESTIONS,
  RUNTIME_OPTIONS,
  SEND_MODE_OPTIONS,
  effectiveAllowedTools,
  formatAutonomy,
  isUsingDefaultAllowedTools,
} from "../lib/agents";
import type {
  Actor,
  AgentAutonomy,
  AgentAutomation,
  AgentProfile,
  AgentProfilePatch,
  AgentRuntime,
  AgentSendMode,
  Channel,
  WritePageSearchHit,
} from "../lib/types";

type SettingsTab = "profile" | "channels" | "automations";

interface AgentSettingsModalProps {
  api: AwenApi;
  workspaceId: string;
  agent: Actor;
  cachedProfile?: AgentProfile;
  channels: Channel[];
  actorsById: Record<string, Actor>;
  onProfileUpdated: (profile: AgentProfile) => void;
  onChannelAutonomyChanged?: () => void;
  onAgentRevoked: (revokedActorIds: string[]) => void;
  onClose: () => void;
  isWorkspaceAdmin?: boolean;
}

function formatDateTime(unixSec?: number): string {
  if (!unixSec) return "—";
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

function defaultTimezone(): string {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || "UTC";
  } catch {
    return "UTC";
  }
}

export function AgentSettingsModal({
  api,
  workspaceId,
  agent,
  cachedProfile,
  channels,
  actorsById,
  onProfileUpdated,
  onChannelAutonomyChanged,
  onAgentRevoked,
  onClose,
  isWorkspaceAdmin = false,
}: AgentSettingsModalProps) {
  const [tab, setTab] = useState<SettingsTab>("profile");
  const [profile, setProfile] = useState<AgentProfile | null>(cachedProfile ?? null);
  const [loadingProfile, setLoadingProfile] = useState(!cachedProfile);
  const [profileError, setProfileError] = useState("");
  const [savingProfile, setSavingProfile] = useState(false);
  const [savedProfile, setSavedProfile] = useState(false);
  const dirtyRef = useRef(false);

  // Editable profile fields
  const [instructions, setInstructions] = useState(cachedProfile?.instructions ?? "");
  const [model, setModel] = useState(cachedProfile?.model ?? "");
  const [autonomy, setAutonomy] = useState<AgentAutonomy>(cachedProfile?.autonomy ?? "on_request");
  const [sendMode, setSendMode] = useState<AgentSendMode>(cachedProfile?.send_mode ?? "draft");
  const [runtime, setRuntime] = useState<AgentRuntime>(cachedProfile?.runtime ?? "hosted");
  const [dailyTurnBudget, setDailyTurnBudget] = useState(
    cachedProfile?.daily_turn_budget !== null && cachedProfile?.daily_turn_budget !== undefined
      ? String(cachedProfile.daily_turn_budget)
      : "",
  );
  const [useDefaultTools, setUseDefaultTools] = useState(
    !cachedProfile || cachedProfile.allowed_tools === null,
  );
  const [selectedTools, setSelectedTools] = useState<string[]>(() =>
    effectiveAllowedTools(cachedProfile),
  );
  const [customToolInput, setCustomToolInput] = useState("");

  // Team Memory (VisiWrite index pages, playbooks & daily logs — #77)
  const [indexPageIds, setIndexPageIds] = useState<string[]>(cachedProfile?.index_page_ids ?? []);
  const [playbookPageIds, setPlaybookPageIds] = useState<string[]>(cachedProfile?.playbook_page_ids ?? []);
  const [dailyLogEnabled, setDailyLogEnabled] = useState<boolean>(Boolean(cachedProfile?.daily_log_enabled));
  const [writeBaseUrl, setWriteBaseUrl] = useState<string>("");
  const [writeSearchQuery, setWriteSearchQuery] = useState("");
  const [writeSearchResults, setWriteSearchResults] = useState<WritePageSearchHit[]>([]);
  const [writeSearchConfigured, setWriteSearchConfigured] = useState<boolean | null>(null);
  const [writeSearching, setWriteSearching] = useState(false);
  const [manualPageId, setManualPageId] = useState("");
  const [pageMetaById, setPageMetaById] = useState<Record<string, { title: string; url?: string }>>({});

  // Pause / Revoke state
  const [togglingPause, setTogglingPause] = useState(false);
  const [confirmRevoke, setConfirmRevoke] = useState(false);
  const [revoking, setRevoking] = useState(false);

  // Per-channel autonomy state
  const [channelOverrides, setChannelOverrides] = useState<Record<string, AgentAutonomy>>({});
  const [privateMemberChannelIds, setPrivateMemberChannelIds] = useState<Set<string>>(() => new Set());
  const [loadingChannels, setLoadingChannels] = useState(false);
  const [channelsError, setChannelsError] = useState("");
  const [savingChannelIds, setSavingChannelIds] = useState<Set<string>>(() => new Set());
  const [savedChannelId, setSavedChannelId] = useState<string | null>(null);
  const channelAutonomyReqIdRef = useRef(0);
  const savedChannelTimerRef = useRef<number | null>(null);

  // Automations state
  const [automations, setAutomations] = useState<AgentAutomation[]>([]);
  const [loadingAutomations, setLoadingAutomations] = useState(false);
  const [automationError, setAutomationError] = useState("");
  const [membershipFixChannelId, setMembershipFixChannelId] = useState<string | null>(null);
  const [addingMembership, setAddingMembership] = useState(false);
  const [showAutoForm, setShowAutoForm] = useState(false);
  const [editingAutoId, setEditingAutoId] = useState<string | null>(null);
  const [autoChannelId, setAutoChannelId] = useState("");
  const [autoSchedule, setAutoSchedule] = useState("0 9 * * 1-5");
  const [autoTimezone, setAutoTimezone] = useState(defaultTimezone);
  const [autoPrompt, setAutoPrompt] = useState("");
  const [autoEnabled, setAutoEnabled] = useState(true);
  const [savingAuto, setSavingAuto] = useState(false);
  const [runningAutoId, setRunningAutoId] = useState<string | null>(null);
  const [ranAutoId, setRanAutoId] = useState<string | null>(null);
  const [deletingAutoId, setDeletingAutoId] = useState<string | null>(null);
  const [togglingAutoId, setTogglingAutoId] = useState<string | null>(null);

  const channelsById = useMemo(() => {
    const map: Record<string, Channel> = {};
    for (const ch of channels) map[ch.id] = ch;
    return map;
  }, [channels]);

  const targetChannels = useMemo(
    () => channels.filter((c) => !c.archived_at && (c.kind === "public" || c.kind === "private")),
    [channels],
  );

  function syncFormFromProfile(prof: AgentProfile) {
    setInstructions(prof.instructions ?? "");
    setModel(prof.model ?? "");
    setAutonomy(prof.autonomy ?? "on_request");
    setSendMode(prof.send_mode ?? "draft");
    setRuntime(prof.runtime ?? "hosted");
    setDailyTurnBudget(
      prof.daily_turn_budget !== null && prof.daily_turn_budget !== undefined
        ? String(prof.daily_turn_budget)
        : "",
    );
    setUseDefaultTools(prof.allowed_tools === null || prof.allowed_tools === undefined);
    setSelectedTools(effectiveAllowedTools(prof));
    setIndexPageIds(prof.index_page_ids ?? []);
    setPlaybookPageIds(prof.playbook_page_ids ?? []);
    setDailyLogEnabled(Boolean(prof.daily_log_enabled));
  }

  useEffect(() => {
    let cancelled = false;
    dirtyRef.current = false;
    setLoadingProfile(true);
    setProfileError("");
    api
      .getAgentProfile(agent.id)
      .then((prof) => {
        if (cancelled) return;
        setProfile(prof);
        if (!dirtyRef.current) {
          syncFormFromProfile(prof);
        }
        onProfileUpdated(prof);
      })
      .catch((err) => {
        if (!cancelled) {
          setProfileError(err instanceof Error ? err.message : "Failed to load agent profile");
        }
      })
      .finally(() => {
        if (!cancelled) setLoadingProfile(false);
      });
    return () => {
      cancelled = true;
    };
  }, [api, agent.id]);

  useEffect(() => {
    return () => {
      channelAutonomyReqIdRef.current += 1;
      if (savedChannelTimerRef.current !== null) {
        window.clearTimeout(savedChannelTimerRef.current);
        savedChannelTimerRef.current = null;
      }
    };
  }, []);

  const loadChannelAutonomy = useCallback(async () => {
    const reqId = ++channelAutonomyReqIdRef.current;
    setLoadingChannels(true);
    setChannelsError("");
    try {
      const privateChannels = channels.filter((c) => !c.archived_at && c.kind === "private");
      const [autonomyRes, ...memberResults] = await Promise.all([
        api.listAgentAutonomy(agent.id),
        ...privateChannels.map((ch) =>
          api
            .listChannelMembers(ch.id)
            .then((res) => ({
              channelId: ch.id,
              isMember: (res.members ?? []).some((m) => m.actor.id === agent.id),
            }))
            .catch(() => ({ channelId: ch.id, isMember: false })),
        ),
      ]);
      if (channelAutonomyReqIdRef.current !== reqId) return;
      const nextOverrides: Record<string, AgentAutonomy> = {};
      for (const ov of autonomyRes.overrides ?? []) {
        if (ov.channel_id && ov.autonomy) {
          nextOverrides[ov.channel_id] = ov.autonomy;
        }
      }
      setChannelOverrides(nextOverrides);
      const nextPrivateMembers = new Set<string>();
      for (const r of memberResults) {
        if (r.isMember) nextPrivateMembers.add(r.channelId);
      }
      setPrivateMemberChannelIds(nextPrivateMembers);
    } catch (err) {
      if (channelAutonomyReqIdRef.current !== reqId) return;
      setChannelsError(err instanceof Error ? err.message : "Failed to load channel autonomy settings");
    } finally {
      if (channelAutonomyReqIdRef.current === reqId) {
        setLoadingChannels(false);
      }
    }
  }, [api, agent.id, channels]);

  useEffect(() => {
    if (tab === "channels") {
      void loadChannelAutonomy();
      return () => {
        channelAutonomyReqIdRef.current += 1;
      };
    }
  }, [tab, loadChannelAutonomy]);

  const agentAutonomyChannels = useMemo(() => {
    const visible = channels.filter((c) => {
      if (c.archived_at) return false;
      if (c.kind === "public") return true;
      if (c.kind === "private") {
        return privateMemberChannelIds.has(c.id) || Boolean(channelOverrides[c.id]);
      }
      return Boolean(channelOverrides[c.id]);
    });
    return visible.sort((a, b) => {
      const aOv = channelOverrides[a.id] ? 0 : 1;
      const bOv = channelOverrides[b.id] ? 0 : 1;
      if (aOv !== bOv) return aOv - bOv;
      return a.name.localeCompare(b.name);
    });
  }, [channels, privateMemberChannelIds, channelOverrides]);

  async function handleChannelAutonomyChange(channelId: string, nextValue: string) {
    channelAutonomyReqIdRef.current += 1;
    setLoadingChannels(false);
    setChannelsError("");
    setSavingChannelIds((prev) => {
      const next = new Set(prev);
      next.add(channelId);
      return next;
    });
    try {
      if (nextValue === "") {
        await api.clearAgentChannelAutonomy(agent.id, channelId);
        setChannelOverrides((prev) => {
          const copy = { ...prev };
          delete copy[channelId];
          return copy;
        });
      } else {
        const autonomyVal = nextValue as AgentAutonomy;
        const resp = await api.setAgentChannelAutonomy(agent.id, channelId, autonomyVal);
        setChannelOverrides((prev) => ({
          ...prev,
          [channelId]: resp.override ?? autonomyVal,
        }));
      }
      onChannelAutonomyChanged?.();
      if (savedChannelTimerRef.current !== null) {
        window.clearTimeout(savedChannelTimerRef.current);
      }
      setSavedChannelId(channelId);
      savedChannelTimerRef.current = window.setTimeout(() => {
        savedChannelTimerRef.current = null;
        setSavedChannelId((cur) => (cur === channelId ? null : cur));
      }, 1600);
    } catch (err) {
      setChannelsError(err instanceof Error ? err.message : "Failed to update channel autonomy");
    } finally {
      setSavingChannelIds((prev) => {
        if (!prev.has(channelId)) return prev;
        const next = new Set(prev);
        next.delete(channelId);
        return next;
      });
    }
  }

  const loadAutomations = useCallback(async () => {
    setLoadingAutomations(true);
    setAutomationError("");
    setMembershipFixChannelId(null);
    try {
      const res = await api.listAutomations(workspaceId, agent.id);
      setAutomations(res.automations ?? []);
    } catch (err) {
      setAutomationError(err instanceof Error ? err.message : "Failed to load automations");
    } finally {
      setLoadingAutomations(false);
    }
  }, [api, workspaceId, agent.id]);

  useEffect(() => {
    if (tab === "automations") {
      void loadAutomations();
    }
  }, [tab, loadAutomations]);

  useEffect(() => {
    if (!autoChannelId && targetChannels.length > 0) {
      setAutoChannelId(targetChannels[0].id);
    }
  }, [autoChannelId, targetChannels]);

  // Shown as a checkbox to admins only; for everyone else a granted external_threads stays in the
  // list as an extra chip, so saving never drops it.
  const knownToolIds = useMemo(
    () => new Set([...AGENT_TOOL_OPTIONS.map((t) => t.id), ...(isWorkspaceAdmin ? [EXTERNAL_THREADS_TOOL.id] : [])]),
    [isWorkspaceAdmin],
  );
  const extraTools = useMemo(
    () => selectedTools.filter((t) => !knownToolIds.has(t)),
    [selectedTools, knownToolIds],
  );

  function toggleTool(toolId: string) {
    dirtyRef.current = true;
    setUseDefaultTools(false);
    setSelectedTools((prev) => {
      const exists = prev.includes(toolId);
      if (exists) return prev.filter((t) => t !== toolId);
      return [...prev, toolId];
    });
  }

  function handleAddCustomTool() {
    const clean = customToolInput.trim();
    if (!clean) return;
    dirtyRef.current = true;
    setUseDefaultTools(false);
    setSelectedTools((prev) => (prev.includes(clean) ? prev : [...prev, clean]));
    setCustomToolInput("");
  }

  function addMemoryPage(target: "index" | "playbook", pageId: string, title?: string, url?: string) {
    const clean = pageId.trim();
    if (!clean) return;
    dirtyRef.current = true;
    if (title || url) {
      setPageMetaById((prev) => ({
        ...prev,
        [clean]: { title: title || prev[clean]?.title || clean, url: url || prev[clean]?.url },
      }));
    }
    if (target === "index") {
      setIndexPageIds((prev) => (prev.includes(clean) ? prev : [...prev, clean]));
    } else {
      setPlaybookPageIds((prev) => (prev.includes(clean) ? prev : [...prev, clean]));
    }
  }

  function removeMemoryPage(target: "index" | "playbook", pageId: string) {
    dirtyRef.current = true;
    if (target === "index") {
      setIndexPageIds((prev) => prev.filter((id) => id !== pageId));
    } else {
      setPlaybookPageIds((prev) => prev.filter((id) => id !== pageId));
    }
  }

  function writePageHref(pageId: string): string {
    const meta = pageMetaById[pageId];
    if (meta?.url) return meta.url;
    if (writeBaseUrl) return `${writeBaseUrl.replace(/\/+$/, "")}/docs/${encodeURIComponent(pageId)}`;
    return "";
  }

  async function handleSearchWritePages() {
    setWriteSearching(true);
    try {
      const res = await api.searchAgentWritePages(agent.id, writeSearchQuery.trim());
      setWriteSearchConfigured(Boolean(res.configured));
      if (res.write_url) setWriteBaseUrl(res.write_url);
      const hits = res.results ?? [];
      setWriteSearchResults(hits);
      if (hits.length > 0) {
        setPageMetaById((prev) => {
          const next = { ...prev };
          for (const h of hits) {
            if (h.id) next[h.id] = { title: h.title || h.id, url: h.url };
          }
          return next;
        });
      }
    } catch {
      setWriteSearchResults([]);
    } finally {
      setWriteSearching(false);
    }
  }

  async function handleSaveProfile(e: FormEvent) {
    e.preventDefault();
    setProfileError("");
    setSavedProfile(false);

    let parsedBudget: number | null = null;
    const trimmedBudget = dailyTurnBudget.trim();
    if (trimmedBudget !== "") {
      const n = Number(trimmedBudget);
      if (!Number.isInteger(n) || n < 0) {
        setProfileError("Daily turn budget must be a non-negative whole number (or leave blank for unlimited).");
        return;
      }
      parsedBudget = n;
    }

    const patch: AgentProfilePatch = {
      instructions,
      model: model.trim() ? model.trim() : null,
      autonomy,
      send_mode: sendMode,
      runtime,
      daily_turn_budget: parsedBudget,
      allowed_tools: useDefaultTools ? null : selectedTools,
      index_page_ids: indexPageIds,
      playbook_page_ids: playbookPageIds,
      daily_log_enabled: dailyLogEnabled,
    };

    setSavingProfile(true);
    try {
      const updated = await api.updateAgentProfile(agent.id, patch);
      dirtyRef.current = false;
      setProfile(updated);
      syncFormFromProfile(updated);
      onProfileUpdated(updated);
      setSavedProfile(true);
      window.setTimeout(() => setSavedProfile(false), 2000);
    } catch (err) {
      setProfileError(err instanceof Error ? err.message : "Failed to save agent profile");
    } finally {
      setSavingProfile(false);
    }
  }

  async function handleTogglePause() {
    if (!profile) return;
    setProfileError("");
    setTogglingPause(true);
    try {
      const updated = await api.updateAgentProfile(agent.id, { enabled: !profile.enabled });
      setProfile(updated);
      onProfileUpdated(updated);
    } catch (err) {
      setProfileError(err instanceof Error ? err.message : "Failed to update pause state");
    } finally {
      setTogglingPause(false);
    }
  }

  async function handleRevoke() {
    setProfileError("");
    setRevoking(true);
    try {
      const res = await api.revokeActor(workspaceId, agent.id);
      onAgentRevoked(res.revoked_actor_ids ?? [agent.id]);
      onClose();
    } catch (err) {
      setProfileError(err instanceof Error ? err.message : "Failed to revoke agent");
      setRevoking(false);
    }
  }

  function openNewAutomationForm() {
    setEditingAutoId(null);
    setAutoChannelId(targetChannels[0]?.id ?? "");
    setAutoSchedule("0 9 * * 1-5");
    setAutoTimezone(defaultTimezone());
    setAutoPrompt("");
    setAutoEnabled(true);
    setAutomationError("");
    setMembershipFixChannelId(null);
    setShowAutoForm(true);
  }

  function openEditAutomationForm(auto: AgentAutomation) {
    setEditingAutoId(auto.id);
    setAutoChannelId(auto.channel_id);
    setAutoSchedule(auto.schedule);
    setAutoTimezone(auto.timezone || "UTC");
    setAutoPrompt(auto.prompt);
    setAutoEnabled(auto.enabled);
    setAutomationError("");
    setMembershipFixChannelId(null);
    setShowAutoForm(true);
  }

  async function handleSaveAutomation(e: FormEvent) {
    e.preventDefault();
    setAutomationError("");
    setMembershipFixChannelId(null);
    if (!autoChannelId) {
      setAutomationError("Choose a target channel.");
      return;
    }
    if (!autoSchedule.trim() || !autoPrompt.trim()) {
      setAutomationError("Schedule and prompt are required.");
      return;
    }
    setSavingAuto(true);
    try {
      if (editingAutoId) {
        const updated = await api.updateAutomation(editingAutoId, {
          channel_id: autoChannelId,
          schedule: autoSchedule.trim(),
          timezone: autoTimezone.trim() || "UTC",
          prompt: autoPrompt.trim(),
          enabled: autoEnabled,
        });
        setAutomations((prev) => prev.map((a) => (a.id === updated.id ? updated : a)));
      } else {
        const created = await api.createAutomation(workspaceId, {
          agent_actor_id: agent.id,
          channel_id: autoChannelId,
          schedule: autoSchedule.trim(),
          timezone: autoTimezone.trim() || "UTC",
          prompt: autoPrompt.trim(),
          enabled: autoEnabled,
        });
        setAutomations((prev) => [created, ...prev]);
      }
      setShowAutoForm(false);
      setEditingAutoId(null);
    } catch (err) {
      const msg = err instanceof Error ? err.message : "Failed to save automation";
      setAutomationError(msg);
      if (msg.toLowerCase().includes("member") && autoChannelId) {
        setMembershipFixChannelId(autoChannelId);
      }
    } finally {
      setSavingAuto(false);
    }
  }

  async function handleAddAgentToChannel(channelId: string) {
    setAddingMembership(true);
    setAutomationError("");
    try {
      await api.addChannelMember(channelId, agent.id, "member");
      setMembershipFixChannelId(null);
    } catch (err) {
      setAutomationError(err instanceof Error ? err.message : "Failed to add agent to channel");
    } finally {
      setAddingMembership(false);
    }
  }

  async function handleToggleAutomationEnabled(auto: AgentAutomation) {
    setTogglingAutoId(auto.id);
    setAutomationError("");
    try {
      const updated = await api.updateAutomation(auto.id, { enabled: !auto.enabled });
      setAutomations((prev) => prev.map((a) => (a.id === updated.id ? updated : a)));
    } catch (err) {
      setAutomationError(err instanceof Error ? err.message : "Failed to update automation");
    } finally {
      setTogglingAutoId(null);
    }
  }

  async function handleDeleteAutomation(auto: AgentAutomation) {
    setDeletingAutoId(auto.id);
    setAutomationError("");
    try {
      await api.deleteAutomation(auto.id);
      setAutomations((prev) => prev.filter((a) => a.id !== auto.id));
    } catch (err) {
      setAutomationError(err instanceof Error ? err.message : "Failed to delete automation");
    } finally {
      setDeletingAutoId(null);
    }
  }

  async function handleRunAutomationNow(auto: AgentAutomation) {
    setRunningAutoId(auto.id);
    setAutomationError("");
    try {
      const res = await api.runAutomationNow(auto.id);
      setAutomations((prev) => prev.map((a) => (a.id === res.automation.id ? res.automation : a)));
      setRanAutoId(auto.id);
      window.setTimeout(() => setRanAutoId((cur) => (cur === auto.id ? null : cur)), 2200);
    } catch (err) {
      setAutomationError(err instanceof Error ? err.message : "Failed to run automation");
    } finally {
      setRunningAutoId(null);
    }
  }

  const isPaused = profile ? !profile.enabled : false;
  const isRevoked = agent.status === "revoked";
  const owner = agent.owner_actor_id ? actorsById[agent.owner_actor_id] : undefined;
  const safeToolOptions = AGENT_TOOL_OPTIONS.filter((t) => t.defaultSafe);
  const optInToolOptions = [
    ...AGENT_TOOL_OPTIONS.filter((t) => !t.defaultSafe),
    ...(isWorkspaceAdmin && (runtime === "external" || selectedTools.includes(EXTERNAL_THREADS_TOOL.id))
      ? [EXTERNAL_THREADS_TOOL]
      : []),
  ];

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <div
        className="modal-card agent-settings-modal"
        style={{ maxWidth: 700 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div className="modal-header" style={{ marginBottom: 8 }}>
          <div style={{ display: "flex", alignItems: "center", gap: 10, minWidth: 0 }}>
            <div className="avatar agent" style={{ flexShrink: 0 }}>
              <Bot size={16} />
            </div>
            <div style={{ minWidth: 0 }}>
              <div style={{ display: "flex", alignItems: "center", gap: 6, flexWrap: "wrap" }}>
                <h3 className="modal-title" style={{ margin: 0 }}>
                  {agent.display_name}
                </h3>
                <code className="admin-code">@{agent.handle}</code>
                <span className="badge badge-agent">AI</span>
                {isRevoked ? (
                  <span className="admin-status-badge revoked">Revoked</span>
                ) : isPaused ? (
                  <span className="badge badge-paused">
                    <PauseCircle size={10} /> Paused
                  </span>
                ) : (
                  <span className="admin-status-badge active">Active</span>
                )}
              </div>
              <div style={{ fontSize: 11.5, color: "var(--text-muted)", marginTop: 2 }}>
                Owner: {owner ? `${owner.display_name} (@${owner.handle})` : agent.owner_actor_id || "—"}
              </div>
            </div>
          </div>

          <div style={{ display: "flex", alignItems: "center", gap: 6 }}>
            {!isRevoked && profile && (
              <button
                type="button"
                className={`btn btn-sm ${isPaused ? "btn-green" : ""}`}
                disabled={togglingPause}
                onClick={() => void handleTogglePause()}
                title={isPaused ? "Resume this agent" : "Pause this agent without revoking its token"}
              >
                {isPaused ? <PlayCircle size={13} /> : <PauseCircle size={13} />}
                <span>{togglingPause ? "..." : isPaused ? "Resume" : "Pause"}</span>
              </button>
            )}
            {!isRevoked && (
              <button
                type="button"
                className="btn btn-danger btn-sm"
                disabled={revoking}
                onClick={() => setConfirmRevoke((v) => !v)}
              >
                <UserX size={13} />
                <span>Revoke</span>
              </button>
            )}
            <button type="button" className="icon-btn" onClick={onClose} aria-label="Close">
              <X size={16} />
            </button>
          </div>
        </div>

        {confirmRevoke && !isRevoked && (
          <div className="agent-confirm-revoke">
            <div>
              <strong>Revoke @{agent.handle}?</strong> This immediately disconnects active sessions and permanently
              invalidates its bearer token. Use <strong>Pause</strong> if you only want to stop it temporarily.
            </div>
            <div style={{ display: "flex", gap: 6, flexShrink: 0 }}>
              <button
                type="button"
                className="btn btn-sm"
                disabled={revoking}
                onClick={() => setConfirmRevoke(false)}
              >
                Cancel
              </button>
              <button
                type="button"
                className="btn btn-danger btn-sm"
                disabled={revoking}
                onClick={() => void handleRevoke()}
              >
                {revoking ? "Revoking..." : "Confirm Revoke"}
              </button>
            </div>
          </div>
        )}

        <div className="admin-tabs" role="tablist">
          <button
            type="button"
            role="tab"
            aria-selected={tab === "profile"}
            className={`admin-tab ${tab === "profile" ? "active" : ""}`}
            onClick={() => setTab("profile")}
          >
            <Settings size={14} />
            <span>Profile &amp; Tools</span>
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={tab === "channels"}
            className={`admin-tab ${tab === "channels" ? "active" : ""}`}
            onClick={() => setTab("channels")}
          >
            <SlidersHorizontal size={14} />
            <span>Channels</span>
            {Object.keys(channelOverrides).length > 0 && (
              <span className="admin-tab-count">{Object.keys(channelOverrides).length}</span>
            )}
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={tab === "automations"}
            className={`admin-tab ${tab === "automations" ? "active" : ""}`}
            onClick={() => setTab("automations")}
          >
            <CalendarClock size={14} />
            <span>Automations</span>
            {automations.length > 0 && <span className="admin-tab-count">{automations.length}</span>}
          </button>
        </div>

        {tab === "profile" && (
          <form className="agent-settings-body" onSubmit={handleSaveProfile}>
            {profileError && <div className="error-banner">{profileError}</div>}

            {loadingProfile && !profile ? (
              <div className="admin-empty">Loading agent profile...</div>
            ) : (
              <>
                <div className="field">
                  <label>Role &amp; Instructions</label>
                  <textarea
                    className="textarea"
                    rows={4}
                    placeholder="Describe this agent's role, tone, and what it should watch for or help with..."
                    value={instructions}
                    onChange={(e) => {
                      dirtyRef.current = true;
                      setInstructions(e.target.value);
                    }}
                    disabled={isRevoked}
                  />
                  <span className="field-hint">
                    Visible to workspace members on the agent&apos;s profile card for transparency.
                  </span>
                </div>

                <div className="field">
                  <label>Autonomy</label>
                  <div className="choice-grid cols-3">
                    {AUTONOMY_OPTIONS.map((opt) => (
                      <button
                        key={opt.value}
                        type="button"
                        disabled={isRevoked}
                        className={`choice-card ${autonomy === opt.value ? "active" : ""}`}
                        onClick={() => {
                          dirtyRef.current = true;
                          setAutonomy(opt.value);
                        }}
                      >
                        <span className="choice-card-title">{opt.label}</span>
                        <span className="choice-card-desc">{opt.description}</span>
                      </button>
                    ))}
                  </div>
                </div>

                <div className="field">
                  <label>Send Mode</label>
                  <div className="choice-grid cols-2">
                    {SEND_MODE_OPTIONS.map((opt) => (
                      <button
                        key={opt.value}
                        type="button"
                        disabled={isRevoked}
                        className={`choice-card ${sendMode === opt.value ? "active" : ""}`}
                        onClick={() => {
                          dirtyRef.current = true;
                          setSendMode(opt.value);
                        }}
                      >
                        <span className="choice-card-title">{opt.label}</span>
                        <span className="choice-card-desc">{opt.description}</span>
                      </button>
                    ))}
                  </div>
                </div>

                <div className="agent-form-row">
                  <div className="field" style={{ flex: 1 }}>
                    <label>Runtime</label>
                    <select
                      className="select"
                      value={runtime}
                      disabled={isRevoked}
                      onChange={(e) => {
                        dirtyRef.current = true;
                        setRuntime(e.target.value as AgentRuntime);
                      }}
                    >
                      {RUNTIME_OPTIONS.map((opt) => (
                        <option key={opt.value} value={opt.value}>
                          {opt.label}
                        </option>
                      ))}
                    </select>
                  </div>

                  <div className="field" style={{ width: 170 }}>
                    <label>Daily Turn Budget</label>
                    <input
                      className="input"
                      type="number"
                      min={0}
                      step={1}
                      placeholder="Unlimited"
                      value={dailyTurnBudget}
                      disabled={isRevoked}
                      onChange={(e) => {
                        dirtyRef.current = true;
                        setDailyTurnBudget(e.target.value);
                      }}
                    />
                  </div>
                </div>

                <div className="field">
                  <label>Model (provider/model)</label>
                  <input
                    className="input"
                    placeholder="Blank = workspace default (e.g. anthropic/claude-opus-5-5)"
                    value={model}
                    disabled={isRevoked}
                    onChange={(e) => {
                      dirtyRef.current = true;
                      setModel(e.target.value);
                    }}
                  />
                  <div className="preset-chips">
                    <button
                      type="button"
                      className={`preset-chip ${model === "" ? "active" : ""}`}
                      disabled={isRevoked}
                      onClick={() => {
                        dirtyRef.current = true;
                        setModel("");
                      }}
                    >
                      Workspace default
                    </button>
                    {MODEL_SUGGESTIONS.map((m) => (
                      <button
                        key={m}
                        type="button"
                        className={`preset-chip ${model === m ? "active" : ""}`}
                        disabled={isRevoked}
                        onClick={() => {
                          dirtyRef.current = true;
                          setModel(m);
                        }}
                      >
                        {m}
                      </button>
                    ))}
                  </div>
                </div>

                <div className="field">
                  <div className="tools-header">
                    <label style={{ display: "inline-flex", alignItems: "center", gap: 6, margin: 0 }}>
                      <Wrench size={13} />
                      <span>Allowed Tools</span>
                      <span className="tools-mode-pill">
                        {useDefaultTools
                          ? "Safe default set"
                          : selectedTools.length === 0
                            ? "All denied"
                            : isUsingDefaultAllowedTools(selectedTools)
                              ? "Matches safe defaults"
                              : `Custom (${selectedTools.length})`}
                      </span>
                    </label>
                    <div style={{ display: "flex", gap: 6 }}>
                      <button
                        type="button"
                        className="btn btn-sm btn-ghost"
                        disabled={isRevoked || useDefaultTools}
                        onClick={() => {
                          dirtyRef.current = true;
                          setUseDefaultTools(true);
                          setSelectedTools([...DEFAULT_AGENT_ALLOWED_TOOLS]);
                        }}
                      >
                        <RotateCcw size={11} />
                        <span>Safe defaults</span>
                      </button>
                      <button
                        type="button"
                        className="btn btn-sm btn-ghost"
                        disabled={isRevoked || (!useDefaultTools && selectedTools.length === 0)}
                        onClick={() => {
                          dirtyRef.current = true;
                          setUseDefaultTools(false);
                          setSelectedTools([]);
                        }}
                      >
                        <span>Deny all</span>
                      </button>
                    </div>
                  </div>

                  <div className="tools-group-label">Safe default set (enabled by default)</div>
                  <div className="tool-checkbox-grid">
                    {safeToolOptions.map((tool) => {
                      const checked = selectedTools.includes(tool.id);
                      return (
                        <label
                          key={tool.id}
                          className={`tool-checkbox-card ${checked ? "checked" : ""}`}
                        >
                          <input
                            type="checkbox"
                            checked={checked}
                            disabled={isRevoked}
                            onChange={() => toggleTool(tool.id)}
                          />
                          <span className="tool-checkbox-text">
                            <span className="tool-checkbox-name">
                              {tool.label} <code>{tool.id}</code>
                            </span>
                            <span className="tool-checkbox-desc">{tool.description}</span>
                          </span>
                        </label>
                      );
                    })}
                  </div>

                  <div className="tools-group-label" style={{ marginTop: 10 }}>
                    Opt-in capabilities (off by default)
                  </div>
                  <div className="tool-checkbox-grid">
                    {optInToolOptions.map((tool) => {
                      const checked = selectedTools.includes(tool.id);
                      return (
                        <label
                          key={tool.id}
                          className={`tool-checkbox-card opt-in ${checked ? "checked" : ""}`}
                        >
                          <input
                            type="checkbox"
                            checked={checked}
                            disabled={isRevoked}
                            onChange={() => toggleTool(tool.id)}
                          />
                          <span className="tool-checkbox-text">
                            <span className="tool-checkbox-name">
                              {tool.label} <code>{tool.id}</code>
                            </span>
                            <span className="tool-checkbox-desc">{tool.description}</span>
                          </span>
                        </label>
                      );
                    })}
                  </div>

                  {extraTools.length > 0 && (
                    <div className="agent-tools-chips" style={{ marginTop: 8 }}>
                      {extraTools.map((toolId) => (
                        <span key={toolId} className="agent-tool-chip removable">
                          <code>{toolId}</code>
                          {!isRevoked && (
                            <button
                              type="button"
                              className="icon-btn"
                              style={{ width: 16, height: 16 }}
                              onClick={() => toggleTool(toolId)}
                              title={`Remove ${toolId}`}
                            >
                              <X size={10} />
                            </button>
                          )}
                        </span>
                      ))}
                    </div>
                  )}

                  {!isRevoked && (
                    <div style={{ display: "flex", gap: 6, marginTop: 8 }}>
                      <input
                        className="input"
                        placeholder="Add custom tool name (optional)..."
                        value={customToolInput}
                        onChange={(e) => setCustomToolInput(e.target.value)}
                        onKeyDown={(e) => {
                          if (e.key === "Enter") {
                            e.preventDefault();
                            handleAddCustomTool();
                          }
                        }}
                      />
                      <button
                        type="button"
                        className="btn btn-sm"
                        disabled={!customToolInput.trim()}
                        onClick={handleAddCustomTool}
                      >
                        <Plus size={12} /> Add
                      </button>
                    </div>
                  )}
                </div>

                {/* Team Memory (VisiWrite index pages, playbooks & daily logs — #77) */}
                <div className="field" style={{ marginTop: 14, paddingTop: 14, borderTop: "1px solid var(--border)" }}>
                  <label style={{ display: "flex", alignItems: "center", gap: 6 }}>
                    <BookOpen size={14} />
                    <span>Team Memory (VisiWrite)</span>
                  </label>
                  <div style={{ fontSize: 12, color: "var(--text-muted)", marginBottom: 8 }}>
                    Attach VisiWrite index pages (loaded into the agent&apos;s cached prompt map) and playbooks (read on demand). Pages are edited in VisiWrite.
                  </div>

                  <label style={{ display: "flex", alignItems: "center", gap: 8, fontSize: 12.5, marginBottom: 10, cursor: "pointer" }}>
                    <input
                      type="checkbox"
                      checked={dailyLogEnabled}
                      disabled={isRevoked}
                      onChange={(e) => {
                        dirtyRef.current = true;
                        setDailyLogEnabled(e.target.checked);
                      }}
                    />
                    <span>Append checkpoint entry to Daily Log (<code>Agent Notes/{agent.handle}/Daily · YYYY-MM-DD</code>) after each turn</span>
                  </label>

                  <div style={{ marginBottom: 8 }}>
                    <div className="tools-group-label">Index pages ({indexPageIds.length})</div>
                    {indexPageIds.length === 0 ? (
                      <div style={{ fontSize: 12, color: "var(--text-muted)" }}>No index pages attached.</div>
                    ) : (
                      <div className="agent-tools-chips" style={{ marginTop: 4 }}>
                        {indexPageIds.map((pid) => {
                          const href = writePageHref(pid);
                          const label = pageMetaById[pid]?.title || pid;
                          return (
                            <span key={pid} className="agent-tool-chip removable">
                              <span>{label}</span>
                              {href && (
                                <a
                                  href={href}
                                  target="_blank"
                                  rel="noreferrer"
                                  title="Open in VisiWrite"
                                  style={{ color: "var(--accent)", display: "inline-flex", alignItems: "center" }}
                                >
                                  <ExternalLink size={11} />
                                </a>
                              )}
                              {!isRevoked && (
                                <button
                                  type="button"
                                  className="icon-btn"
                                  style={{ width: 16, height: 16 }}
                                  onClick={() => removeMemoryPage("index", pid)}
                                  title={`Remove ${pid}`}
                                >
                                  <X size={10} />
                                </button>
                              )}
                            </span>
                          );
                        })}
                      </div>
                    )}
                  </div>

                  <div style={{ marginBottom: 10 }}>
                    <div className="tools-group-label">Playbooks ({playbookPageIds.length})</div>
                    {playbookPageIds.length === 0 ? (
                      <div style={{ fontSize: 12, color: "var(--text-muted)" }}>No playbooks attached.</div>
                    ) : (
                      <div className="agent-tools-chips" style={{ marginTop: 4 }}>
                        {playbookPageIds.map((pid) => {
                          const href = writePageHref(pid);
                          const label = pageMetaById[pid]?.title || pid;
                          return (
                            <span key={pid} className="agent-tool-chip removable">
                              <span>{label}</span>
                              {href && (
                                <a
                                  href={href}
                                  target="_blank"
                                  rel="noreferrer"
                                  title="Open in VisiWrite"
                                  style={{ color: "var(--accent)", display: "inline-flex", alignItems: "center" }}
                                >
                                  <ExternalLink size={11} />
                                </a>
                              )}
                              {!isRevoked && (
                                <button
                                  type="button"
                                  className="icon-btn"
                                  style={{ width: 16, height: 16 }}
                                  onClick={() => removeMemoryPage("playbook", pid)}
                                  title={`Remove ${pid}`}
                                >
                                  <X size={10} />
                                </button>
                              )}
                            </span>
                          );
                        })}
                      </div>
                    )}
                  </div>

                  {!isRevoked && (
                    <>
                      <div style={{ display: "flex", gap: 6, marginBottom: 6 }}>
                        <input
                          className="input"
                          placeholder="Search VisiWrite pages..."
                          value={writeSearchQuery}
                          onChange={(e) => setWriteSearchQuery(e.target.value)}
                          onKeyDown={(e) => {
                            if (e.key === "Enter") {
                              e.preventDefault();
                              void handleSearchWritePages();
                            }
                          }}
                        />
                        <button
                          type="button"
                          className="btn btn-sm"
                          disabled={writeSearching}
                          onClick={() => void handleSearchWritePages()}
                        >
                          <Search size={12} /> {writeSearching ? "Searching..." : "Search Write"}
                        </button>
                      </div>

                      {writeSearchConfigured === false && (
                        <div style={{ fontSize: 11.5, color: "var(--text-muted)", marginBottom: 6 }}>
                          VisiWrite search isn&apos;t linked for this agent yet — you can still attach VisiWrite page IDs directly below.
                        </div>
                      )}

                      {writeSearchResults.length > 0 && (
                        <div style={{ display: "flex", flexDirection: "column", gap: 4, marginBottom: 8, maxHeight: 160, overflowY: "auto" }}>
                          {writeSearchResults.map((hit) => (
                            <div
                              key={hit.id}
                              style={{
                                display: "flex",
                                alignItems: "center",
                                justifyContent: "space-between",
                                gap: 8,
                                padding: "6px 8px",
                                borderRadius: 6,
                                background: "var(--bg-subtle)",
                                fontSize: 12,
                              }}
                            >
                              <div style={{ minWidth: 0 }}>
                                <div style={{ fontWeight: 600, overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>
                                  {hit.title || hit.id}
                                </div>
                                {hit.summary && (
                                  <div style={{ fontSize: 11, color: "var(--text-muted)", overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>
                                    {hit.summary}
                                  </div>
                                )}
                              </div>
                              <div style={{ display: "flex", gap: 4, flexShrink: 0 }}>
                                {hit.url && (
                                  <a
                                    href={hit.url}
                                    target="_blank"
                                    rel="noreferrer"
                                    className="btn btn-sm"
                                    title="Open in VisiWrite"
                                  >
                                    <ExternalLink size={11} />
                                  </a>
                                )}
                                <button
                                  type="button"
                                  className="btn btn-sm"
                                  onClick={() => addMemoryPage("index", hit.id, hit.title, hit.url)}
                                >
                                  + Index
                                </button>
                                <button
                                  type="button"
                                  className="btn btn-sm"
                                  onClick={() => addMemoryPage("playbook", hit.id, hit.title, hit.url)}
                                >
                                  + Playbook
                                </button>
                              </div>
                            </div>
                          ))}
                        </div>
                      )}

                      <div style={{ display: "flex", gap: 6 }}>
                        <input
                          className="input"
                          placeholder="Or paste a VisiWrite page ID..."
                          value={manualPageId}
                          onChange={(e) => setManualPageId(e.target.value)}
                        />
                        <button
                          type="button"
                          className="btn btn-sm"
                          disabled={!manualPageId.trim()}
                          onClick={() => {
                            addMemoryPage("index", manualPageId);
                            setManualPageId("");
                          }}
                        >
                          + Index
                        </button>
                        <button
                          type="button"
                          className="btn btn-sm"
                          disabled={!manualPageId.trim()}
                          onClick={() => {
                            addMemoryPage("playbook", manualPageId);
                            setManualPageId("");
                          }}
                        >
                          + Playbook
                        </button>
                      </div>
                    </>
                  )}
                </div>

                {!isRevoked && (
                  <div className="agent-settings-footer">
                    <button type="button" className="btn" onClick={onClose}>
                      Close
                    </button>
                    <button type="submit" className="btn btn-primary" disabled={savingProfile}>
                      {savedProfile ? (
                        <>
                          <Check size={14} />
                          <span>Saved</span>
                        </>
                      ) : (
                        <span>{savingProfile ? "Saving..." : "Save Profile"}</span>
                      )}
                    </button>
                  </div>
                )}
              </>
            )}
          </form>
        )}

        {tab === "channels" && (
          <div className="agent-settings-body">
            <div className="admin-pane-header" style={{ marginBottom: 10 }}>
              <div>
                <div className="admin-pane-title">Per-Channel Autonomy</div>
                <div className="admin-pane-sub">
                  Override how proactive @{agent.handle} is in specific channels. Profile default:{" "}
                  <strong>{formatAutonomy(profile?.autonomy ?? autonomy)}</strong>.
                </div>
              </div>
              <button
                type="button"
                className="btn btn-sm"
                disabled={loadingChannels}
                onClick={() => void loadChannelAutonomy()}
                title="Refresh channel autonomy overrides"
              >
                <RefreshCw size={12} />
              </button>
            </div>

            {channelsError && <div className="error-banner">{channelsError}</div>}

            <div className="admin-list">
              {loadingChannels && agentAutonomyChannels.length === 0 ? (
                <div className="admin-empty">Loading channel autonomy settings...</div>
              ) : agentAutonomyChannels.length === 0 ? (
                <div className="admin-empty">
                  No accessible channels found for @{agent.handle}. Add this agent to a channel to configure its autonomy.
                </div>
              ) : (
                agentAutonomyChannels.map((ch) => {
                  const override = channelOverrides[ch.id] ?? "";
                  const effective = override || profile?.autonomy || autonomy;
                  const isSaving = savingChannelIds.has(ch.id);
                  const isSaved = savedChannelId === ch.id;
                  return (
                    <div key={ch.id} className="autonomy-channel-row">
                      <div className="autonomy-channel-info">
                        <div className="autonomy-channel-name">
                          {ch.kind === "private" ? <Lock size={12} /> : <Hash size={12} />}
                          <span>{ch.name}</span>
                          {override ? (
                            <span className="autonomy-override-pill">Override</span>
                          ) : null}
                        </div>
                        <div className="autonomy-channel-meta">
                          Effective: {formatAutonomy(effective)}
                          {isSaved ? " · Saved" : ""}
                        </div>
                      </div>
                      <select
                        className="select autonomy-select"
                        aria-label={`Autonomy override for ${ch.name}`}
                        value={override}
                        disabled={isRevoked || isSaving}
                        onChange={(e) => void handleChannelAutonomyChange(ch.id, e.target.value)}
                      >
                        <option value="">
                          Default ({formatAutonomy(profile?.autonomy ?? autonomy)})
                        </option>
                        {AUTONOMY_OPTIONS.map((opt) => (
                          <option key={opt.value} value={opt.value}>
                            {opt.label}
                          </option>
                        ))}
                      </select>
                    </div>
                  );
                })
              )}
            </div>
          </div>
        )}

        {tab === "automations" && (
          <div className="agent-settings-body">
            {isPaused && (
              <div className="agent-paused-banner" style={{ marginBottom: 10 }}>
                <PauseCircle size={14} />
                <span>
                  @{agent.handle} is paused. Scheduled automations will not fire and Run Now is disabled until resumed.
                </span>
              </div>
            )}

            <div className="admin-pane-header" style={{ marginBottom: 10 }}>
              <div>
                <div className="admin-pane-title">Scheduled Automations</div>
                <div className="admin-pane-sub">
                  Recurring cron jobs dispatched to @{agent.handle} in channels where it is a member.
                </div>
              </div>
              <div style={{ display: "flex", gap: 6, flexShrink: 0 }}>
                <button
                  type="button"
                  className="btn btn-sm"
                  disabled={loadingAutomations}
                  onClick={() => void loadAutomations()}
                >
                  <RefreshCw size={12} />
                </button>
                {!isRevoked && (
                  <button
                    type="button"
                    className="btn btn-primary btn-sm"
                    onClick={openNewAutomationForm}
                  >
                    <Plus size={13} />
                    <span>New Automation</span>
                  </button>
                )}
              </div>
            </div>

            {automationError && (
              <div className="error-banner" style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 8 }}>
                <span>{automationError}</span>
                {membershipFixChannelId && (
                  <button
                    type="button"
                    className="btn btn-sm"
                    disabled={addingMembership}
                    onClick={() => void handleAddAgentToChannel(membershipFixChannelId)}
                  >
                    <UserPlus size={12} />
                    <span>
                      {addingMembership
                        ? "Adding..."
                        : `Add @${agent.handle} to #${channelsById[membershipFixChannelId]?.name ?? "channel"}`}
                    </span>
                  </button>
                )}
              </div>
            )}

            {showAutoForm && (
              <form className="automation-form-card" onSubmit={handleSaveAutomation}>
                <div className="automation-form-title">
                  <span>{editingAutoId ? "Edit Automation" : "New Automation"}</span>
                  <button
                    type="button"
                    className="icon-btn"
                    onClick={() => {
                      setShowAutoForm(false);
                      setEditingAutoId(null);
                      setAutomationError("");
                      setMembershipFixChannelId(null);
                    }}
                  >
                    <X size={14} />
                  </button>
                </div>

                <div className="agent-form-row">
                  <div className="field" style={{ flex: 1 }}>
                    <label>Target Channel</label>
                    <select
                      className="select"
                      value={autoChannelId}
                      onChange={(e) => setAutoChannelId(e.target.value)}
                    >
                      {targetChannels.map((ch) => (
                        <option key={ch.id} value={ch.id}>
                          {ch.kind === "private" ? "🔒 " : "#"}
                          {ch.name}
                        </option>
                      ))}
                    </select>
                  </div>
                  <div className="field" style={{ flex: 1 }}>
                    <label>Timezone (IANA or UTC offset)</label>
                    <input
                      className="input"
                      placeholder="UTC or America/Chicago"
                      value={autoTimezone}
                      onChange={(e) => setAutoTimezone(e.target.value)}
                    />
                  </div>
                </div>

                <div className="field">
                  <label>Cron Schedule (5-field cron or @macro)</label>
                  <input
                    className="input"
                    required
                    placeholder="0 9 * * 1-5"
                    value={autoSchedule}
                    onChange={(e) => setAutoSchedule(e.target.value)}
                  />
                  <div className="preset-chips">
                    {CRON_PRESETS.map((p) => (
                      <button
                        key={p.schedule}
                        type="button"
                        className={`preset-chip ${autoSchedule === p.schedule ? "active" : ""}`}
                        onClick={() => setAutoSchedule(p.schedule)}
                      >
                        {p.label} ({p.schedule})
                      </button>
                    ))}
                  </div>
                </div>

                <div className="field">
                  <label>Prompt</label>
                  <textarea
                    className="textarea"
                    rows={3}
                    required
                    placeholder="Summarize the last 24 hours of #engineering and post key blockers..."
                    value={autoPrompt}
                    onChange={(e) => setAutoPrompt(e.target.value)}
                  />
                </div>

                <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 8 }}>
                  <label className="inline-checkbox">
                    <input
                      type="checkbox"
                      checked={autoEnabled}
                      onChange={(e) => setAutoEnabled(e.target.checked)}
                    />
                    <span>Enabled</span>
                  </label>
                  <div style={{ display: "flex", gap: 6 }}>
                    <button
                      type="button"
                      className="btn btn-sm"
                      onClick={() => {
                        setShowAutoForm(false);
                        setEditingAutoId(null);
                        setAutomationError("");
                        setMembershipFixChannelId(null);
                      }}
                    >
                      Cancel
                    </button>
                    <button type="submit" className="btn btn-primary btn-sm" disabled={savingAuto}>
                      {savingAuto ? "Saving..." : editingAutoId ? "Save Changes" : "Create Automation"}
                    </button>
                  </div>
                </div>
              </form>
            )}

            <div className="admin-list">
              {loadingAutomations ? (
                <div className="admin-empty">Loading automations...</div>
              ) : automations.length === 0 ? (
                <div className="admin-empty">
                  No scheduled automations yet. Click <strong>New Automation</strong> to schedule recurring work.
                </div>
              ) : (
                automations.map((auto) => {
                  const ch = channelsById[auto.channel_id];
                  return (
                    <div key={auto.id} className={`automation-card ${!auto.enabled ? "disabled" : ""}`}>
                      <div className="automation-card-top">
                        <div style={{ display: "flex", alignItems: "center", gap: 6, flexWrap: "wrap", minWidth: 0 }}>
                          <code className="admin-code">{auto.schedule}</code>
                          <span className="automation-tz">{auto.timezone || "UTC"}</span>
                          <span className="automation-ch">
                            {ch?.kind === "private" ? <Lock size={11} /> : <Hash size={11} />}
                            {ch?.name ?? auto.channel_id}
                          </span>
                          <span className={`admin-status-badge ${auto.enabled ? "active" : "neutral"}`}>
                            {auto.enabled ? "Enabled" : "Disabled"}
                          </span>
                        </div>
                        <div style={{ display: "flex", alignItems: "center", gap: 4, flexShrink: 0 }}>
                          {!isRevoked && (
                            <button
                              type="button"
                              className="btn btn-sm"
                              disabled={isPaused || runningAutoId === auto.id}
                              title={isPaused ? "Resume agent to run automations" : "Trigger this automation now"}
                              onClick={() => void handleRunAutomationNow(auto)}
                            >
                              {ranAutoId === auto.id ? <Check size={12} /> : <Play size={12} />}
                              <span>
                                {runningAutoId === auto.id
                                  ? "Running..."
                                  : ranAutoId === auto.id
                                    ? "Dispatched"
                                    : "Run now"}
                              </span>
                            </button>
                          )}
                          {!isRevoked && (
                            <button
                              type="button"
                              className="icon-btn"
                              title={auto.enabled ? "Disable automation" : "Enable automation"}
                              disabled={togglingAutoId === auto.id}
                              onClick={() => void handleToggleAutomationEnabled(auto)}
                            >
                              {auto.enabled ? <PauseCircle size={14} /> : <PlayCircle size={14} />}
                            </button>
                          )}
                          {!isRevoked && (
                            <button
                              type="button"
                              className="icon-btn"
                              title="Edit automation"
                              onClick={() => openEditAutomationForm(auto)}
                            >
                              <Pencil size={13} />
                            </button>
                          )}
                          {!isRevoked && (
                            <button
                              type="button"
                              className="icon-btn"
                              title="Delete automation"
                              disabled={deletingAutoId === auto.id}
                              onClick={() => void handleDeleteAutomation(auto)}
                            >
                              <Trash2 size={13} />
                            </button>
                          )}
                        </div>
                      </div>
                      <div className="automation-prompt">{auto.prompt}</div>
                      <div className="automation-meta">
                        <span>Next run: {auto.enabled ? formatDateTime(auto.next_run_at) : "Paused"}</span>
                        {auto.last_run_at ? (
                          <>
                            <span>·</span>
                            <span>
                              Last run: {formatDateTime(auto.last_run_at)}
                              {auto.last_result ? ` (${auto.last_result})` : ""}
                            </span>
                          </>
                        ) : null}
                      </div>
                    </div>
                  );
                })
              )}
            </div>
          </div>
        )}
      </div>
    </div>
  );
}
