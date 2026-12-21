import { useState, type KeyboardEvent } from "react";
import { Bot, Hash, Lock, Menu, MessageCircle, MessageSquare, PanelLeft, RefreshCw, Send } from "lucide-react";
import type { Actor, CustomEmoji, ThreadSummary } from "../lib/types";
import { UNKNOWN_ACTOR_NAME } from "../lib/types";
import {
  ExternalThreadBadge,
  ExternalThreadBanner,
  InternalNoteBadge,
  resolveInternalNoteSend,
} from "./ExternalThreadBadge";
import { MarkdownBody } from "./MarkdownBody";

interface ThreadsViewProps {
  threads: ThreadSummary[];
  loading: boolean;
  actorsById: Record<string, Actor>;
  customEmojiMap?: Record<string, CustomEmoji>;
  sidebarCollapsed: boolean;
  onShowSidebar: () => void;
  onOpenMobileMenu: () => void;
  onRefresh: () => void;
  onOpenChannel: (channelId: string) => void;
  onOpenThread: (channelId: string, rootId: string) => void;
  onReplyInThread: (
    channelId: string,
    rootId: string,
    body: string,
    alsoSend: boolean,
    internal?: boolean,
  ) => Promise<void>;
  onMentionClick?: (handle: string) => void;
  onChannelClick?: (channelName: string) => void;
}

function formatRelative(unixSec: number): string {
  if (!unixSec) return "";
  const diff = Math.max(0, Math.floor(Date.now() / 1000) - unixSec);
  if (diff < 60) return "just now";
  if (diff < 3600) return `${Math.floor(diff / 60)}m ago`;
  if (diff < 86400) return `${Math.floor(diff / 3600)}h ago`;
  return `${Math.floor(diff / 86400)}d ago`;
}

function formatTime(unixSec: number): string {
  if (!unixSec) return "";
  return new Date(unixSec * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
}

export function ThreadsView({
  threads,
  loading,
  actorsById,
  customEmojiMap,
  sidebarCollapsed,
  onShowSidebar,
  onOpenMobileMenu,
  onRefresh,
  onOpenChannel,
  onOpenThread,
  onReplyInThread,
  onMentionClick,
  onChannelClick,
}: ThreadsViewProps) {
  const [drafts, setDrafts] = useState<Record<string, string>>({});
  const [broadcastByRoot, setBroadcastByRoot] = useState<Record<string, boolean>>({});
  const [internalByRoot, setInternalByRoot] = useState<Record<string, boolean>>({});
  const [sendingRoot, setSendingRoot] = useState<string | null>(null);

  async function submitReply(t: ThreadSummary) {
    const raw = (drafts[t.root.id] ?? "").trim();
    const isExt = Boolean(t.root.external_thread);
    const resolved = resolveInternalNoteSend(raw, isExt, Boolean(internalByRoot[t.root.id]));
    if (!resolved.body || sendingRoot === t.root.id) return;
    setSendingRoot(t.root.id);
    try {
      await onReplyInThread(
        t.channel_id,
        t.root.id,
        resolved.body,
        resolved.internal ? false : Boolean(broadcastByRoot[t.root.id]),
        resolved.internal,
      );
      setDrafts((prev) => ({ ...prev, [t.root.id]: "" }));
      setBroadcastByRoot((prev) => ({ ...prev, [t.root.id]: false }));
    } finally {
      setSendingRoot(null);
    }
  }

  function onReplyKeyDown(e: KeyboardEvent<HTMLTextAreaElement>, t: ThreadSummary) {
    if (e.key === "Enter" && !e.shiftKey) {
      e.preventDefault();
      void submitReply(t);
    }
  }

  return (
    <main className="main-stage">
      <header className="channel-header">
        <div className="channel-title-wrap">
          <button
            type="button"
            className="icon-btn mobile-menu-btn"
            title="Open navigation"
            aria-label="Open navigation"
            onClick={onOpenMobileMenu}
          >
            <Menu size={18} />
          </button>
          {sidebarCollapsed && (
            <button
              type="button"
              className="icon-btn desktop-sidebar-toggle"
              title="Show Sidebar (⌘⇧D)"
              onClick={onShowSidebar}
            >
              <PanelLeft size={16} />
            </button>
          )}
          <MessageSquare size={16} />
          <span className="channel-name">Threads</span>
          <span className="channel-topic">— Threads you started or replied to across all channels</span>
        </div>
        <div className="header-actions">
          <button type="button" className="btn btn-sm" title="Refresh" onClick={onRefresh} disabled={loading}>
            <RefreshCw size={13} /> <span className="header-btn-label">Refresh</span>
          </button>
        </div>
      </header>

      <div className="messages-scroll threads-inbox">
        {loading && threads.length === 0 ? (
          <div className="empty-state">
            <p>Loading your threads...</p>
          </div>
        ) : threads.length === 0 ? (
          <div className="empty-state">
            <h3>No active threads yet</h3>
            <p>
              Hover any message in a channel and click <strong>Reply in Thread</strong> — every thread you start or
              reply to will show up here.
            </p>
          </div>
        ) : (
          threads.map((t) => {
            const rootAuthor = actorsById[t.root.author_id];
            const isAgent = rootAuthor?.kind === "agent";
            const hiddenCount = Math.max(0, t.root.reply_count - t.recent_replies.length);
            const chLabel = t.channel_kind === "dm" || t.channel_kind === "group_dm" ? t.channel_name : `#${t.channel_name}`;

            return (
              <section key={t.root.id} className={`thread-inbox-card ${t.unread ? "unread" : ""}`}>
                <div className="thread-inbox-head">
                  <button
                    type="button"
                    className="thread-inbox-channel"
                    onClick={() => onOpenChannel(t.channel_id)}
                  >
                    {t.channel_kind === "dm" || t.channel_kind === "group_dm" ? (
                      <MessageCircle size={13} />
                    ) : t.channel_kind === "private" ? (
                      <Lock size={13} />
                    ) : (
                      <Hash size={13} />
                    )}
                    <span>{t.channel_name}</span>
                  </button>
                  <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
                    {t.unread && <span className="unread-pill">New</span>}
                    <span className="thread-inbox-meta">
                      {t.root.reply_count} {t.root.reply_count === 1 ? "reply" : "replies"} ·{" "}
                      {formatRelative(t.root.last_reply_at || t.root.created_at)}
                    </span>
                    <button
                      type="button"
                      className="btn btn-sm"
                      onClick={() => onOpenThread(t.channel_id, t.root.id)}
                    >
                      View in channel
                    </button>
                  </div>
                </div>

                <div className="thread-inbox-body">
                  <div className={`message-card ${isAgent ? "from-agent" : ""}`}>
                    <div className={`avatar lg ${isAgent ? "agent" : ""}`}>
                      {isAgent ? <Bot size={15} /> : (rootAuthor?.display_name ?? "?").slice(0, 1).toUpperCase()}
                    </div>
                    <div className="message-content">
                      <div className="message-meta">
                        <span className="message-author">{rootAuthor?.display_name ?? t.root.author_id}</span>
                        {isAgent && (
                          <span className="badge badge-agent">
                            <Bot size={10} /> Agent
                          </span>
                        )}
                        <span className="message-time">{formatTime(t.root.created_at)}</span>
                        {t.root.external_thread && <ExternalThreadBadge ext={t.root.external_thread} />}
                      </div>
                      <MarkdownBody
                        text={t.root.body}
                        customEmojiMap={customEmojiMap}
                        onMentionClick={onMentionClick}
                        onChannelClick={onChannelClick}
                      />
                    </div>
                  </div>

                  {hiddenCount > 0 && (
                    <button
                      type="button"
                      className="thread-more-btn"
                      onClick={() => onOpenThread(t.channel_id, t.root.id)}
                    >
                      View {hiddenCount} earlier {hiddenCount === 1 ? "reply" : "replies"} →
                    </button>
                  )}

                  <div className="thread-inbox-replies">
                    {t.recent_replies.map((r) => {
                      const ra = actorsById[r.author_id];
                      const rAgent = ra?.kind === "agent";
                      return (
                        <div
                          key={r.id}
                          className={`message-card compact ${rAgent ? "from-agent" : ""} ${r.internal ? "is-internal-note" : ""}`}
                        >
                          <div className={`avatar ${rAgent ? "agent" : ""}`}>
                            {rAgent ? <Bot size={13} /> : (ra?.display_name ?? "?").slice(0, 1).toUpperCase()}
                          </div>
                          <div className="message-content">
                            <div className="message-meta">
                              <span className="message-author">{ra?.display_name ?? UNKNOWN_ACTOR_NAME}</span>
                              <span className="message-time">{formatTime(r.created_at)}</span>
                              {r.internal && <InternalNoteBadge />}
                            </div>
                            <MarkdownBody
                              text={r.body}
                              customEmojiMap={customEmojiMap}
                              onMentionClick={onMentionClick}
                              onChannelClick={onChannelClick}
                            />
                          </div>
                        </div>
                      );
                    })}
                  </div>

                  <div className="thread-inbox-composer">
                    {t.root.external_thread && (
                      <>
                        <ExternalThreadBanner
                          ext={t.root.external_thread}
                          internalMode={Boolean(internalByRoot[t.root.id])}
                        />
                        <div className="thread-mode-row" role="tablist" aria-label="Reply destination">
                          <div className="thread-mode-segmented">
                            <button
                              type="button"
                              role="tab"
                              aria-selected={!internalByRoot[t.root.id]}
                              className={`thread-mode-btn ${!internalByRoot[t.root.id] ? "active" : ""}`}
                              onClick={() =>
                                setInternalByRoot((prev) => ({ ...prev, [t.root.id]: false }))
                              }
                            >
                              <MessageSquare size={12} />
                              <span>Reply</span>
                            </button>
                            <button
                              type="button"
                              role="tab"
                              aria-selected={Boolean(internalByRoot[t.root.id])}
                              className={`thread-mode-btn is-internal ${internalByRoot[t.root.id] ? "active" : ""}`}
                              onClick={() => {
                                setInternalByRoot((prev) => ({ ...prev, [t.root.id]: true }));
                                setBroadcastByRoot((prev) => ({ ...prev, [t.root.id]: false }));
                              }}
                            >
                              <Lock size={12} />
                              <span>Internal note</span>
                            </button>
                          </div>
                        </div>
                      </>
                    )}
                    <div className={`composer-box ${t.root.external_thread && internalByRoot[t.root.id] ? "internal-note-mode" : ""}`}>
                      <textarea
                        className="composer-input"
                        rows={1}
                        placeholder={
                          t.root.external_thread
                            ? internalByRoot[t.root.id]
                              ? "Write an internal note… (not sent to visitor)"
                              : "Reply to visitor… (type // for internal note)"
                            : `Reply in thread (${chLabel})...`
                        }
                        value={drafts[t.root.id] ?? ""}
                        onChange={(e) => {
                          const next = e.target.value;
                          if (t.root.external_thread && !internalByRoot[t.root.id] && next.startsWith("// ")) {
                            setInternalByRoot((prev) => ({ ...prev, [t.root.id]: true }));
                            setBroadcastByRoot((prev) => ({ ...prev, [t.root.id]: false }));
                            setDrafts((prev) => ({ ...prev, [t.root.id]: next.slice(3) }));
                          } else {
                            setDrafts((prev) => ({ ...prev, [t.root.id]: next }));
                          }
                        }}
                        onKeyDown={(e) => onReplyKeyDown(e, t)}
                      />
                      <button
                        type="button"
                        className="btn btn-primary btn-sm"
                        disabled={sendingRoot === t.root.id || !(drafts[t.root.id] ?? "").trim()}
                        onClick={() => void submitReply(t)}
                      >
                        <Send size={13} />
                      </button>
                    </div>
                    {!(t.root.external_thread && internalByRoot[t.root.id]) && (
                      <label className="thread-broadcast-toggle">
                        <input
                          type="checkbox"
                          checked={Boolean(broadcastByRoot[t.root.id])}
                          onChange={(e) =>
                            setBroadcastByRoot((prev) => ({ ...prev, [t.root.id]: e.target.checked }))
                          }
                        />
                        <span>Also send to {chLabel}</span>
                      </label>
                    )}
                  </div>
                </div>
              </section>
            );
          })
        )}
      </div>
    </main>
  );
}
