import { Bookmark, Bot, ExternalLink, FileText, Hash, Lock, Menu, MessageCircle, PanelLeft, RefreshCw, Trash2 } from "lucide-react";
import type { Actor, BookmarkItem, CustomEmoji } from "../lib/types";
import { MarkdownBody } from "./MarkdownBody";

interface LaterViewProps {
  bookmarks: BookmarkItem[];
  loading: boolean;
  actorsById: Record<string, Actor>;
  currentHandle?: string;
  knownHandles?: Set<string>;
  knownChannels?: Set<string>;
  customEmojiMap?: Record<string, CustomEmoji>;
  sidebarCollapsed: boolean;
  onShowSidebar: () => void;
  onOpenMobileMenu: () => void;
  onRefresh: () => void;
  onJumpToBookmark: (item: BookmarkItem) => void;
  onRemoveBookmark: (messageId: string) => void;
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

export function LaterView({
  bookmarks,
  loading,
  actorsById,
  currentHandle,
  knownHandles,
  knownChannels,
  customEmojiMap,
  sidebarCollapsed,
  onShowSidebar,
  onOpenMobileMenu,
  onRefresh,
  onJumpToBookmark,
  onRemoveBookmark,
  onMentionClick,
  onChannelClick,
}: LaterViewProps) {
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
          <Bookmark size={16} />
          <span className="channel-name">Later</span>
          <span className="channel-topic">— Messages you bookmarked to follow up on</span>
        </div>
        <div className="header-actions">
          <button type="button" className="btn btn-sm" title="Refresh" onClick={onRefresh} disabled={loading}>
            <RefreshCw size={13} /> <span className="header-btn-label">Refresh</span>
          </button>
        </div>
      </header>

      <div className="messages-scroll later-inbox">
        {loading && bookmarks.length === 0 ? (
          <div className="empty-state">
            <p>Loading your saved items...</p>
          </div>
        ) : bookmarks.length === 0 ? (
          <div className="empty-state">
            <h3>Nothing saved for later</h3>
            <p>
              Hover any message in a channel and click the <strong>Save for later</strong> bookmark icon to keep it
              handy here.
            </p>
          </div>
        ) : (
          bookmarks.map((bm) => {
            const author = actorsById[bm.message.author_id];
            const isAgent = author?.kind === "agent";
            const isDm = bm.channel_kind === "dm" || bm.channel_kind === "group_dm";

            return (
              <section key={bm.message_id} className="later-card">
                <div className="later-card-head">
                  <button
                    type="button"
                    className="thread-inbox-channel"
                    onClick={() => onJumpToBookmark(bm)}
                  >
                    {isDm ? (
                      <MessageCircle size={13} />
                    ) : bm.channel_kind === "private" ? (
                      <Lock size={13} />
                    ) : (
                      <Hash size={13} />
                    )}
                    <span>{bm.channel_name}</span>
                  </button>
                  <div className="later-card-actions">
                    <span className="thread-inbox-meta">Saved {formatRelative(bm.created_at)}</span>
                    <button
                      type="button"
                      className="btn btn-sm"
                      onClick={() => onJumpToBookmark(bm)}
                    >
                      <ExternalLink size={12} />
                      {bm.message.thread_root_id ? "Jump to thread" : "Jump to channel"}
                    </button>
                    <button
                      type="button"
                      className="btn btn-sm btn-danger-ghost"
                      title="Remove from Later"
                      onClick={() => onRemoveBookmark(bm.message_id)}
                    >
                      <Trash2 size={12} /> Remove
                    </button>
                  </div>
                </div>

                <div className="later-card-body">
                  <div className={`message-card ${isAgent ? "from-agent" : ""}`}>
                    <div className={`avatar lg ${isAgent ? "agent" : ""}`}>
                      {isAgent ? <Bot size={15} /> : (author?.display_name ?? "?").slice(0, 1).toUpperCase()}
                    </div>
                    <div className="message-content">
                      <div className="message-meta">
                        <span className="message-author">{author?.display_name ?? bm.message.author_id}</span>
                        {isAgent && (
                          <span className="badge badge-agent">
                            <Bot size={10} /> Agent
                          </span>
                        )}
                        <span className="message-time">{formatTime(bm.message.created_at)}</span>
                        {bm.message.thread_root_id && <span className="broadcast-pill">thread reply</span>}
                      </div>
                      {bm.message.body && (
                        <MarkdownBody
                          text={bm.message.body}
                          currentHandle={currentHandle}
                          knownHandles={knownHandles}
                          knownChannels={knownChannels}
                          customEmojiMap={customEmojiMap}
                          onMentionClick={onMentionClick}
                          onChannelClick={onChannelClick}
                        />
                      )}
                      {bm.message.attachments && bm.message.attachments.length > 0 && (
                        <div className="attachments-grid">
                          {bm.message.attachments.map((att) => (
                            <a
                              key={att.id}
                              href={att.download_url || "#"}
                              target="_blank"
                              rel="noreferrer"
                              className="attachment-file-card"
                            >
                              <FileText size={14} color="#7c6cff" />
                              <span>{att.filename}</span>
                            </a>
                          ))}
                        </div>
                      )}
                    </div>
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
