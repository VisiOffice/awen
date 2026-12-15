import { useEffect, useState, type FormEvent } from "react";
import { Bot, Check, Copy, Hash, Mic, Search, UserPlus, X } from "lucide-react";
import type { AwenApi } from "../lib/api";
import type { Actor, AgentCreateResponse, Channel, SearchHit } from "../lib/types";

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
  onSpawned,
  onClose,
}: {
  api: AwenApi;
  workspaceId: string;
  serverUrl: string;
  onSpawned: (actor: Actor) => void;
  onClose: () => void;
}) {
  const [handle, setHandle] = useState("scout");
  const [displayName, setDisplayName] = useState("Scout Agent");
  const [created, setCreated] = useState<AgentCreateResponse | null>(null);
  const [copied, setCopied] = useState(false);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);

  async function submit(e: FormEvent) {
    e.preventDefault();
    setError("");
    setBusy(true);
    try {
      const res = await api.createAgent(workspaceId, handle.trim(), displayName.trim() || handle.trim());
      setCreated(res);
      onSpawned(res.actor);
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
      <div className="modal-card" onClick={(e) => e.stopPropagation()}>
        <div className="modal-header">
          <h3 className="modal-title" style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <Bot size={18} color="#38bdf8" /> Spawn First-Class AI Agent
          </h3>
          <button type="button" className="icon-btn" onClick={onClose}>
            <X size={16} />
          </button>
        </div>

        {!created ? (
          <form onSubmit={submit}>
            {error && <div className="error-banner">{error}</div>}
            <p className="auth-subtitle" style={{ marginBottom: 14 }}>
              Agents get their own workspace identity, channel memberships, and audit trail, linked to your account.
            </p>
            <div className="field">
              <label>Agent Handle</label>
              <input
                className="input"
                required
                autoFocus
                value={handle}
                onChange={(e) => setHandle(e.target.value)}
              />
            </div>
            <div className="field">
              <label>Display Name</label>
              <input
                className="input"
                value={displayName}
                onChange={(e) => setDisplayName(e.target.value)}
              />
            </div>
            <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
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
              <label>Connect via MCP (`awen mcp`)</label>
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

  useEffect(() => {
    const q = query.trim();
    if (!q) {
      setHits([]);
      return;
    }
    const timer = window.setTimeout(() => {
      setLoading(true);
      api
        .search(workspaceId, q)
        .then((res) => setHits(res.hits ?? []))
        .catch(() => setHits([]))
        .finally(() => setLoading(false));
    }, 180);
    return () => window.clearTimeout(timer);
  }, [api, workspaceId, query]);

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <div className="modal-card" style={{ maxWidth: 580 }} onClick={(e) => e.stopPropagation()}>
        <div className="modal-header">
          <h3 className="modal-title" style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <Search size={16} /> Search Messages &amp; Jam Transcripts
          </h3>
          <button type="button" className="icon-btn" onClick={onClose}>
            <X size={16} />
          </button>
        </div>
        <input
          className="input"
          autoFocus
          placeholder="Search conversations, threads, and spoken Jam transcripts..."
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          style={{ marginBottom: 12 }}
        />
        <div style={{ maxHeight: 340, overflowY: "auto" }}>
          {loading && <div style={{ fontSize: 12.5, color: "var(--text-muted)", padding: 8 }}>Searching...</div>}
          {!loading && query.trim() && hits.length === 0 && (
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
                    {h.source === "jam_transcript" ? "Jam Transcript" : "Message"}
                  </span>
                </div>
                <div style={{ fontSize: 13.5, color: "var(--text-primary)" }}>{h.snippet}</div>
              </button>
            );
          })}
        </div>
      </div>
    </div>
  );
}
