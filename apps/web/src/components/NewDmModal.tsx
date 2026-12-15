import { useEffect, useMemo, useRef, useState } from "react";
import { Bot, Check, Search, Users, X } from "lucide-react";
import type { AwenApi } from "../lib/api";
import type { Actor, Channel } from "../lib/types";

interface NewDmModalProps {
  api: AwenApi;
  workspaceId: string;
  actors: Actor[];
  meId?: string;
  onlineActorIds: Set<string>;
  onCreated: (channel: Channel) => void;
  onClose: () => void;
}

export function NewDmModal({
  api,
  workspaceId,
  actors,
  meId,
  onlineActorIds,
  onCreated,
  onClose,
}: NewDmModalProps) {
  const [query, setQuery] = useState("");
  const [selectedIds, setSelectedIds] = useState<string[]>([]);
  const [highlightedIndex, setHighlightedIndex] = useState(0);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const inputRef = useRef<HTMLInputElement | null>(null);

  useEffect(() => {
    inputRef.current?.focus();
  }, []);

  const eligibleActors = useMemo(() => {
    return actors
      .filter((a) => a.status === "active" && a.id !== meId)
      .sort((a, b) => {
        const oa = onlineActorIds.has(a.id) ? 1 : 0;
        const ob = onlineActorIds.has(b.id) ? 1 : 0;
        if (oa !== ob) return ob - oa;
        if (a.kind !== b.kind) return a.kind === "human" ? -1 : 1;
        return a.display_name.localeCompare(b.display_name);
      });
  }, [actors, meId, onlineActorIds]);

  const actorsById = useMemo(() => {
    const map: Record<string, Actor> = {};
    for (const a of eligibleActors) {
      map[a.id] = a;
    }
    return map;
  }, [eligibleActors]);

  const selectedSet = useMemo(() => new Set(selectedIds), [selectedIds]);

  const filteredActors = useMemo(() => {
    const q = query.trim().toLowerCase().replace(/^@/, "");
    if (!q) return eligibleActors;
    return eligibleActors.filter(
      (a) =>
        a.display_name.toLowerCase().includes(q) ||
        a.handle.toLowerCase().includes(q),
    );
  }, [eligibleActors, query]);

  useEffect(() => {
    setHighlightedIndex(0);
  }, [query]);

  function toggleActor(actorId: string) {
    setError("");
    setSelectedIds((prev) =>
      prev.includes(actorId) ? prev.filter((id) => id !== actorId) : [...prev, actorId],
    );
    inputRef.current?.focus();
  }

  function removeActor(actorId: string) {
    setError("");
    setSelectedIds((prev) => prev.filter((id) => id !== actorId));
    inputRef.current?.focus();
  }

  async function handleStart() {
    if (busy || selectedIds.length === 0) return;
    setError("");
    setBusy(true);
    try {
      const ch = await api.createOrGetDm(workspaceId, selectedIds);
      onCreated(ch);
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to start conversation");
    } finally {
      setBusy(false);
    }
  }

  const totalParticipants = selectedIds.length + 1;
  const isGroup = selectedIds.length > 1;
  const submitLabel = busy
    ? "Starting..."
    : isGroup
      ? `Start Group DM (${totalParticipants})`
      : "Start Conversation";

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <div
        className="modal-card new-dm-modal"
        role="dialog"
        aria-modal="true"
        aria-label="New Direct Message"
        onClick={(e) => e.stopPropagation()}
      >
        <div className="modal-header">
          <h3 className="modal-title" style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <Users size={17} color="var(--accent)" />
            <span>New Direct Message</span>
          </h3>
          <button type="button" className="icon-btn" onClick={onClose} title="Close (Esc)">
            <X size={16} />
          </button>
        </div>

        <p className="new-dm-subtitle">
          Select one person or AI agent for a 1:1 DM, or pick multiple for a Group DM.
        </p>

        {error && <div className="error-banner">{error}</div>}

        <div className="dm-chips" onClick={() => inputRef.current?.focus()}>
          <Search size={14} className="dm-chips-search-icon" />
          {selectedIds.map((id) => {
            const actor = actorsById[id];
            if (!actor) return null;
            return (
              <span
                key={id}
                className={`dm-chip ${actor.kind === "agent" ? "agent" : ""}`}
              >
                {actor.kind === "agent" && <Bot size={11} />}
                <span className="dm-chip-label">{actor.display_name}</span>
                <button
                  type="button"
                  className="dm-chip-remove"
                  aria-label={`Remove ${actor.display_name}`}
                  onClick={(e) => {
                    e.stopPropagation();
                    removeActor(id);
                  }}
                >
                  <X size={11} />
                </button>
              </span>
            );
          })}
          <input
            ref={inputRef}
            className="dm-chips-input"
            placeholder={
              selectedIds.length === 0
                ? "Search teammates or AI agents..."
                : "Add another person or agent..."
            }
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Escape") {
                e.preventDefault();
                onClose();
                return;
              }
              if (e.key === "Backspace" && query === "" && selectedIds.length > 0) {
                e.preventDefault();
                removeActor(selectedIds[selectedIds.length - 1]);
                return;
              }
              if (e.key === "ArrowDown") {
                e.preventDefault();
                if (filteredActors.length > 0) {
                  setHighlightedIndex((i) => (i + 1) % filteredActors.length);
                }
                return;
              }
              if (e.key === "ArrowUp") {
                e.preventDefault();
                if (filteredActors.length > 0) {
                  setHighlightedIndex((i) => (i - 1 + filteredActors.length) % filteredActors.length);
                }
                return;
              }
              if (e.key === "Enter") {
                e.preventDefault();
                if ((e.metaKey || e.ctrlKey) && selectedIds.length > 0) {
                  void handleStart();
                  return;
                }
                if (query.trim() !== "" && filteredActors.length > 0) {
                  const picked = filteredActors[highlightedIndex] ?? filteredActors[0];
                  if (picked) {
                    toggleActor(picked.id);
                    setQuery("");
                  }
                  return;
                }
                if (selectedIds.length > 0) {
                  void handleStart();
                  return;
                }
                if (filteredActors.length > 0) {
                  const picked = filteredActors[highlightedIndex] ?? filteredActors[0];
                  if (picked) toggleActor(picked.id);
                }
              }
            }}
          />
        </div>

        <div className="dm-picker-list" role="listbox" aria-label="Workspace members and AI agents" aria-multiselectable="true">
          {filteredActors.length === 0 ? (
            <div className="dm-picker-empty">
              {eligibleActors.length === 0
                ? "No other active teammates or AI agents in this workspace yet."
                : `No people or agents matching "${query.trim()}".`}
            </div>
          ) : (
            filteredActors.map((actor, idx) => {
              const isSelected = selectedSet.has(actor.id);
              const isHighlighted = idx === highlightedIndex;
              const isOnline = onlineActorIds.has(actor.id);
              const dotClass = isOnline ? "online" : actor.kind === "agent" ? "agent" : "offline";
              const dotTitle = isOnline ? "Online" : actor.kind === "agent" ? "AI Agent" : "Offline";
              const statusSummary = [actor.status_emoji, actor.status_text].filter(Boolean).join(" ");

              return (
                <button
                  key={actor.id}
                  type="button"
                  role="option"
                  aria-selected={isSelected}
                  className={`dm-picker-row ${isSelected ? "selected" : ""} ${isHighlighted ? "highlighted" : ""}`}
                  onMouseEnter={() => setHighlightedIndex(idx)}
                  onClick={() => {
                    toggleActor(actor.id);
                    if (query.trim()) setQuery("");
                  }}
                >
                  <span className="dm-picker-row-left">
                    <span className="avatar-wrap">
                      <span className={`avatar ${actor.kind === "agent" ? "agent" : ""}`}>
                        {actor.kind === "agent" ? (
                          <Bot size={13} />
                        ) : (
                          actor.display_name.slice(0, 1).toUpperCase()
                        )}
                      </span>
                      <span className={`presence-dot ${dotClass}`} title={dotTitle} />
                    </span>
                    <span className="dm-picker-meta">
                      <span className="dm-picker-name-row">
                        <span className="dm-picker-name">{actor.display_name}</span>
                        <span className="dm-picker-handle">@{actor.handle}</span>
                        {actor.kind === "agent" && (
                          <span className="badge badge-agent">AI Agent</span>
                        )}
                      </span>
                      {statusSummary && (
                        <span className="dm-picker-status">{statusSummary}</span>
                      )}
                    </span>
                  </span>
                  <span className={`dm-picker-check ${isSelected ? "checked" : ""}`} aria-hidden="true">
                    {isSelected && <Check size={12} />}
                  </span>
                </button>
              );
            })
          )}
        </div>

        <div className="new-dm-footer">
          <span className="new-dm-hint">
            {selectedIds.length === 0
              ? "Select 1+ participants"
              : isGroup
                ? `You + ${selectedIds.length} others · Enter to start`
                : "1:1 Direct Message · Enter to start"}
          </span>
          <div style={{ display: "flex", gap: 8 }}>
            <button type="button" className="btn" onClick={onClose}>
              Cancel
            </button>
            <button
              type="button"
              className="btn btn-primary"
              disabled={busy || selectedIds.length === 0}
              onClick={() => void handleStart()}
            >
              {submitLabel}
            </button>
          </div>
        </div>
      </div>
    </div>
  );
}
