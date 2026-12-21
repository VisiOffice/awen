import {
  useEffect,
  useRef,
  useState,
  type ClipboardEvent,
  type DragEvent,
  type KeyboardEvent,
} from "react";
import {
  Bot,
  CheckCircle2,
  FileText,
  Lock,
  MessageSquare,
  Paperclip,
  Send,
  Smile,
  X,
} from "lucide-react";
import type { AwenApi } from "../lib/api";
import { formatSingleAgentStatus } from "../lib/agents";
import type {
  Actor,
  AgentDraft,
  AgentStatus,
  AgentSuggestion,
  Attachment,
  Channel,
  CustomEmoji,
  Message,
  Reaction,
} from "../lib/types";
import { UNKNOWN_ACTOR_NAME } from "../lib/types";
import { ActorAvatar } from "./Avatar";
import { AgentDraftCard } from "./AgentDraftCard";
import {
  AcceptedSuggestionBanner,
  AgentSuggestionCard,
  type AcceptedSuggestionNotice,
} from "./AgentSuggestionCard";
import { EmojiPicker } from "./EmojiPicker";
import {
  ExternalThreadBadge,
  ExternalThreadBanner,
  InternalNoteBadge,
  resolveInternalNoteSend,
} from "./ExternalThreadBadge";
import {
  FormattingToolbar,
  loadFmtBarVisible,
  prependQuoteReply,
  saveFmtBarVisible,
} from "./FormattingToolbar";
import { MarkdownBody, renderEmojiGlyph } from "./MarkdownBody";
import { MessageActionPill } from "./MessageActionPill";
import { MessageTimestamp, isSameLocalDay } from "./MessageTimestamp";
import { UnfurlCards } from "./UnfurlCards";

interface ThreadPanelProps {
  api: AwenApi;
  root: Message;
  channel?: Channel;
  replies: Message[];
  actorsById: Record<string, Actor>;
  reactionsByMsg: Record<string, Reaction[]>;
  pendingDrafts?: AgentDraft[];
  pendingSuggestions?: AgentSuggestion[];
  acceptedSuggestions?: AcceptedSuggestionNotice[];
  agentStatuses?: AgentStatus[];
  typingNames?: string[];
  onTyping?: () => void;
  meId?: string;
  meKind?: Actor["kind"];
  currentHandle?: string;
  knownHandles?: Set<string>;
  knownChannels?: Set<string>;
  canModerate?: boolean;
  onSendDraft?: (draftId: string, editedBody?: string) => Promise<void>;
  onDiscardDraft?: (draftId: string) => Promise<void>;
  onAcceptSuggestion?: (suggestion: AgentSuggestion) => Promise<void>;
  onDismissSuggestion?: (suggestion: AgentSuggestion) => Promise<void>;
  onStaleSuggestion?: (suggestionId: string, channelId: string) => void;
  onDismissAcceptedSuggestion?: (suggestionId: string, channelId: string) => void;
  onInspectAgent?: (actorId: string) => void;
  draft: string;
  onDraftChange: (rootId: string, text: string) => void;
  onClearDraft: (rootId: string) => void;
  pendingAttachments: Attachment[];
  onPendingAttachmentsChange: (rootId: string, updater: (prev: Attachment[]) => Attachment[]) => void;
  customEmoji?: CustomEmoji[];
  customEmojiMap?: Record<string, CustomEmoji>;
  onOpenManageCustomEmoji?: () => void;
  onMentionClick?: (handle: string) => void;
  onChannelClick?: (channelName: string) => void;
  onToggleReaction: (msgId: string, emoji: string) => Promise<void>;
  onEditMessage: (msgId: string, body: string) => Promise<void>;
  onDeleteMessage: (msgId: string) => Promise<void>;
  onDismissUnfurls?: (msgId: string, channelId: string) => Promise<void>;
  onOpenImage?: (attachment: Attachment) => void;
  highlightedMsgId?: string | null;
  onCopyLink?: (msg: Message, threadRootId?: string) => void;
  onForwardMessage?: (msg: Message) => void;
  onSendReply: (
    body: string,
    opts: { also_send_to_channel: boolean; internal: boolean; attachment_ids: string[] },
  ) => Promise<void>;
  showFmtBar?: boolean;
  onToggleFmtBar?: () => void;
  onClose: () => void;
}

function formatBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

export function ThreadPanel({
  api,
  root,
  channel,
  replies,
  actorsById,
  reactionsByMsg,
  pendingDrafts = [],
  pendingSuggestions = [],
  acceptedSuggestions = [],
  agentStatuses = [],
  typingNames = [],
  onTyping,
  meId,
  meKind,
  currentHandle,
  knownHandles,
  knownChannels,
  canModerate = false,
  onSendDraft,
  onDiscardDraft,
  onAcceptSuggestion,
  onDismissSuggestion,
  onStaleSuggestion,
  onDismissAcceptedSuggestion,
  onInspectAgent,
  draft,
  onDraftChange,
  onClearDraft,
  pendingAttachments,
  onPendingAttachmentsChange,
  customEmoji,
  customEmojiMap,
  onOpenManageCustomEmoji,
  onMentionClick,
  onChannelClick,
  onToggleReaction,
  onEditMessage,
  onDeleteMessage,
  onDismissUnfurls,
  onOpenImage,
  highlightedMsgId,
  onCopyLink,
  onForwardMessage,
  onSendReply,
  showFmtBar,
  onToggleFmtBar,
  onClose,
}: ThreadPanelProps) {
  const [localFmtBar, setLocalFmtBar] = useState<boolean>(() => loadFmtBarVisible());
  const fmtBarOpen = showFmtBar ?? localFmtBar;
  const [alsoSend, setAlsoSend] = useState(false);
  const [internalMode, setInternalMode] = useState(false);
  const [sending, setSending] = useState(false);
  const externalThread = root.external_thread ?? null;
  const isExternalThread = Boolean(externalThread);
  const [uploading, setUploading] = useState(false);
  const [uploadError, setUploadError] = useState("");
  const [editingMsgId, setEditingMsgId] = useState<string | null>(null);
  const [editingDraft, setEditingDraft] = useState("");
  const [emojiTarget, setEmojiTarget] = useState<{ kind: "composer" } | { kind: "message"; messageId: string } | null>(
    null,
  );
  const [openMoreMsgId, setOpenMoreMsgId] = useState<string | null>(null);
  const inputRef = useRef<HTMLTextAreaElement | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const endRef = useRef<HTMLDivElement | null>(null);

  useEffect(() => {
    if (
      highlightedMsgId &&
      (highlightedMsgId === root.id || replies.some((r) => r.id === highlightedMsgId))
    ) {
      return;
    }
    endRef.current?.scrollIntoView({ behavior: "smooth" });
  }, [replies.length, root.id, highlightedMsgId, replies]);

  useEffect(() => {
    setAlsoSend(false);
    setInternalMode(false);
    setOpenMoreMsgId(null);
    setUploadError("");
    setEditingMsgId(null);
    setEmojiTarget(null);
    inputRef.current?.focus();
  }, [root.id]);

  useEffect(() => {
    const el = inputRef.current;
    if (!el) return;
    el.style.height = "auto";
    el.style.height = `${Math.min(el.scrollHeight, 140)}px`;
  }, [draft, root.id]);

  async function handleFiles(files: FileList | File[]) {
    const list = Array.from(files);
    if (list.length === 0) return;
    const targetRootId = root.id;
    const targetChannelId = root.channel_id;
    setUploading(true);
    setUploadError("");
    try {
      for (const file of list) {
        const res = await api.uploadFile(targetChannelId, file);
        onPendingAttachmentsChange(targetRootId, (prev) => [
          ...prev,
          { ...res.attachment, download_url: res.download_url },
        ]);
      }
    } catch (err) {
      setUploadError(err instanceof Error ? err.message : "Upload failed");
    } finally {
      setUploading(false);
    }
  }

  function handleDrop(e: DragEvent) {
    e.preventDefault();
    if (e.dataTransfer.files?.length) void handleFiles(e.dataTransfer.files);
  }

  function handlePaste(e: ClipboardEvent) {
    const items = e.clipboardData?.items;
    if (!items) return;
    const files: File[] = [];
    for (let i = 0; i < items.length; i++) {
      if (items[i].kind === "file") {
        const f = items[i].getAsFile();
        if (f) files.push(f);
      }
    }
    if (files.length > 0) {
      e.preventDefault();
      void handleFiles(files);
    }
  }

  function wrapSelection(prefix: string, suffix = prefix) {
    const el = inputRef.current;
    if (!el) return;
    const start = el.selectionStart ?? draft.length;
    const end = el.selectionEnd ?? draft.length;
    const sel = draft.slice(start, end);
    const next = `${draft.slice(0, start)}${prefix}${sel}${suffix}${draft.slice(end)}`;
    onDraftChange(root.id, next);
    window.requestAnimationFrame(() => {
      el.focus();
      el.setSelectionRange(start + prefix.length, start + prefix.length + sel.length);
    });
  }

  function handleToggleFmtBar() {
    if (onToggleFmtBar) {
      onToggleFmtBar();
      return;
    }
    setLocalFmtBar((prev) => {
      const next = !prev;
      saveFmtBarVisible(next);
      return next;
    });
  }

  function quoteReply(msg: Message) {
    const fallback = msg.attachments?.[0]?.filename ? `[${msg.attachments[0].filename}]` : "";
    const next = prependQuoteReply(draft, msg.body, fallback);
    onDraftChange(root.id, next);
    window.requestAnimationFrame(() => {
      const el = inputRef.current;
      if (!el) return;
      el.focus();
      el.setSelectionRange(next.length, next.length);
    });
  }

  function insertEmoji(emoji: string) {
    const el = inputRef.current;
    const start = el?.selectionStart ?? draft.length;
    const end = el?.selectionEnd ?? draft.length;
    onDraftChange(root.id, `${draft.slice(0, start)}${emoji}${draft.slice(end)}`);
    window.requestAnimationFrame(() => {
      if (el) {
        el.focus();
        el.setSelectionRange(start + emoji.length, start + emoji.length);
      }
    });
  }

  function handleDraftChange(next: string) {
    if (isExternalThread && !internalMode && next.startsWith("// ")) {
      setInternalMode(true);
      setAlsoSend(false);
      // Keep the "// " in the draft (it is stripped at send time) so a draft restored after
      // switching threads is still sent as a note, never to the customer.
      onDraftChange(root.id, next);
      return;
    }
    onDraftChange(root.id, next);
    // Internal notes are never announced as typing.
    if (!internalMode && next.trim().length > 0) onTyping?.();
  }

  async function send() {
    const trimmed = draft.trim();
    const resolved = resolveInternalNoteSend(trimmed, isExternalThread, internalMode);
    if ((!resolved.body && pendingAttachments.length === 0) || sending || uploading) return;
    const targetRootId = root.id;
    setSending(true);
    try {
      await onSendReply(resolved.body, {
        also_send_to_channel: resolved.internal ? false : alsoSend,
        internal: resolved.internal,
        attachment_ids: pendingAttachments.map((a) => a.id),
      });
      onClearDraft(targetRootId);
      setAlsoSend(false);
      onPendingAttachmentsChange(targetRootId, () => []);
      setUploadError("");
    } finally {
      setSending(false);
    }
  }

  async function saveEdit(msgId: string) {
    const trimmed = editingDraft.trim();
    if (!trimmed) return;
    await onEditMessage(msgId, trimmed);
    setEditingMsgId(null);
    setEditingDraft("");
  }

  function onKeyDown(e: KeyboardEvent<HTMLTextAreaElement>) {
    const mod = e.metaKey || e.ctrlKey;
    if (mod && !e.altKey) {
      const k = e.key.toLowerCase();
      if (!e.shiftKey && k === "b") {
        e.preventDefault();
        wrapSelection("**");
        return;
      }
      if (!e.shiftKey && k === "i") {
        e.preventDefault();
        wrapSelection("_");
        return;
      }
      if (e.shiftKey && k === "x") {
        e.preventDefault();
        wrapSelection("~~");
        return;
      }
      if (e.shiftKey && k === "c") {
        e.preventDefault();
        wrapSelection("`");
        return;
      }
    }
    if (e.key === "ArrowUp" && !draft && !e.altKey && !mod && !e.shiftKey) {
      const own = replies.filter((r) => r.author_id === meId && !r.deleted_at);
      const last = own[own.length - 1];
      if (last) {
        e.preventDefault();
        setEditingMsgId(last.id);
        setEditingDraft(last.body);
        return;
      }
    }
    if (e.key === "Enter" && !e.shiftKey) {
      e.preventDefault();
      void send();
    }
  }

  function renderMessage(msg: Message, isRoot: boolean, prevMsg?: Message | null) {
    const author = actorsById[msg.author_id];
    const isAgent = author?.kind === "agent";
    const msgReactions = reactionsByMsg[msg.id] ?? msg.reactions ?? [];
    const grouped = new Map<string, { count: number; mine: boolean }>();
    for (const r of msgReactions) {
      const cur = grouped.get(r.emoji) ?? { count: 0, mine: false };
      cur.count += 1;
      if (r.actor_id === meId) cur.mine = true;
      grouped.set(r.emoji, cur);
    }
    const isEmojiOpen = emojiTarget?.kind === "message" && emojiTarget.messageId === msg.id;
    const isGrouped = Boolean(
      !isRoot &&
        prevMsg &&
        prevMsg.author_id === msg.author_id &&
        isSameLocalDay(prevMsg.created_at, msg.created_at) &&
        msg.created_at - prevMsg.created_at >= 0 &&
        msg.created_at - prevMsg.created_at <= 300 &&
        !msg.also_send_to_channel &&
        !msg.approval &&
        !msg.proactive &&
        !prevMsg.proactive &&
        !msg.internal &&
        !prevMsg.internal,
    );

    return (
      <div
        key={msg.id}
        data-msg-id={msg.id}
        className={`message-card ${isGrouped ? "is-grouped" : ""} ${isAgent ? "from-agent" : ""} ${isRoot ? "thread-root-card" : ""} ${msg.internal ? "is-internal-note" : ""} ${highlightedMsgId === msg.id ? "msg-highlight" : ""}`}
      >
        {isGrouped ? (
          <div className="msg-gutter msg-gutter-sm">
            <MessageTimestamp
              unixSec={msg.created_at}
              variant="gutter"
              onClick={onCopyLink ? () => onCopyLink(msg, isRoot ? undefined : root.id) : undefined}
            />
          </div>
        ) : (
          <ActorAvatar
            name={author?.display_name ?? UNKNOWN_ACTOR_NAME}
            isAgent={isAgent}
            avatarUrl={author?.avatar_url}
            size="md"
            clickable={Boolean(isAgent && onInspectAgent)}
            onClick={() => {
              if (isAgent && onInspectAgent) onInspectAgent(msg.author_id);
            }}
          />
        )}
        <div className="message-content">
          {!isGrouped && (
            <div className="message-meta">
              {isAgent && onInspectAgent ? (
                <button
                  type="button"
                  className="message-author author-link"
                  onClick={() => onInspectAgent(msg.author_id)}
                >
                  {author?.display_name ?? UNKNOWN_ACTOR_NAME}
                </button>
              ) : (
                <span className="message-author">{author?.display_name ?? UNKNOWN_ACTOR_NAME}</span>
              )}
              {isAgent && (
                <button
                  type="button"
                  className="badge badge-agent badge-btn"
                  onClick={() => onInspectAgent?.(msg.author_id)}
                >
                  <Bot size={10} /> AI
                </button>
              )}
              <MessageTimestamp
                unixSec={msg.created_at}
                variant="meta"
                edited={Boolean(msg.edited_at)}
                onClick={onCopyLink ? () => onCopyLink(msg, isRoot ? undefined : root.id) : undefined}
              />
              {msg.proactive && (
                <span className="proactive-pill" title="Posted proactively by this agent without being mentioned">
                  unprompted
                </span>
              )}
              {msg.approval && (
                <span className="approval-pill" title="Approved from an agent draft">
                  <CheckCircle2 size={10} />
                  <span>
                    Approved by {actorsById[msg.approval.approved_by]?.display_name ?? msg.approval.approved_by}
                    {msg.approval.edited ? " (edited)" : ""}
                  </span>
                </span>
              )}
              {!isRoot && msg.also_send_to_channel && (
                <span className="broadcast-pill">also sent to channel</span>
              )}
              {isRoot && msg.external_thread && <ExternalThreadBadge ext={msg.external_thread} />}
              {msg.internal && <InternalNoteBadge />}
            </div>
          )}

          {editingMsgId === msg.id ? (
            <div style={{ display: "flex", flexDirection: "column", gap: 6, marginTop: 4 }}>
              <textarea
                className="input"
                rows={2}
                value={editingDraft}
                onChange={(e) => setEditingDraft(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === "Enter" && !e.shiftKey) {
                    e.preventDefault();
                    void saveEdit(msg.id);
                  } else if (e.key === "Escape") {
                    setEditingMsgId(null);
                  }
                }}
                autoFocus
              />
              <div style={{ display: "flex", gap: 6 }}>
                <button type="button" className="btn btn-primary btn-sm" onClick={() => void saveEdit(msg.id)}>
                  Save
                </button>
                <button type="button" className="btn btn-sm" onClick={() => setEditingMsgId(null)}>
                  Cancel
                </button>
              </div>
            </div>
          ) : (
            msg.body && (
              <>
                <MarkdownBody
                  text={msg.body}
                  customEmojiMap={customEmojiMap}
                  onMentionClick={onMentionClick}
                  onChannelClick={onChannelClick}
                />
                {isGrouped && msg.edited_at ? (
                  <span className="message-time msg-edited-inline">(edited)</span>
                ) : null}
              </>
            )
          )}

          {msg.attachments && msg.attachments.length > 0 && (
            <div className="attachments-grid">
              {msg.attachments.map((att) =>
                att.mime_type.startsWith("image/") && att.download_url ? (
                  <a
                    key={att.id}
                    href={att.download_url}
                    target="_blank"
                    rel="noreferrer"
                    className="attachment-image-link"
                    title={att.filename}
                    onClick={(e) => {
                      if (onOpenImage && !e.metaKey && !e.ctrlKey && !e.shiftKey) {
                        e.preventDefault();
                        onOpenImage(att);
                      }
                    }}
                  >
                    <img src={att.download_url} alt={att.filename} loading="lazy" />
                  </a>
                ) : (
                  <a
                    key={att.id}
                    href={att.download_url || "#"}
                    target="_blank"
                    rel="noreferrer"
                    className="attachment-file-card"
                  >
                    <FileText size={14} />
                    <span>{att.filename}</span>
                    <span style={{ color: "var(--text-muted)", fontSize: 11 }}>{formatBytes(att.byte_size)}</span>
                  </a>
                ),
              )}
            </div>
          )}

          {msg.unfurls && msg.unfurls.length > 0 && (
            <UnfurlCards
              unfurls={msg.unfurls}
              onDismiss={onDismissUnfurls ? () => onDismissUnfurls(msg.id, msg.channel_id) : undefined}
            />
          )}

          {grouped.size > 0 && (
            <div className="message-footer">
              {Array.from(grouped.entries()).map(([emoji, info]) => (
                <button
                  key={emoji}
                  type="button"
                  className={`reaction-pill ${info.mine ? "mine" : ""}`}
                  title={emoji}
                  onClick={() => void onToggleReaction(msg.id, emoji)}
                >
                  <span className="reaction-emoji-glyph">{renderEmojiGlyph(emoji, customEmojiMap)}</span>
                  <span>{info.count}</span>
                </button>
              ))}
            </div>
          )}
        </div>

        <MessageActionPill
          isEmojiOpen={isEmojiOpen}
          onToggleEmoji={() =>
            setEmojiTarget((cur) =>
              cur?.kind === "message" && cur.messageId === msg.id ? null : { kind: "message", messageId: msg.id },
            )
          }
          onCloseEmoji={() => setEmojiTarget(null)}
          onSelectEmoji={(emoji) => void onToggleReaction(msg.id, emoji)}
          customEmoji={customEmoji}
          onOpenManageCustomEmoji={onOpenManageCustomEmoji}
          isMoreOpen={openMoreMsgId === msg.id}
          onToggleMore={() => setOpenMoreMsgId((cur) => (cur === msg.id ? null : msg.id))}
          onCloseMore={() => setOpenMoreMsgId(null)}
          onForward={onForwardMessage ? () => onForwardMessage(msg) : undefined}
          canEdit={msg.author_id === meId}
          onEdit={() => {
            setEditingMsgId(msg.id);
            setEditingDraft(msg.body);
          }}
          onQuoteReply={() => quoteReply(msg)}
          onCopyLink={onCopyLink ? () => onCopyLink(msg, isRoot ? undefined : root.id) : undefined}
          canDelete={msg.author_id === meId || canModerate}
          deleteLabel={msg.author_id === meId ? "Delete message" : "Moderate: Delete message"}
          onDelete={() => void onDeleteMessage(msg.id)}
        />
      </div>
    );
  }

  const channelLabel = channel
    ? channel.kind === "dm" || channel.kind === "group_dm"
      ? channel.name
      : `#${channel.name}`
    : "channel";

  return (
    <aside className="drawer" onDragOver={(e) => e.preventDefault()} onDrop={handleDrop}>
      <div className="drawer-header">
        <div>
          <div style={{ fontWeight: 700, fontSize: 14 }}>Thread</div>
          <div style={{ fontSize: 11.5, color: "var(--text-muted)" }}>
            {channelLabel} · {replies.length} {replies.length === 1 ? "reply" : "replies"}
          </div>
        </div>
        <button type="button" className="icon-btn" onClick={onClose} title="Close Thread (Esc)">
          <X size={16} />
        </button>
      </div>

      <div className="drawer-body">
        {renderMessage(root, true)}

        {replies.length > 0 && (
          <div className="thread-divider">
            <span>
              {replies.length} {replies.length === 1 ? "reply" : "replies"}
            </span>
          </div>
        )}

        {replies.map((r, idx) => renderMessage(r, false, idx > 0 ? replies[idx - 1] : null))}

        {pendingDrafts.length > 0 && onSendDraft && onDiscardDraft && (
          <div className="drafts-stack" style={{ marginTop: 8 }}>
            {pendingDrafts.map((d) => (
              <AgentDraftCard
                key={d.id}
                draft={d}
                agent={actorsById[d.agent_actor_id]}
                canResolve={meKind !== "agent"}
                currentHandle={currentHandle}
                knownHandles={knownHandles}
                knownChannels={knownChannels}
                customEmojiMap={customEmojiMap}
                onSend={onSendDraft}
                onDiscard={onDiscardDraft}
                onInspectAgent={onInspectAgent}
                onMentionClick={onMentionClick}
                onChannelClick={onChannelClick}
              />
            ))}
          </div>
        )}

        {(pendingSuggestions.length > 0 || acceptedSuggestions.length > 0) &&
          onAcceptSuggestion &&
          onDismissSuggestion && (
            <div className="drafts-stack" style={{ marginTop: 8 }}>
              {pendingSuggestions.map((s) => (
                <AgentSuggestionCard
                  key={s.id}
                  suggestion={s}
                  agent={actorsById[s.agent_actor_id]}
                  canResolve={meKind !== "agent"}
                  currentHandle={currentHandle}
                  knownHandles={knownHandles}
                  knownChannels={knownChannels}
                  customEmojiMap={customEmojiMap}
                  onAccept={onAcceptSuggestion}
                  onDismiss={onDismissSuggestion}
                  onStale={onStaleSuggestion}
                  onInspectAgent={onInspectAgent}
                  onMentionClick={onMentionClick}
                  onChannelClick={onChannelClick}
                />
              ))}
              {acceptedSuggestions.map((n) => (
                <AcceptedSuggestionBanner
                  key={n.id}
                  notice={n}
                  agent={actorsById[n.agent_actor_id]}
                  onDismissNotice={(id, chId) => onDismissAcceptedSuggestion?.(id, chId)}
                  onInspectAgent={onInspectAgent}
                />
              ))}
            </div>
          )}
        <div ref={endRef} />
      </div>

      <div className="composer-wrap" style={{ padding: 12 }}>
        {(agentStatuses.length > 0 || typingNames.length > 0) && (
          <div className="typing-bar" style={{ marginBottom: 4 }}>
            <span className="typing-bar-items">
              {agentStatuses.length > 0 && (
                <span className="agent-status-inline">
                  <span className="agent-status-dot" />
                  <span>
                    {agentStatuses.map((s) => formatSingleAgentStatus(s, actorsById)).join(" · ")}
                  </span>
                </span>
              )}
              {agentStatuses.length > 0 && typingNames.length > 0 && (
                <span className="typing-bar-sep">·</span>
              )}
              {typingNames.length > 0 && (
                <span className="typing-live">
                  <span className="typing-dots" aria-hidden="true">
                    <span />
                    <span />
                    <span />
                  </span>
                  <span>
                    {typingNames.join(", ")} {typingNames.length === 1 ? "is" : "are"} typing
                  </span>
                </span>
              )}
            </span>
          </div>
        )}
        {emojiTarget?.kind === "composer" && (
          <div className="composer-emoji-anchor">
            <EmojiPicker
              align="left"
              customEmoji={customEmoji}
              onOpenManageCustom={onOpenManageCustomEmoji}
              onSelect={insertEmoji}
              onClose={() => setEmojiTarget(null)}
            />
          </div>
        )}

        {uploadError && (
          <div style={{ color: "#fca5a5", fontSize: 11.5, marginBottom: 6 }}>{uploadError}</div>
        )}
        {uploading && (
          <div style={{ color: "var(--text-muted)", fontSize: 11.5, marginBottom: 6 }}>Uploading file...</div>
        )}

        {pendingAttachments.length > 0 && (
          <div className="pending-attachments">
            {pendingAttachments.map((att) => (
              <span key={att.id} className="pending-chip">
                <FileText size={12} />
                <span>{att.filename}</span>
                <button
                  type="button"
                  className="icon-btn"
                  style={{ width: 16, height: 16 }}
                  onClick={() =>
                    onPendingAttachmentsChange(root.id, (prev) => prev.filter((x) => x.id !== att.id))
                  }
                >
                  <X size={11} />
                </button>
              </span>
            ))}
          </div>
        )}

        {externalThread && (
          <ExternalThreadBanner ext={externalThread} internalMode={internalMode} />
        )}

        <div className={`composer-card thread-composer-card ${isExternalThread && internalMode ? "internal-note-mode" : ""}`}>
          {isExternalThread && (
            <div className="thread-mode-row" role="tablist" aria-label="Reply destination">
              <div className="thread-mode-segmented">
                <button
                  type="button"
                  role="tab"
                  aria-selected={!internalMode}
                  className={`thread-mode-btn ${!internalMode ? "active" : ""}`}
                  onClick={() => {
                    setInternalMode(false);
                    inputRef.current?.focus();
                  }}
                >
                  <MessageSquare size={12} />
                  <span>Reply</span>
                </button>
                <button
                  type="button"
                  role="tab"
                  aria-selected={internalMode}
                  className={`thread-mode-btn is-internal ${internalMode ? "active" : ""}`}
                  onClick={() => {
                    setInternalMode(true);
                    setAlsoSend(false);
                    inputRef.current?.focus();
                  }}
                >
                  <Lock size={12} />
                  <span>Internal note</span>
                </button>
              </div>
              {!internalMode && (
                <span className="thread-mode-hint">Tip: start with // for internal note</span>
              )}
            </div>
          )}
          {fmtBarOpen && (
            <div className="composer-fmt-row">
              <FormattingToolbar
                textareaRef={inputRef}
                value={draft}
                onChange={(next) => handleDraftChange(next)}
              />
            </div>
          )}
          <input
            ref={fileInputRef}
            type="file"
            multiple
            style={{ display: "none" }}
            onChange={(e) => {
              if (e.target.files) void handleFiles(e.target.files);
              e.target.value = "";
            }}
          />
          <textarea
            ref={inputRef}
            className="composer-input"
            rows={2}
            placeholder={
              isExternalThread
                ? internalMode
                  ? "Write an internal note… (not sent to visitor)"
                  : externalThread?.state === "resolved"
                    ? "Reply to reopen and message visitor… (// for note)"
                    : "Reply to visitor… (type // for internal note)"
                : "Reply in thread..."
            }
            value={draft}
            onChange={(e) => handleDraftChange(e.target.value)}
            onKeyDown={onKeyDown}
            onPaste={handlePaste}
          />
          <div className="composer-footer">
            <div className="composer-tools">
              <button
                type="button"
                className="icon-btn composer-tool-btn"
                title="Attach file"
                aria-label="Attach file"
                disabled={uploading}
                onClick={() => fileInputRef.current?.click()}
              >
                <Paperclip size={15} />
              </button>
              <button
                type="button"
                className={`icon-btn composer-tool-btn fmt-toggle-btn ${fmtBarOpen ? "active" : ""}`}
                title={fmtBarOpen ? "Hide formatting toolbar" : "Show formatting toolbar"}
                aria-label="Toggle formatting toolbar"
                aria-pressed={fmtBarOpen}
                onMouseDown={(e) => e.preventDefault()}
                onClick={handleToggleFmtBar}
              >
                Aa
              </button>
              <button
                type="button"
                className={`icon-btn composer-tool-btn ${emojiTarget?.kind === "composer" ? "active" : ""}`}
                title="Insert emoji"
                aria-label="Insert emoji"
                onClick={() => setEmojiTarget((cur) => (cur?.kind === "composer" ? null : { kind: "composer" }))}
              >
                <Smile size={15} />
              </button>
            </div>
            <div className="composer-actions">
              <button
                type="button"
                className={`composer-send-btn ${draft.trim() || pendingAttachments.length > 0 ? "ready" : ""}`}
                title="Send reply (Enter)"
                aria-label="Send reply"
                disabled={sending || uploading || (!draft.trim() && pendingAttachments.length === 0)}
                onClick={() => void send()}
              >
                <Send size={14} />
              </button>
            </div>
          </div>
        </div>

        {!(isExternalThread && internalMode) && (
          <label className="thread-broadcast-toggle">
            <input
              type="checkbox"
              checked={alsoSend}
              onChange={(e) => setAlsoSend(e.target.checked)}
            />
            <span>Also send to {channelLabel}</span>
          </label>
        )}
      </div>
    </aside>
  );
}
