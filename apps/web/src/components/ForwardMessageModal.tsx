import { useEffect, useMemo, useRef, useState, type FormEvent } from "react";
import { Bot, Check, Forward, Hash, Lock, MessageCircle, Paperclip, Search, Users, X } from "lucide-react";
import type { AwenApi } from "../lib/api";
import type { Actor, Channel, Message } from "../lib/types";
import { UNKNOWN_ACTOR_NAME } from "../lib/types";

export interface ForwardMessageModalProps {
  api: AwenApi;
  message: Message;
  sourceChannel?: Channel;
  author?: Actor;
  channels: Channel[];
  actors: Actor[];
  meId?: string;
  onForwarded: (targetChannel: Channel, postedMessage: Message) => void;
  onClose: () => void;
}

function channelDisplayName(ch?: Channel): string {
  if (!ch) return "a channel";
  return ch.kind === "dm" || ch.kind === "group_dm" ? ch.name : `#${ch.name}`;
}

function formatTime(unixSec: number): string {
  if (!unixSec) return "";
  return new Date(unixSec * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
}

function buildForwardedBody(
  message: Message,
  author: Actor | undefined,
  sourceChannel: Channel | undefined,
  comment: string,
): string {
  const authorName = author?.display_name ?? UNKNOWN_ACTOR_NAME;
  const sourceLabel = channelDisplayName(sourceChannel);
  const quoteLines: string[] = [`> **${authorName}** · ${sourceLabel}`];

  const trimmedBody = (message.body ?? "").trim();
  if (trimmedBody) {
    for (const line of trimmedBody.split("\n")) {
      quoteLines.push(line ? `> ${line}` : ">");
    }
  }

  if (message.attachments && message.attachments.length > 0) {
    const names = message.attachments.map((a) => a.filename).join(", ");
    quoteLines.push(`> 📎 ${names}`);
  }

  const blockquote = quoteLines.join("\n");
  const trimmedComment = comment.trim();
  return trimmedComment ? `${trimmedComment}\n\n${blockquote}` : blockquote;
}

export function ForwardMessageModal({
  api,
  message,
  sourceChannel,
  author,
  channels,
  actors,
  meId,
  onForwarded,
  onClose,
}: ForwardMessageModalProps) {
  const [query, setQuery] = useState("");
  const [selectedChannelId, setSelectedChannelId] = useState<string>("");
  const [comment, setComment] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const searchRef = useRef<HTMLInputElement | null>(null);

  useEffect(() => {
    searchRef.current?.focus();
  }, []);

  const actorsById = useMemo(() => {
    const map: Record<string, Actor> = {};
    for (const a of actors) map[a.id] = a;
    return map;
  }, [actors]);

  const filteredChannels = useMemo(() => {
    const q = query.trim().toLowerCase().replace(/^[#@]/, "");
    return channels
      .filter((c) => !c.archived_at)
      .filter((c) => {
        if (!q) return true;
        if (c.name.toLowerCase().includes(q)) return true;
        if ((c.topic ?? "").toLowerCase().includes(q)) return true;
        if (c.dm_key && c.dm_key.startsWith("dm:")) {
          const peerIds = c.dm_key
            .slice(3)
            .split(",")
            .filter((id) => id && id !== meId);
          for (const pid of peerIds) {
            const peer = actorsById[pid];
            if (
              peer &&
              (peer.display_name.toLowerCase().includes(q) || peer.handle.toLowerCase().includes(q))
            ) {
              return true;
            }
          }
        }
        return false;
      })
      .sort((a, b) => {
        const aIsDm = a.kind === "dm" || a.kind === "group_dm" ? 1 : 0;
        const bIsDm = b.kind === "dm" || b.kind === "group_dm" ? 1 : 0;
        if (aIsDm !== bIsDm) return aIsDm - bIsDm;
        return a.name.localeCompare(b.name);
      });
  }, [channels, query, actorsById, meId]);

  const selectedChannel = useMemo(
    () => channels.find((c) => c.id === selectedChannelId) ?? null,
    [channels, selectedChannelId],
  );

  async function submit(e?: FormEvent) {
    e?.preventDefault();
    if (!selectedChannel || busy) return;
    setError("");
    setBusy(true);
    try {
      const formattedBody = buildForwardedBody(message, author, sourceChannel, comment);
      const posted = await api.postMessage(selectedChannel.id, formattedBody);
      onForwarded(selectedChannel, posted);
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to forward message");
    } finally {
      setBusy(false);
    }
  }

  const isAgent = author?.kind === "agent";
  const authorName = author?.display_name ?? UNKNOWN_ACTOR_NAME;
  const previewBody = (message.body ?? "").trim();
  const truncatedBody = previewBody.length > 260 ? `${previewBody.slice(0, 260).trimEnd()}…` : previewBody;
  const attachments = message.attachments ?? [];

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <form className="modal-card forward-modal" onClick={(e) => e.stopPropagation()} onSubmit={submit}>
        <div className="modal-header">
          <h3 className="modal-title" style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <Forward size={17} color="var(--accent-hover)" /> Forward Message
          </h3>
          <button type="button" className="icon-btn" onClick={onClose} title="Close (Esc)">
            <X size={16} />
          </button>
        </div>

        {error && <div className="error-banner">{error}</div>}

        <div className="forward-preview">
          <div className="forward-preview-head">
            <span className={`avatar ${isAgent ? "agent" : ""}`} style={{ width: 22, height: 22, fontSize: 10 }}>
              {isAgent ? <Bot size={12} /> : authorName.slice(0, 1).toUpperCase()}
            </span>
            <span className="forward-preview-author">{authorName}</span>
            <span className="forward-preview-source">in {channelDisplayName(sourceChannel)}</span>
            {message.created_at > 0 && (
              <span className="forward-preview-time">{formatTime(message.created_at)}</span>
            )}
          </div>
          {truncatedBody && <div className="forward-preview-body">{truncatedBody}</div>}
          {attachments.length > 0 && (
            <div className="forward-preview-attachments">
              {attachments.slice(0, 3).map((att) => (
                <span key={att.id} className="forward-preview-att-chip">
                  <Paperclip size={11} />
                  <span>{att.filename}</span>
                </span>
              ))}
              {attachments.length > 3 && (
                <span className="forward-preview-att-more">+{attachments.length - 3} more</span>
              )}
            </div>
          )}
        </div>

        <div className="field">
          <label>Forward to</label>
          <div className="forward-search-wrap">
            <Search size={14} color="var(--text-muted)" />
            <input
              ref={searchRef}
              className="forward-search-input"
              placeholder="Search channels or direct messages..."
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Escape") {
                  e.preventDefault();
                  onClose();
                } else if (e.key === "ArrowDown" && filteredChannels.length > 0) {
                  e.preventDefault();
                  const curIdx = filteredChannels.findIndex((c) => c.id === selectedChannelId);
                  const next = filteredChannels[(curIdx + 1) % filteredChannels.length];
                  if (next) setSelectedChannelId(next.id);
                } else if (e.key === "ArrowUp" && filteredChannels.length > 0) {
                  e.preventDefault();
                  const curIdx = filteredChannels.findIndex((c) => c.id === selectedChannelId);
                  const next =
                    filteredChannels[(curIdx <= 0 ? filteredChannels.length : curIdx) - 1];
                  if (next) setSelectedChannelId(next.id);
                }
              }}
            />
          </div>

          <div className="forward-channel-list" role="listbox" aria-label="Destination channels and DMs">
            {filteredChannels.length === 0 ? (
              <div className="forward-channel-empty">No matching channels or DMs.</div>
            ) : (
              filteredChannels.map((ch) => {
                const isSelected = ch.id === selectedChannelId;
                const isSameChannel = ch.id === message.channel_id;
                return (
                  <button
                    key={ch.id}
                    type="button"
                    role="option"
                    aria-selected={isSelected}
                    className={`forward-channel-row ${isSelected ? "selected" : ""}`}
                    onClick={() => setSelectedChannelId(ch.id)}
                  >
                    <span className="forward-channel-left">
                      {ch.kind === "group_dm" ? (
                        <Users size={14} color="var(--text-secondary)" />
                      ) : ch.kind === "dm" ? (
                        <MessageCircle size={14} color="var(--text-secondary)" />
                      ) : ch.kind === "private" ? (
                        <Lock size={14} color="var(--text-secondary)" />
                      ) : (
                        <Hash size={14} color="var(--text-secondary)" />
                      )}
                      <span className="forward-channel-name">{channelDisplayName(ch)}</span>
                      {isSameChannel && <span className="forward-channel-tag">source</span>}
                    </span>
                    <span className="forward-channel-right">
                      {ch.topic && <span className="forward-channel-topic">{ch.topic}</span>}
                      {isSelected && <Check size={14} color="var(--accent-hover)" />}
                    </span>
                  </button>
                );
              })
            )}
          </div>
        </div>

        <div className="field" style={{ marginBottom: 16 }}>
          <label htmlFor="forward-comment-input">Comment</label>
          <textarea
            id="forward-comment-input"
            className="input forward-comment"
            rows={2}
            placeholder="Add a message (optional)..."
            value={comment}
            onChange={(e) => setComment(e.target.value)}
            onKeyDown={(e) => {
              if ((e.metaKey || e.ctrlKey) && e.key === "Enter" && selectedChannel && !busy) {
                e.preventDefault();
                void submit();
              } else if (e.key === "Escape") {
                e.preventDefault();
                onClose();
              }
            }}
          />
        </div>

        <div style={{ display: "flex", justifyContent: "flex-end", gap: 8 }}>
          <button type="button" className="btn" onClick={onClose}>
            Cancel
          </button>
          <button type="submit" className="btn btn-primary" disabled={busy || !selectedChannel}>
            <Forward size={14} />
            <span>
              {busy
                ? "Forwarding..."
                : selectedChannel
                  ? `Forward to ${channelDisplayName(selectedChannel)}`
                  : "Forward"}
            </span>
          </button>
        </div>
      </form>
    </div>
  );
}
