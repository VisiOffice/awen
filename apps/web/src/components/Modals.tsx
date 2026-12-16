import { useEffect, useMemo, useRef, useState, type FormEvent } from "react";
import { Bot, Check, Copy, Hash, Lock, Mic, Search, UserPlus, X } from "lucide-react";
import type { AwenApi } from "../lib/api";
import { AUTONOMY_OPTIONS, SEND_MODE_OPTIONS } from "../lib/agents";
import type {
  Actor,
  AgentAutonomy,
  AgentCreateResponse,
  AgentProfile,
  AgentSendMode,
  Channel,
  SearchHit,
} from "../lib/types";

export function CreateChannelModal({
  api,
  workspaceId,
  onCreated,
  onClose,
}: {
  api: AwenApi;
  workspaceId: string;
  onCreated: (ch: Channel) => void;
  onClose: () => void;
}) {
  const [name, setName] = useState("");
  const [kind, setKind] = useState<Channel["kind"]>("public");
  const [topic, setTopic] = useState("");
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);

  async function submit(e: FormEvent) {
    e.preventDefault();
    setError("");
    setBusy(true);
    try {
      const ch = await api.createChannel(workspaceId, name.trim(), kind, topic.trim());
      onCreated(ch);
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to create channel");
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <form className="modal-card" onClick={(e) => e.stopPropagation()} onSubmit={submit}>
        <div className="modal-header">
          <h3 className="modal-title">Create Channel</h3>
          <button type="button" className="icon-btn" onClick={onClose}>
            <X size={16} />
          </button>
        </div>
        {error && <div className="error-banner">{error}</div>}
        <div className="field">
          <label>Name</label>
          <input
            className="input"
            required
            autoFocus
            placeholder="engineering"
            value={name}
            onChange={(e) => setName(e.target.value)}
          />
        </div>
        <div className="field">
          <label>Visibility</label>
          <select className="select" value={kind} onChange={(e) => setKind(e.target.value as Channel["kind"])}>
            <option value="public">Public — visible to everyone &amp; workspace agents</option>
            <option value="private">Private — invited humans &amp; agents only</option>
          </select>
        </div>
        <div className="field">
          <label>Topic</label>
          <input
            className="input"
            placeholder="What happens in this room?"
            value={topic}
            onChange={(e) => setTopic(e.target.value)}
          />
        </div>
        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="btn" onClick={onClose}>
            Cancel
          </button>
          <button type="submit" className="btn btn-primary" disabled={busy}>
            {busy ? "Creating..." : "Create Channel"}
          </button>
        </div>
      </form>
    </div>
  );
}

export function SpawnAgentModal({
  api,
  workspaceId,
  serverUrl,
  channels = [],
  activeChannelId,
  onSpawned,
  onClose,
}: {
  api: AwenApi;
  workspaceId: string;
  serverUrl: string;
  channels?: Channel[];
  activeChannelId?: string;
  onSpawned: (actor: Actor, profile?: AgentProfile, addedChannelIds?: string[]) => void;
  onClose: () => void;
}) {
  const selectableChannels = useMemo(
    () => channels.filter((c) => !c.archived_at && (c.kind === "public" || c.kind === "private")),
    [channels],
  );
  const [handle, setHandle] = useState("scout");
  const [displayName, setDisplayName] = useState("Scout Agent");
  const [instructions, setInstructions] = useState("");
  const [autonomy, setAutonomy] = useState<AgentAutonomy>("on_request");
  const [sendMode, setSendMode] = useState<AgentSendMode>("draft");
  const [selectedChannelIds, setSelectedChannelIds] = useState<string[]>(() => {
    if (activeChannelId && selectableChannels.some((c) => c.id === activeChannelId)) {
      return [activeChannelId];
    }
    const general = selectableChannels.find((c) => c.name === "general");
    return general ? [general.id] : [];
  });
  const [created, setCreated] = useState<AgentCreateResponse | null>(null);
  const [addedChannelNames, setAddedChannelNames] = useState<string[]>([]);
  const [channelWarnings, setChannelWarnings] = useState<string[]>([]);
  const [copied, setCopied] = useState(false);
  const [copiedMcp, setCopiedMcp] = useState(false);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);

  function toggleChannel(channelId: string) {
    setSelectedChannelIds((prev) =>
      prev.includes(channelId) ? prev.filter((id) => id !== channelId) : [...prev, channelId],
    );
  }

  async function submit(e: FormEvent) {
    e.preventDefault();
    setError("");
    setBusy(true);
    try {
      const res = await api.createAgent(workspaceId, {
        handle: handle.trim(),
        display_name: displayName.trim() || handle.trim(),
        instructions: instructions.trim(),
        autonomy,
        send_mode: sendMode,
      });

      const addedIds: string[] = [];
      const addedNames: string[] = [];
      const warnings: string[] = [];
      for (const cid of selectedChannelIds) {
        const ch = selectableChannels.find((c) => c.id === cid);
        try {
          await api.addChannelMember(cid, res.actor.id, "member");
          addedIds.push(cid);
          if (ch) addedNames.push(`#${ch.name}`);
        } catch (err) {
          const reason = err instanceof Error ? err.message : "failed to add";
          warnings.push(`#${ch?.name ?? cid}: ${reason}`);
        }
      }

      setAddedChannelNames(addedNames);
      setChannelWarnings(warnings);
      setCreated(res);
      onSpawned(res.actor, res.profile, addedIds);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to spawn agent");
    } finally {
      setBusy(false);
    }
  }

  const resolvedUrl = serverUrl || "http://127.0.0.1:8080";
  const mcpSnippet = created
    ? JSON.stringify(
        {
          mcpServers: {
            awen: {
              command: "./build/awen",
              args: ["mcp"],
              env: {
                AWEN_URL: resolvedUrl,
                AWEN_TOKEN: created.token,
              },
            },
          },
        },
        null,
        2,
      )
    : "";

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <div
        className="modal-card spawn-agent-modal"
        style={{ maxWidth: 560 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div className="modal-header">
          <h3 className="modal-title" style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <Bot size={18} color="#38bdf8" /> Spawn First-Class AI Agent
          </h3>
          <button type="button" className="icon-btn" onClick={onClose}>
            <X size={16} />
          </button>
        </div>

        {!created ? (
          <form onSubmit={submit} className="spawn-agent-form">
            {error && <div className="error-banner">{error}</div>}
            <p className="auth-subtitle" style={{ marginBottom: 14 }}>
              Agents get their own workspace identity, channel memberships, profile, and audit trail, linked to your account.
            </p>
            <div className="agent-form-row">
              <div className="field" style={{ flex: 1 }}>
                <label>Agent Handle</label>
                <input
                  className="input"
                  required
                  autoFocus
                  placeholder="scout"
                  value={handle}
                  onChange={(e) => setHandle(e.target.value)}
                />
              </div>
              <div className="field" style={{ flex: 1 }}>
                <label>Display Name</label>
                <input
                  className="input"
                  placeholder="Scout Agent"
                  value={displayName}
                  onChange={(e) => setDisplayName(e.target.value)}
                />
              </div>
            </div>

            <div className="field">
              <label>Role &amp; Instructions</label>
              <textarea
                className="textarea"
                rows={3}
                placeholder="e.g. Triage customer issues in #support, summarize context, and draft clear replies."
                value={instructions}
                onChange={(e) => setInstructions(e.target.value)}
              />
            </div>

            <div className="field">
              <label>Autonomy</label>
              <div className="choice-grid cols-3">
                {AUTONOMY_OPTIONS.map((opt) => (
                  <button
                    key={opt.value}
                    type="button"
                    className={`choice-card ${autonomy === opt.value ? "active" : ""}`}
                    onClick={() => setAutonomy(opt.value)}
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
                    className={`choice-card ${sendMode === opt.value ? "active" : ""}`}
                    onClick={() => setSendMode(opt.value)}
                  >
                    <span className="choice-card-title">{opt.label}</span>
                    <span className="choice-card-desc">{opt.description}</span>
                  </button>
                ))}
              </div>
            </div>

            {selectableChannels.length > 0 && (
              <div className="field">
                <label>
                  Add to Channels{" "}
                  <span style={{ fontWeight: 400, color: "var(--text-muted)" }}>
                    ({selectedChannelIds.length} selected · channel membership is the permission boundary)
                  </span>
                </label>
                <div className="channel-checklist">
                  {selectableChannels.map((ch) => {
                    const checked = selectedChannelIds.includes(ch.id);
                    return (
                      <label
                        key={ch.id}
                        className={`channel-check-item ${checked ? "checked" : ""}`}
                      >
                        <input
                          type="checkbox"
                          checked={checked}
                          onChange={() => toggleChannel(ch.id)}
                        />
                        {ch.kind === "private" ? <Lock size={12} /> : <Hash size={12} />}
                        <span>{ch.name}</span>
                      </label>
                    );
                  })}
                </div>
              </div>
            )}

            <div style={{ display: "flex", justifyContent: "flex-end", gap: 8, marginTop: 4 }}>
              <button type="button" className="btn" onClick={onClose}>
                Cancel
              </button>
              <button type="submit" className="btn btn-primary" disabled={busy}>
                {busy ? "Spawning..." : "Spawn Agent"}
              </button>
            </div>
          </form>
        ) : (
          <div>
            <p className="auth-subtitle" style={{ marginBottom: 10 }}>
              Agent <strong>@{created.actor.handle}</strong> is live. Save this bearer token — it is only shown once.
            </p>
            {addedChannelNames.length > 0 && (
              <div className="agent-spawn-summary">
                Added to channels: <strong>{addedChannelNames.join(", ")}</strong>
              </div>
            )}
            {channelWarnings.length > 0 && (
              <div className="error-banner" style={{ marginBottom: 10 }}>
                Could not add to some channels: {channelWarnings.join("; ")}
              </div>
            )}
            <div className="field">
              <label>Agent Bearer Token</label>
              <div style={{ display: "flex", gap: 6 }}>
                <input className="input" readOnly value={created.token} />
                <button
                  type="button"
                  className="btn"
                  onClick={() => {
                    void navigator.clipboard.writeText(created.token);
                    setCopied(true);
                    window.setTimeout(() => setCopied(false), 1800);
                  }}
                >
                  {copied ? <Check size={14} /> : <Copy size={14} />}
                </button>
              </div>
            </div>
            <div className="field">
              <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between" }}>
                <label>Connect via MCP (`awen mcp`)</label>
                <button
                  type="button"
                  className="btn btn-sm btn-ghost"
                  onClick={() => {
                    void navigator.clipboard.writeText(mcpSnippet);
                    setCopiedMcp(true);
                    window.setTimeout(() => setCopiedMcp(false), 1800);
                  }}
                >
                  {copiedMcp ? <Check size={12} /> : <Copy size={12} />}
                  <span>{copiedMcp ? "Copied" : "Copy"}</span>
                </button>
              </div>
              <pre className="code-block">{mcpSnippet}</pre>
            </div>
            <div style={{ display: "flex", justifyContent: "flex-end" }}>
              <button type="button" className="btn btn-primary" onClick={onClose}>
                Done
              </button>
            </div>
          </div>
        )}
      </div>
    </div>
  );
}

export function AddMemberModal({
  api,
  channel,
  actors,
  onClose,
}: {
  api: AwenApi;
  channel: Channel;
  actors: Actor[];
  onClose: () => void;
}) {
  const activeActors = actors.filter((a) => a.status === "active");
  const [selectedId, setSelectedId] = useState(activeActors[0]?.id ?? "");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (!selectedId) return;
    setBusy(true);
    setError("");
    try {
      await api.addChannelMember(channel.id, selectedId, "member");
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to add member");
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <form className="modal-card" onClick={(e) => e.stopPropagation()} onSubmit={submit}>
        <div className="modal-header">
          <h3 className="modal-title" style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <UserPlus size={16} /> Add Member to #{channel.name}
          </h3>
          <button type="button" className="icon-btn" onClick={onClose}>
            <X size={16} />
          </button>
        </div>
        {error && <div className="error-banner">{error}</div>}
        <div className="field">
          <label>Human or AI Agent</label>
          <select className="select" value={selectedId} onChange={(e) => setSelectedId(e.target.value)}>
            {activeActors.map((a) => (
              <option key={a.id} value={a.id}>
                {a.display_name} (@{a.handle}) — {a.kind}
              </option>
            ))}
          </select>
        </div>
        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="btn" onClick={onClose}>
            Cancel
          </button>
          <button type="submit" className="btn btn-primary" disabled={busy || !selectedId}>
            {busy ? "Adding..." : "Add to Channel"}
          </button>
        </div>
      </form>
    </div>
  );
}

export interface SearchHitSelection {
  channelId: string;
  messageId?: string;
  seq?: number;
}

const SEARCH_FILTER_CHIPS: ReadonlyArray<{
  token: string;
  label: string;
  title: string;
  toggleable?: boolean;
}> = [
  { token: "from:@", label: "from:@", title: "Filter by author handle (e.g. from:@alice)" },
  { token: "in:#", label: "in:#", title: "Filter by channel name (e.g. in:#general)" },
  { token: "has:file", label: "has:file", title: "Only messages with file attachments", toggleable: true },
  { token: "has:link", label: "has:link", title: "Only messages with links or previews", toggleable: true },
  { token: "after:", label: "after:", title: "Only items on/after YYYY-MM-DD (e.g. after:2026-01-01)" },
];

const INCOMPLETE_FILTER_RE = /^(from:@?|in:#?|after:|before:|has:)$/i;

function hasFilterToken(query: string, token: string): boolean {
  const lower = token.toLowerCase();
  const parts = query.trim().split(/\s+/);
  return parts.some((part) => {
    const p = part.toLowerCase();
    if (lower === "has:file") return p === "has:file" || p === "has:attachment";
    return p === lower;
  });
}

function isOnlyIncompleteFilters(query: string): boolean {
  const parts = query.trim().split(/\s+/).filter(Boolean);
  return parts.length > 0 && parts.every((part) => INCOMPLETE_FILTER_RE.test(part));
}

export function SearchModal({
  api,
  workspaceId,
  channelsById,
  initialQuery = "",
  onSelectHit,
  onClose,
}: {
  api: AwenApi;
  workspaceId: string;
  channelsById: Record<string, Channel>;
  initialQuery?: string;
  onSelectHit: (hit: SearchHitSelection) => void;
  onClose: () => void;
}) {
  const [query, setQuery] = useState(initialQuery);
  const [hits, setHits] = useState<SearchHit[]>([]);
  const [loading, setLoading] = useState(false);
  const inputRef = useRef<HTMLInputElement | null>(null);
  const immediateRef = useRef(false);

  const trimmedQuery = query.trim();
  const incompleteOnly = isOnlyIncompleteFilters(trimmedQuery);

  useEffect(() => {
    if (!trimmedQuery || incompleteOnly) {
      setHits([]);
      setLoading(false);
      return;
    }
    let cancelled = false;
    const delay = immediateRef.current ? 0 : 180;
    immediateRef.current = false;
    const timer = window.setTimeout(() => {
      setLoading(true);
      api
        .search(workspaceId, trimmedQuery)
        .then((res) => {
          if (!cancelled) setHits(res.hits ?? []);
        })
        .catch(() => {
          if (!cancelled) setHits([]);
        })
        .finally(() => {
          if (!cancelled) setLoading(false);
        });
    }, delay);
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
    };
  }, [api, workspaceId, trimmedQuery, incompleteOnly]);

  function applyFilterChip(chip: (typeof SEARCH_FILTER_CHIPS)[number]) {
    let nextQuery = "";
    if (chip.toggleable && hasFilterToken(query, chip.token)) {
      const lower = chip.token.toLowerCase();
      nextQuery = query
        .trim()
        .split(/\s+/)
        .filter((part) => {
          const p = part.toLowerCase();
          if (lower === "has:file") return p !== "has:file" && p !== "has:attachment";
          return p !== lower;
        })
        .join(" ");
    } else {
      const trimmed = query.trimEnd();
      nextQuery = trimmed ? `${trimmed} ${chip.token}` : chip.token;
    }
    if (chip.toggleable) {
      immediateRef.current = true;
    }
    setQuery(nextQuery);
    window.setTimeout(() => {
      const el = inputRef.current;
      if (el) {
        el.focus();
        el.setSelectionRange(nextQuery.length, nextQuery.length);
      }
    }, 0);
  }

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <div className="modal-card" style={{ maxWidth: 580 }} onClick={(e) => e.stopPropagation()}>
        <div className="modal-header">
          <h3 className="modal-title" style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <Search size={16} /> Search Messages &amp; Sync Transcripts
          </h3>
          <button type="button" className="icon-btn" onClick={onClose}>
            <X size={16} />
          </button>
        </div>
        <input
          ref={inputRef}
          className="input"
          autoFocus
          placeholder="Search messages & Syncs (e.g. from:@alice in:#general has:file)..."
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          style={{ marginBottom: 8 }}
        />
        <div className="search-filter-chips" role="toolbar" aria-label="Quick search filters">
          {SEARCH_FILTER_CHIPS.map((chip) => {
            const active = chip.toggleable ? hasFilterToken(query, chip.token) : false;
            return (
              <button
                key={chip.token}
                type="button"
                className={`search-filter-chip${active ? " active" : ""}`}
                title={chip.title}
                onClick={() => applyFilterChip(chip)}
              >
                {chip.label}
              </button>
            );
          })}
        </div>
        <div style={{ maxHeight: 340, overflowY: "auto" }}>
          {loading && <div style={{ fontSize: 12.5, color: "var(--text-muted)", padding: 8 }}>Searching...</div>}
          {!loading && incompleteOnly && (
            <div style={{ fontSize: 12.5, color: "var(--text-muted)", padding: 8 }}>
              Type a value after the filter (e.g. from:@alice, in:#general, after:2026-01-01).
            </div>
          )}
          {!loading && trimmedQuery && !incompleteOnly && hits.length === 0 && (
            <div style={{ fontSize: 12.5, color: "var(--text-muted)", padding: 8 }}>No matches found.</div>
          )}
          {hits.map((h) => {
            const ch = channelsById[h.channel_id];
            return (
              <button
                key={`${h.source}:${h.id}`}
                type="button"
                className="search-hit"
                onClick={() => {
                  onSelectHit({
                    channelId: h.channel_id,
                    messageId: h.source === "message" ? h.id : undefined,
                    seq: h.seq,
                  });
                  onClose();
                }}
              >
                <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 8 }}>
                  <span style={{ fontSize: 11.5, color: "var(--text-secondary)", display: "flex", alignItems: "center", gap: 5 }}>
                    {h.source === "jam_transcript" ? <Mic size={12} color="#22c55e" /> : <Hash size={12} />}
                    {ch ? `#${ch.name}` : h.channel_id}
                    {h.label ? ` · ${h.label}` : ""}
                  </span>
                  <span className={`badge ${h.source === "jam_transcript" ? "badge-jam" : "badge-agent"}`}>
                    {h.source === "jam_transcript" ? "Sync Transcript" : "Message"}
                  </span>
                </div>
                <div style={{ fontSize: 13.5, color: h.snippet ? "var(--text-primary)" : "var(--text-muted)" }}>
                  {h.snippet || "(file attachment)"}
                </div>
              </button>
            );
          })}
        </div>
      </div>
    </div>
  );
}
