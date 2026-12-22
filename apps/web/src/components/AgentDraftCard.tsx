import { useEffect, useState } from "react";
import {
  AlertTriangle,
  Bot,
  Check,
  FileEdit,
  Loader2,
  Lock,
  MessageSquare,
  Pencil,
  Send,
  Trash2,
  X,
} from "lucide-react";
import type { Actor, AgentDraft, CustomEmoji } from "../lib/types";
import { MarkdownBody } from "./MarkdownBody";

const SENDING_TIMEOUT_SECS = 60;

interface AgentDraftCardProps {
  draft: AgentDraft;
  agent?: Actor;
  canResolve?: boolean;
  showThreadLink?: boolean;
  currentHandle?: string;
  knownHandles?: Set<string>;
  knownChannels?: Set<string>;
  customEmojiMap?: Record<string, CustomEmoji>;
  onSend: (draftId: string, editedBody?: string) => Promise<void>;
  onDiscard: (draftId: string) => Promise<void>;
  onInspectAgent?: (actorId: string) => void;
  onOpenThread?: (threadRootId: string) => void;
  onMentionClick?: (handle: string) => void;
  onChannelClick?: (channelName: string) => void;
}

function formatTime(unixSec: number): string {
  if (!unixSec) return "";
  return new Date(unixSec * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
}

export function AgentDraftCard({
  draft,
  agent,
  canResolve = true,
  showThreadLink = false,
  currentHandle,
  knownHandles,
  knownChannels,
  customEmojiMap,
  onSend,
  onDiscard,
  onInspectAgent,
  onOpenThread,
  onMentionClick,
  onChannelClick,
}: AgentDraftCardProps) {
  const [editing, setEditing] = useState(false);
  const [editedBody, setEditedBody] = useState(draft.body);
  const [busy, setBusy] = useState<"send" | "discard" | null>(null);
  const [error, setError] = useState("");
  const [nowSec, setNowSec] = useState(() => Math.floor(Date.now() / 1000));

  const isPending = draft.state === "pending";
  const isSending = draft.state === "sending";
  const isFailed = draft.state === "failed";
  const isInternal = Boolean(draft.internal);
  const sendingTimedOut =
    Boolean(draft.sending_timed_out) ||
    (isSending && Boolean(draft.resolved_at) && nowSec - (draft.resolved_at ?? 0) >= SENDING_TIMEOUT_SECS);

  useEffect(() => {
    setEditedBody(draft.body);
  }, [draft.id, draft.body]);

  useEffect(() => {
    if (!isPending) {
      setEditing(false);
    }
  }, [isPending]);

  useEffect(() => {
    if (!isSending) return;
    setNowSec(Math.floor(Date.now() / 1000));
    const timer = window.setInterval(() => {
      setNowSec(Math.floor(Date.now() / 1000));
    }, 5000);
    return () => window.clearInterval(timer);
  }, [isSending, draft.resolved_at]);

  async function handleSend(bodyOverride?: string) {
    setError("");
    setBusy("send");
    try {
      await onSend(draft.id, bodyOverride);
      setEditing(false);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to send draft");
    } finally {
      setBusy(null);
    }
  }

  async function handleDiscard() {
    setError("");
    setBusy("discard");
    try {
      await onDiscard(draft.id);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to discard draft");
    } finally {
      setBusy(null);
    }
  }

  const displayName = agent?.display_name ?? draft.agent_actor_id;
  const cardClass = [
    "draft-card",
    isFailed ? "draft-card-failed" : isSending ? "draft-card-sending" : "",
    isInternal ? "draft-card-internal" : "",
  ]
    .filter(Boolean)
    .join(" ");

  return (
    <div className={cardClass} data-draft-id={draft.id} data-draft-state={draft.state}>
      <div className="draft-card-avatar">
        <button
          type="button"
          className="avatar agent avatar-clickable"
          title={`View ${displayName} profile`}
          onClick={() => onInspectAgent?.(draft.agent_actor_id)}
        >
          <Bot size={15} />
        </button>
      </div>
      <div className="draft-card-body">
        <div className="draft-card-head">
          <button
            type="button"
            className="message-author author-link"
            onClick={() => onInspectAgent?.(draft.agent_actor_id)}
          >
            {displayName}
          </button>
          <span className="badge badge-agent">
            <Bot size={10} /> AI
          </span>
          {isInternal && (
            <span className="draft-pill draft-pill-internal">
              <Lock size={10} /> Internal note
            </span>
          )}
          {isSending ? (
            <span className="draft-pill draft-pill-sending">
              <Loader2 size={10} className="draft-spin" /> Sending…
            </span>
          ) : isFailed ? (
            <span className="draft-pill draft-pill-failed">
              <AlertTriangle size={10} /> Delivery failed
            </span>
          ) : (
            <span className="draft-pill">
              <FileEdit size={10} /> {isInternal ? "Pending approval · not sent to visitor" : "Draft · Pending approval"}
            </span>
          )}
          {showThreadLink && draft.thread_root_id && onOpenThread && (
            <button
              type="button"
              className="draft-thread-pill"
              onClick={() => onOpenThread(draft.thread_root_id!)}
            >
              <MessageSquare size={10} /> In thread
            </button>
          )}
          <span className="message-time">{formatTime(draft.created_at)}</span>
        </div>

        {error && <div className="error-banner" style={{ marginTop: 8, marginBottom: 6 }}>{error}</div>}

        {isSending && sendingTimedOut && (
          <div className="draft-warning-banner" role="status">
            <AlertTriangle size={13} />
            <span>Still waiting for delivery confirmation — do not retry blindly.</span>
          </div>
        )}

        {isFailed && (
          <div className="error-banner" style={{ marginTop: 6, marginBottom: 8 }}>
            {draft.delivery_error || "External delivery failed."}
          </div>
        )}

        {isPending && editing ? (
          <div className="draft-edit-box">
            <textarea
              className="textarea"
              rows={4}
              autoFocus
              value={editedBody}
              onChange={(e) => setEditedBody(e.target.value)}
              onKeyDown={(e) => {
                if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
                  e.preventDefault();
                  const trimmed = editedBody.trim();
                  if (trimmed && busy === null) void handleSend(trimmed);
                } else if (e.key === "Escape") {
                  setEditing(false);
                  setEditedBody(draft.body);
                  setError("");
                }
              }}
            />
            <div className="draft-card-actions">
              <button
                type="button"
                className="btn btn-primary btn-sm"
                disabled={busy !== null || !editedBody.trim()}
                onClick={() => void handleSend(editedBody.trim())}
              >
                <Check size={13} />
                <span>{busy === "send" ? "Sending..." : "Save & Send"}</span>
              </button>
              <button
                type="button"
                className="btn btn-sm"
                disabled={busy !== null}
                onClick={() => {
                  setEditing(false);
                  setEditedBody(draft.body);
                  setError("");
                }}
              >
                <X size={13} />
                <span>Cancel</span>
              </button>
            </div>
          </div>
        ) : (
          <>
            <div className="draft-preview">
              <MarkdownBody
                text={draft.body}
                currentHandle={currentHandle}
                knownHandles={knownHandles}
                knownChannels={knownChannels}
                customEmojiMap={customEmojiMap}
                onMentionClick={onMentionClick}
                onChannelClick={onChannelClick}
              />
            </div>

            {canResolve && isSending && (
              <div className="draft-card-actions">
                <button type="button" className="btn btn-green btn-sm" disabled>
                  <Loader2 size={12} className="draft-spin" />
                  <span>Sending…</span>
                </button>
                <button type="button" className="btn btn-sm" disabled>
                  <Pencil size={12} />
                  <span>Edit</span>
                </button>
              </div>
            )}

            {canResolve && isFailed && (
              <div className="draft-card-actions">
                <button
                  type="button"
                  className="btn btn-danger btn-sm"
                  disabled={busy !== null}
                  onClick={() => void handleDiscard()}
                >
                  <Trash2 size={12} />
                  <span>{busy === "discard" ? "Dismissing..." : "Dismiss"}</span>
                </button>
              </div>
            )}

            {canResolve && isPending && (
              <div className="draft-card-actions">
                <button
                  type="button"
                  className="btn btn-green btn-sm"
                  disabled={busy !== null}
                  onClick={() => void handleSend()}
                >
                  <Send size={12} />
                  <span>{busy === "send" ? "Sending..." : "Send"}</span>
                </button>
                <button
                  type="button"
                  className="btn btn-sm"
                  disabled={busy !== null}
                  onClick={() => {
                    setEditedBody(draft.body);
                    setEditing(true);
                    setError("");
                  }}
                >
                  <Pencil size={12} />
                  <span>Edit</span>
                </button>
                <button
                  type="button"
                  className="btn btn-danger btn-sm"
                  disabled={busy !== null}
                  onClick={() => void handleDiscard()}
                >
                  <Trash2 size={12} />
                  <span>{busy === "discard" ? "Discarding..." : "Discard"}</span>
                </button>
              </div>
            )}
          </>
        )}
      </div>
    </div>
  );
}
