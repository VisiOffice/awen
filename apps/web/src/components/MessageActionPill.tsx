import { useEffect, useLayoutEffect, useRef, useState } from "react";
import {
  Bookmark,
  Forward,
  Link2,
  MessageSquare,
  MoreVertical,
  Pencil,
  Pin,
  Quote,
  SmilePlus,
  Trash2,
} from "lucide-react";
import type { CustomEmoji } from "../lib/types";
import { EmojiPicker } from "./EmojiPicker";

export interface MessageActionPillProps {
  isEmojiOpen: boolean;
  onToggleEmoji: () => void;
  onCloseEmoji: () => void;
  onSelectEmoji: (emoji: string) => void;
  customEmoji?: CustomEmoji[];
  onOpenManageCustomEmoji?: () => void;

  isMoreOpen: boolean;
  onToggleMore: () => void;
  onCloseMore: () => void;

  onReplyThread?: () => void;
  isThreadActive?: boolean;

  onForward?: () => void;
  isForwardActive?: boolean;

  isBookmarked?: boolean;
  onToggleBookmark?: () => void;

  canEdit?: boolean;
  onEdit?: () => void;

  isPinned?: boolean;
  onTogglePin?: () => void;

  onQuoteReply?: () => void;
  onCopyLink?: () => void;

  canDelete?: boolean;
  deleteLabel?: string;
  onDelete?: () => void;
}

export function MessageActionPill({
  isEmojiOpen,
  onToggleEmoji,
  onCloseEmoji,
  onSelectEmoji,
  customEmoji,
  onOpenManageCustomEmoji,
  isMoreOpen,
  onToggleMore,
  onCloseMore,
  onReplyThread,
  isThreadActive = false,
  onForward,
  isForwardActive = false,
  isBookmarked = false,
  onToggleBookmark,
  canEdit = false,
  onEdit,
  isPinned = false,
  onTogglePin,
  onQuoteReply,
  onCopyLink,
  canDelete = false,
  deleteLabel = "Delete message",
  onDelete,
}: MessageActionPillProps) {
  const pillRef = useRef<HTMLDivElement | null>(null);
  const [morePlacement, setMorePlacement] = useState<"below" | "above">("below");
  const [emojiPlacement, setEmojiPlacement] = useState<"below" | "above">("below");

  useLayoutEffect(() => {
    if (!isMoreOpen && !isEmojiOpen) return;
    const el = pillRef.current;
    if (!el) return;
    const rect = el.getBoundingClientRect();
    const scrollHost = el.closest(".messages-scroll, .drawer-body");
    const bounds = scrollHost
      ? scrollHost.getBoundingClientRect()
      : { top: 0, bottom: window.innerHeight };
    const spaceBelow = bounds.bottom - rect.bottom;
    const spaceAbove = rect.top - bounds.top;

    if (isMoreOpen) {
      setMorePlacement(spaceBelow < 220 && spaceAbove > spaceBelow ? "above" : "below");
    }
    if (isEmojiOpen) {
      setEmojiPlacement(spaceBelow < 340 && spaceAbove > spaceBelow ? "above" : "below");
    }
  }, [isMoreOpen, isEmojiOpen]);

  useEffect(() => {
    if (!isMoreOpen) return;
    function onPointerDown(e: MouseEvent) {
      if (pillRef.current && !pillRef.current.contains(e.target as Node)) {
        onCloseMore();
      }
    }
    function onKeyDown(e: KeyboardEvent) {
      if (e.key === "Escape") {
        e.stopPropagation();
        onCloseMore();
      }
    }
    window.addEventListener("mousedown", onPointerDown);
    window.addEventListener("keydown", onKeyDown, true);
    return () => {
      window.removeEventListener("mousedown", onPointerDown);
      window.removeEventListener("keydown", onKeyDown, true);
    };
  }, [isMoreOpen, onCloseMore]);

  const hasUpperMoreItems = Boolean(
    (canEdit && onEdit) || onTogglePin || onQuoteReply || onCopyLink,
  );
  const hasDeleteItem = Boolean(canDelete && onDelete);
  const hasMoreMenu = hasUpperMoreItems || hasDeleteItem;
  const isPinnedOpen = isEmojiOpen || isMoreOpen;

  return (
    <div
      ref={pillRef}
      className={`msg-hover-bar ${isPinnedOpen ? "pinned" : ""}`}
      role="toolbar"
      aria-label="Message actions"
    >
      <button
        type="button"
        className={`icon-btn ${isEmojiOpen ? "active" : ""}`}
        title="Add reaction"
        aria-label="Add reaction"
        aria-expanded={isEmojiOpen}
        onClick={() => {
          if (isMoreOpen) onCloseMore();
          onToggleEmoji();
        }}
      >
        <SmilePlus size={15} />
      </button>

      {onReplyThread && (
        <button
          type="button"
          className={`icon-btn ${isThreadActive ? "active" : ""}`}
          title="Reply in thread"
          aria-label="Reply in thread"
          onClick={() => {
            if (isMoreOpen) onCloseMore();
            onReplyThread();
          }}
        >
          <MessageSquare size={15} />
        </button>
      )}

      {onForward && (
        <button
          type="button"
          className={`icon-btn ${isForwardActive ? "active" : ""}`}
          title="Forward message"
          aria-label="Forward message"
          onClick={() => {
            if (isMoreOpen) onCloseMore();
            onForward();
          }}
        >
          <Forward size={15} />
        </button>
      )}

      {onToggleBookmark && (
        <button
          type="button"
          className={`icon-btn ${isBookmarked ? "bookmarked" : ""}`}
          title={isBookmarked ? "Remove from Later" : "Save for later"}
          aria-label={isBookmarked ? "Remove from Later" : "Save for later"}
          aria-pressed={isBookmarked}
          onClick={() => {
            if (isMoreOpen) onCloseMore();
            onToggleBookmark();
          }}
        >
          <Bookmark size={15} fill={isBookmarked ? "currentColor" : "none"} />
        </button>
      )}

      {hasMoreMenu && (
        <button
          type="button"
          className={`icon-btn ${isMoreOpen ? "active" : ""}`}
          title="More actions"
          aria-label="More actions"
          aria-haspopup="menu"
          aria-expanded={isMoreOpen}
          onClick={() => {
            if (isEmojiOpen) onCloseEmoji();
            onToggleMore();
          }}
        >
          <MoreVertical size={15} />
        </button>
      )}

      {isMoreOpen && hasMoreMenu && (
        <div
          className={`msg-more-menu ${morePlacement === "above" ? "place-above" : "place-below"}`}
          role="menu"
          onClick={(e) => e.stopPropagation()}
        >
          {canEdit && onEdit && (
            <button
              type="button"
              className="msg-more-item"
              role="menuitem"
              onClick={() => {
                onCloseMore();
                onEdit();
              }}
            >
              <Pencil size={14} />
              <span>Edit message</span>
            </button>
          )}
          {onTogglePin && (
            <button
              type="button"
              className={`msg-more-item ${isPinned ? "is-active" : ""}`}
              role="menuitem"
              onClick={() => {
                onCloseMore();
                onTogglePin();
              }}
            >
              <Pin size={14} />
              <span>{isPinned ? "Unpin message" : "Pin to channel"}</span>
            </button>
          )}
          {onQuoteReply && (
            <button
              type="button"
              className="msg-more-item"
              role="menuitem"
              onClick={() => {
                onCloseMore();
                onQuoteReply();
              }}
            >
              <Quote size={14} />
              <span>Quote reply</span>
            </button>
          )}
          {onCopyLink && (
            <button
              type="button"
              className="msg-more-item"
              role="menuitem"
              onClick={() => {
                onCloseMore();
                onCopyLink();
              }}
            >
              <Link2 size={14} />
              <span>Copy link</span>
            </button>
          )}
          {hasDeleteItem && hasUpperMoreItems && (
            <div className="msg-more-divider" role="separator" />
          )}
          {hasDeleteItem && onDelete && (
            <button
              type="button"
              className="msg-more-item danger"
              role="menuitem"
              onClick={() => {
                onCloseMore();
                onDelete();
              }}
            >
              <Trash2 size={14} />
              <span>{deleteLabel}</span>
            </button>
          )}
        </div>
      )}

      {isEmojiOpen && (
        <EmojiPicker
          align="right"
          placement={emojiPlacement}
          customEmoji={customEmoji}
          onOpenManageCustom={onOpenManageCustomEmoji}
          onSelect={onSelectEmoji}
          onClose={onCloseEmoji}
        />
      )}
    </div>
  );
}
