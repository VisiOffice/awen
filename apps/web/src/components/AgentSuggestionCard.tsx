import { useRef, useState } from "react";
import { Bot, Check, MessageSquare, Sparkles, X } from "lucide-react";
import { AwenApiError } from "../lib/api";
import type { Actor, AgentSuggestion, CustomEmoji } from "../lib/types";
import { MarkdownBody } from "./MarkdownBody";

export interface AcceptedSuggestionNotice {
  id: string;
  channel_id: string;
  thread_root_id?: string;
  agent_actor_id: string;
  summary: string;
  accepted_at: number;
}

interface AgentSuggestionCardProps {
  suggestion: AgentSuggestion;
  agent?: Actor;
  canResolve?: boolean;
  showThreadLink?: boolean;
  currentHandle?: string;
  knownHandles?: Set<string>;
  knownChannels?: Set<string>;
  customEmojiMap?: Record<string, CustomEmoji>;
  onAccept: (suggestion: AgentSuggestion) => Promise<void>;
  onDismiss: (suggestion: AgentSuggestion) => Promise<void>;
  onStale?: (suggestionId: string, channelId: string) => void;
  onInspectAgent?: (actorId: string) => void;
  onOpenThread?: (threadRootId: string) => void;
  onMentionClick?: (handle: string) => void;
  onChannelClick?: (channelName: string) => void;
}

function formatTime(unixSec: number): string {
  if (!unixSec) return "";
  return new Date(unixSec * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
}

function formatSuggestionError(err: unknown, fallback: string): { message: string; isStale: boolean } {
  if (err instanceof AwenApiError) {
    const lower = err.message.toLowerCase();
    if (err.status === 409) {
      if (lower.includes("expired")) {
        return { message: "This suggestion has expired.", isStale: true };
      }
      if (lower.includes("already resolved")) {
        return { message: "This suggestion was already handled.", isStale: true };
      }
      if (lower.includes("paused")) {
        return { message: "This agent is currently paused. Resume it before running this suggestion.", isStale: false };
      }
      return { message: err.message, isStale: false };
    }
    if (err.status === 403) {
      return {
        message: lower.includes("no longer a member")
          ? "This agent is no longer a member of this channel."
          : "You don't have permission to resolve this suggestion.",
        isStale: false,
      };
    }
    if (err.status === 404) {
      return { message: "This suggestion is no longer available.", isStale: true };
    }
  }
  return {
    message: err instanceof Error ? err.message : fallback,
    isStale: false,
  };
}

export function AgentSuggestionCard({
  suggestion,
  agent,
  canResolve = true,
  showThreadLink = false,
  currentHandle,
  knownHandles,
  knownChannels,
  customEmojiMap,
  onAccept,
  onDismiss,
  onStale,
  onInspectAgent,
  onOpenThread,
  onMentionClick,
  onChannelClick,
}: AgentSuggestionCardProps) {
  const [busy, setBusy] = useState<"accept" | "dismiss" | null>(null);
  const [error, setError] = useState("");
  const busyRef = useRef(false);

  async function handleAccept() {
    if (busy !== null || busyRef.current) return;
    busyRef.current = true;
    setError("");
    setBusy("accept");
    try {
      await onAccept(suggestion);
    } catch (err) {
      const formatted = formatSuggestionError(err, "Failed to accept suggestion");
      if (formatted.isStale && onStale) {
        onStale(suggestion.id, suggestion.channel_id);
      } else {
        setError(formatted.message);
      }
    } finally {
      busyRef.current = false;
      setBusy(null);
    }
  }

  async function handleDismiss() {
    if (busy !== null || busyRef.current) return;
    busyRef.current = true;
    setError("");
    setBusy("dismiss");
    try {
      await onDismiss(suggestion);
    } catch (err) {
      const formatted = formatSuggestionError(err, "Failed to dismiss suggestion");
      if (formatted.isStale && onStale) {
        onStale(suggestion.id, suggestion.channel_id);
      } else {
        setError(formatted.message);
      }
    } finally {
      busyRef.current = false;
      setBusy(null);
    }
  }

  const displayName = agent?.display_name ?? suggestion.agent_actor_id;

  return (
    <div className="suggestion-card" data-suggestion-id={suggestion.id}>
      <div className="draft-card-avatar">
        <button
          type="button"
          className="avatar agent avatar-clickable"
          title={`View ${displayName} profile`}
          onClick={() => onInspectAgent?.(suggestion.agent_actor_id)}
        >
          <Bot size={15} />
        </button>
      </div>
      <div className="draft-card-body">
        <div className="draft-card-head">
          <button
            type="button"
            className="message-author author-link"
            onClick={() => onInspectAgent?.(suggestion.agent_actor_id)}
          >
            {displayName}
          </button>
          <span className="badge badge-agent">
            <Bot size={10} /> AI
          </span>
          <span className="suggestion-pill">
            <Sparkles size={10} /> Suggestion
          </span>
          {showThreadLink && suggestion.thread_root_id && onOpenThread && (
            <button
              type="button"
              className="draft-thread-pill"
              onClick={() => onOpenThread(suggestion.thread_root_id!)}
            >
              <MessageSquare size={10} /> In thread
            </button>
          )}
          <span className="message-time">{formatTime(suggestion.created_at)}</span>
        </div>

        {error && (
          <div className="error-banner" style={{ marginTop: 6, marginBottom: 8 }}>
            {error}
          </div>
        )}

        <div className="suggestion-summary">{suggestion.summary}</div>

        {suggestion.proposed_action && (
          <div className="suggestion-action-box">
            <div className="suggestion-action-label">Proposed action</div>
            <MarkdownBody
              text={suggestion.proposed_action}
              currentHandle={currentHandle}
              knownHandles={knownHandles}
              knownChannels={knownChannels}
              customEmojiMap={customEmojiMap}
              onMentionClick={onMentionClick}
              onChannelClick={onChannelClick}
            />
          </div>
        )}

        {canResolve && (
          <div className="draft-card-actions">
            <button
              type="button"
              className="btn btn-green btn-sm"
              disabled={busy !== null}
              onClick={() => void handleAccept()}
            >
              <Check size={12} />
              <span>{busy === "accept" ? "Starting..." : "Do it"}</span>
            </button>
            <button
              type="button"
              className="btn btn-sm"
              disabled={busy !== null}
              onClick={() => void handleDismiss()}
            >
              <X size={12} />
              <span>{busy === "dismiss" ? "Dismissing..." : "Not now"}</span>
            </button>
          </div>
        )}
      </div>
    </div>
  );
}

interface AcceptedSuggestionBannerProps {
  notice: AcceptedSuggestionNotice;
  agent?: Actor;
  onDismissNotice: (id: string, channelId: string) => void;
  onInspectAgent?: (actorId: string) => void;
}

export function AcceptedSuggestionBanner({
  notice,
  agent,
  onDismissNotice,
  onInspectAgent,
}: AcceptedSuggestionBannerProps) {
  const displayName = agent?.display_name ?? notice.agent_actor_id;
  return (
    <div className="suggestion-accepted-line" role="status">
      <Sparkles size={12} className="suggestion-accepted-icon" />
      <span className="suggestion-accepted-text">
        <button
          type="button"
          className="suggestion-accepted-agent"
          onClick={() => onInspectAgent?.(notice.agent_actor_id)}
        >
          {displayName}
        </button>{" "}
        will work on: {notice.summary}
      </span>
      <button
        type="button"
        className="icon-btn"
        style={{ width: 20, height: 20 }}
        title="Dismiss notice"
        aria-label="Dismiss notice"
        onClick={() => onDismissNotice(notice.id, notice.channel_id)}
      >
        <X size={11} />
      </button>
    </div>
  );
}
