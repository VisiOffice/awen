import { useMemo, useState } from "react";
import { AtSign, Bell, Bot, Hash, Lock, Menu, MessageCircle, PanelLeft, RefreshCw, Smile } from "lucide-react";
import type { ActivityItem, Actor, CustomEmoji } from "../lib/types";
import { UNKNOWN_ACTOR_NAME } from "../lib/types";
import { MarkdownBody, renderEmojiGlyph } from "./MarkdownBody";

type ActivityFilter = "all" | "mention" | "reaction";

interface ActivityViewProps {
  items: ActivityItem[];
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
  onJumpToItem: (item: ActivityItem) => void;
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

export function ActivityView({
  items,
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
  onJumpToItem,
  onMentionClick,
  onChannelClick,
}: ActivityViewProps) {
  const [filter, setFilter] = useState<ActivityFilter>("all");

  const counts = useMemo(() => {
    let mentions = 0;
    let reactions = 0;
    for (const item of items) {
      if (item.kind === "mention") mentions += 1;
      else if (item.kind === "reaction") reactions += 1;
    }
    return { all: items.length, mention: mentions, reaction: reactions };
  }, [items]);

  const filtered = useMemo(
    () => (filter === "all" ? items : items.filter((item) => item.kind === filter)),
    [items, filter],
  );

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
          <Bell size={16} />
          <span className="channel-name">Activity</span>
          <span className="channel-topic">— Mentions and reactions across your channels</span>
        </div>
        <div className="header-actions">
          <button type="button" className="btn btn-sm" title="Refresh" onClick={onRefresh} disabled={loading}>
            <RefreshCw size={13} /> <span className="header-btn-label">Refresh</span>
          </button>
        </div>
      </header>

      <div className="activity-filter-bar" role="tablist" aria-label="Filter activity">
        <button
          type="button"
          role="tab"
          aria-selected={filter === "all"}
          className={`activity-filter-tab ${filter === "all" ? "active" : ""}`}
          onClick={() => setFilter("all")}
        >
          <span>All</span>
          <span className="activity-filter-count">{counts.all}</span>
        </button>
        <button
          type="button"
          role="tab"
          aria-selected={filter === "mention"}
          className={`activity-filter-tab ${filter === "mention" ? "active" : ""}`}
          onClick={() => setFilter("mention")}
        >
          <AtSign size={12} />
          <span>Mentions</span>
          <span className="activity-filter-count">{counts.mention}</span>
        </button>
        <button
          type="button"
          role="tab"
          aria-selected={filter === "reaction"}
          className={`activity-filter-tab ${filter === "reaction" ? "active" : ""}`}
          onClick={() => setFilter("reaction")}
        >
          <Smile size={12} />
          <span>Reactions</span>
          <span className="activity-filter-count">{counts.reaction}</span>
        </button>
      </div>

      <div className="messages-scroll activity-inbox">
        {loading && items.length === 0 ? (
          <div className="empty-state">
            <p>Loading your activity...</p>
          </div>
        ) : filtered.length === 0 ? (
          <div className="empty-state">
            <h3>
              {filter === "mention"
                ? "No mentions yet"
                : filter === "reaction"
                  ? "No reactions yet"
                  : "You're all caught up"}
            </h3>
            <p>
              {filter === "mention"
                ? "When someone mentions your @handle, @here, or @channel, it will show up here."
                : filter === "reaction"
                  ? "When teammates or agents react to your messages, you'll see them here."
                  : "Mentions of your handle and reactions to your messages will appear here."}
            </p>
          </div>
        ) : (
          filtered.map((item) => {
            const triggerActor = actorsById[item.actor_id];
            const msgAuthor = actorsById[item.message.author_id];
            const isTriggerAgent = triggerActor?.kind === "agent";
            const isAuthorAgent = msgAuthor?.kind === "agent";
            const isDm = item.channel_kind === "dm" || item.channel_kind === "group_dm";
            const chLabel = isDm ? item.channel_name : `#${item.channel_name}`;

            return (
              <section
                key={item.id}
                className={`activity-card ${item.kind}`}
                role="button"
                tabIndex={0}
                onClick={() => onJumpToItem(item)}
                onKeyDown={(e) => {
                  if (e.key === "Enter" || e.key === " ") {
                    e.preventDefault();
                    onJumpToItem(item);
                  }
                }}
              >
                <div className="activity-card-head">
                  <div className="activity-summary">
                    {item.kind === "mention" ? (
                      <span className="activity-kind-badge mention">
                        <AtSign size={11} />
                        Mention
                      </span>
                    ) : (
                      <span className="activity-kind-badge reaction">
                        <span className="activity-emoji-badge">
                          {renderEmojiGlyph(item.emoji || "👍", customEmojiMap)}
                        </span>
                        Reaction
                      </span>
                    )}
                    <span className="activity-summary-text">
                      <strong>{triggerActor?.display_name ?? UNKNOWN_ACTOR_NAME}</strong>
                      {isTriggerAgent && (
                        <span className="badge badge-agent" style={{ marginLeft: 5 }}>
                          <Bot size={10} /> Agent
                        </span>
                      )}{" "}
                      {item.kind === "mention"
                        ? item.message.thread_root_id
                          ? "mentioned you in a thread in"
                          : "mentioned you in"
                        : `reacted ${item.emoji ?? ""} to your message in`}
                    </span>
                    <span className="activity-channel-badge">
                      {isDm ? (
                        <MessageCircle size={12} />
                      ) : item.channel_kind === "private" ? (
                        <Lock size={12} />
                      ) : (
                        <Hash size={12} />
                      )}
                      <span>{item.channel_name}</span>
                    </span>
                  </div>
                  <span className="activity-time" title={formatTime(item.created_at)}>
                    {formatRelative(item.created_at)}
                  </span>
                </div>

                <div className="activity-card-body">
                  <div className={`message-card compact ${isAuthorAgent ? "from-agent" : ""}`}>
                    <div className={`avatar ${isAuthorAgent ? "agent" : ""}`}>
                      {isAuthorAgent ? (
                        <Bot size={13} />
                      ) : (
                        (msgAuthor?.display_name ?? "?").slice(0, 1).toUpperCase()
                      )}
                    </div>
                    <div className="message-content">
                      <div className="message-meta">
                        <span className="message-author">{msgAuthor?.display_name ?? item.message.author_id}</span>
                        <span className="message-time">{formatTime(item.message.created_at)}</span>
                        {item.message.thread_root_id && (
                          <span className="broadcast-pill">in thread · {chLabel}</span>
                        )}
                      </div>
                      {item.message.body ? (
                        <div onClick={(e) => e.stopPropagation()}>
                          <MarkdownBody
                            text={item.message.body}
                            currentHandle={currentHandle}
                            knownHandles={knownHandles}
                            knownChannels={knownChannels}
                            customEmojiMap={customEmojiMap}
                            onMentionClick={onMentionClick}
                            onChannelClick={onChannelClick}
                          />
                        </div>
                      ) : (
                        <span style={{ fontSize: 12.5, color: "var(--text-muted)" }}>Sent an attachment</span>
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
