import { useEffect, useMemo, useRef, useState } from "react";
import { Bot, Hash, Lock, MessageCircle, Search, Users, X } from "lucide-react";
import type { Actor, Channel } from "../lib/types";

export type QuickSwitcherMode = "all" | "dm";

interface QuickSwitcherModalProps {
  mode: QuickSwitcherMode;
  channels: Channel[];
  actors: Actor[];
  meId?: string;
  activeChannelId: string;
  unreadByChannel: Record<string, number>;
  draftChannelIds: Set<string>;
  onSelectChannel: (channelId: string) => void;
  onStartDm: (actor: Actor) => void;
  onOpenNewDm?: () => void;
  onSearchMessages: (query: string) => void;
  onClose: () => void;
}

type SwitcherItem =
  | {
      key: string;
      kind: "channel";
      channel: Channel;
      label: string;
      sub: string;
      unread: number;
      hasDraft: boolean;
    }
  | {
      key: string;
      kind: "actor";
      actor: Actor;
      label: string;
      sub: string;
    }
  | {
      key: string;
      kind: "search";
      query: string;
      label: string;
      sub: string;
    };

export function QuickSwitcherModal({
  mode,
  channels,
  actors,
  meId,
  activeChannelId,
  unreadByChannel,
  draftChannelIds,
  onSelectChannel,
  onStartDm,
  onOpenNewDm,
  onSearchMessages,
  onClose,
}: QuickSwitcherModalProps) {
  const [query, setQuery] = useState("");
  const [selectedIndex, setSelectedIndex] = useState(0);
  const inputRef = useRef<HTMLInputElement | null>(null);

  useEffect(() => {
    inputRef.current?.focus();
  }, []);

  const items = useMemo<SwitcherItem[]>(() => {
    const q = query.trim().toLowerCase().replace(/^[#@]/, "");
    const out: SwitcherItem[] = [];

    const relevantChannels = channels
      .filter((c) => {
        if (mode === "dm") return c.kind === "dm" || c.kind === "group_dm";
        return true;
      })
      .filter((c) => !q || c.name.toLowerCase().includes(q) || (c.topic ?? "").toLowerCase().includes(q))
      .sort((a, b) => {
        const ua = unreadByChannel[a.id] ?? 0;
        const ub = unreadByChannel[b.id] ?? 0;
        if (ua !== ub) return ub - ua;
        if (!q) {
          const da = draftChannelIds.has(a.id) ? 1 : 0;
          const db = draftChannelIds.has(b.id) ? 1 : 0;
          if (da !== db) return db - da;
        }
        return a.name.localeCompare(b.name);
      });

    for (const ch of relevantChannels) {
      out.push({
        key: `ch:${ch.id}`,
        kind: "channel",
        channel: ch,
        label: ch.kind === "dm" || ch.kind === "group_dm" ? ch.name : `#${ch.name}`,
        sub:
          ch.topic ||
          (ch.kind === "group_dm"
            ? "Group DM"
            : ch.kind === "dm"
              ? "Direct message"
              : ch.kind === "private"
                ? "Private channel"
                : "Channel"),
        unread: unreadByChannel[ch.id] ?? 0,
        hasDraft: draftChannelIds.has(ch.id),
      });
    }

    const relevantActors = actors
      .filter((a) => a.status === "active" && a.id !== meId)
      .filter((a) => !q || a.handle.toLowerCase().includes(q) || a.display_name.toLowerCase().includes(q));

    for (const a of relevantActors) {
      out.push({
        key: `act:${a.id}`,
        kind: "actor",
        actor: a,
        label: a.display_name,
        sub: a.kind === "agent" ? `@${a.handle} · AI Agent` : `@${a.handle} · Direct message`,
      });
    }

    if (query.trim()) {
      out.push({
        key: `search:${query.trim()}`,
        kind: "search",
        query: query.trim(),
        label: `Search messages for "${query.trim()}"`,
        sub: "Full-text search across channels & Sync transcripts",
      });
    }

    return out.slice(0, 14);
  }, [actors, channels, draftChannelIds, meId, mode, query, unreadByChannel]);

  useEffect(() => {
    setSelectedIndex(0);
  }, [query, mode]);

  function activate(item: SwitcherItem) {
    if (item.kind === "channel") {
      onSelectChannel(item.channel.id);
      onClose();
    } else if (item.kind === "actor") {
      onStartDm(item.actor);
      onClose();
    } else {
      onSearchMessages(item.query);
      onClose();
    }
  }

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <div className="modal switcher-modal" onClick={(e) => e.stopPropagation()}>
        <div className="switcher-input-wrap">
          <Search size={15} color="var(--text-muted)" />
          <input
            ref={inputRef}
            className="switcher-input"
            placeholder={
              mode === "dm"
                ? "Jump to a direct message, teammate, or AI agent..."
                : "Jump to a channel, DM, person, or search messages..."
            }
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Escape") {
                e.preventDefault();
                onClose();
                return;
              }
              if (e.key === "ArrowDown") {
                e.preventDefault();
                setSelectedIndex((i) => (items.length ? (i + 1) % items.length : 0));
                return;
              }
              if (e.key === "ArrowUp") {
                e.preventDefault();
                setSelectedIndex((i) => (items.length ? (i - 1 + items.length) % items.length : 0));
                return;
              }
              if (e.key === "Enter") {
                e.preventDefault();
                const picked = items[selectedIndex] ?? items[0];
                if (picked) activate(picked);
              }
            }}
          />
          {onOpenNewDm && (
            <button
              type="button"
              className="btn btn-sm switcher-new-dm-btn"
              onClick={() => {
                onClose();
                onOpenNewDm();
              }}
              title="Start a 1:1 or multi-person Group DM"
            >
              <Users size={13} />
              <span>New Group DM</span>
            </button>
          )}
          <button type="button" className="icon-btn" onClick={onClose} title="Close (Esc)">
            <X size={15} />
          </button>
        </div>

        <div className="switcher-list" role="listbox" aria-label="Quick Switcher">
          {items.length === 0 ? (
            <div className="switcher-empty">No matching channels or people.</div>
          ) : (
            items.map((item, idx) => {
              const isSelected = idx === selectedIndex;
              const isCurrent = item.kind === "channel" && item.channel.id === activeChannelId;
              return (
                <button
                  key={item.key}
                  type="button"
                  role="option"
                  aria-selected={isSelected}
                  className={`switcher-row ${isSelected ? "active" : ""}`}
                  onMouseEnter={() => setSelectedIndex(idx)}
                  onClick={() => activate(item)}
                >
                  <span className="switcher-row-left">
                    {item.kind === "channel" ? (
                      item.channel.kind === "group_dm" ? (
                        <Users size={14} color="var(--text-secondary)" />
                      ) : item.channel.kind === "dm" ? (
                        <MessageCircle size={14} color="var(--text-secondary)" />
                      ) : item.channel.kind === "private" ? (
                        <Lock size={14} color="var(--text-secondary)" />
                      ) : (
                        <Hash size={14} color="var(--text-secondary)" />
                      )
                    ) : item.kind === "actor" ? (
                      <span
                        className={`avatar ${item.actor.kind === "agent" ? "agent" : ""}`}
                        style={{ width: 20, height: 20, fontSize: 10 }}
                      >
                        {item.actor.kind === "agent" ? (
                          <Bot size={11} />
                        ) : (
                          item.actor.display_name.slice(0, 1).toUpperCase()
                        )}
                      </span>
                    ) : (
                      <Search size={14} color="#a5b4fc" />
                    )}
                    <span className="switcher-label">
                      {item.label}
                      {isCurrent && <span className="switcher-current">current</span>}
                      {item.kind === "channel" && item.hasDraft && (
                        <span className="switcher-draft">draft</span>
                      )}
                    </span>
                  </span>
                  <span className="switcher-row-right">
                    <span className="switcher-sub">{item.sub}</span>
                    {item.kind === "channel" && item.unread > 0 && (
                      <span className="unread-pill">{item.unread}</span>
                    )}
                  </span>
                </button>
              );
            })
          )}
        </div>

        <div className="switcher-footer">
          <span>↑↓ navigate · Enter open · Esc close</span>
          <span>⌘G for full search · ? or ⌘/ all shortcuts</span>
        </div>
      </div>
    </div>
  );
}
