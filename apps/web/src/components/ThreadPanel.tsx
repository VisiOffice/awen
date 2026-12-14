import { useState, type KeyboardEvent } from "react";
import { Bot, Send, X } from "lucide-react";
import type { Actor, Message } from "../lib/types";

interface ThreadPanelProps {
  root: Message;
  replies: Message[];
  actorsById: Record<string, Actor>;
  onSendReply: (body: string) => Promise<void>;
  onClose: () => void;
}

export function ThreadPanel({ root, replies, actorsById, onSendReply, onClose }: ThreadPanelProps) {
  const [draft, setDraft] = useState("");
  const [sending, setSending] = useState(false);

  async function send() {
    const trimmed = draft.trim();
    if (!trimmed || sending) return;
    setSending(true);
    try {
      await onSendReply(trimmed);
      setDraft("");
    } finally {
      setSending(false);
    }
  }

  function onKeyDown(e: KeyboardEvent<HTMLTextAreaElement>) {
    if (e.key === "Enter" && !e.shiftKey) {
      e.preventDefault();
      void send();
    }
  }

  const rootAuthor = actorsById[root.author_id];

  return (
    <aside className="drawer">
      <div className="drawer-header">
        <div>
          <div style={{ fontWeight: 700, fontSize: 14 }}>Thread</div>
          <div style={{ fontSize: 11.5, color: "var(--text-muted)" }}>{replies.length} replies</div>
        </div>
        <button type="button" className="icon-btn" onClick={onClose}>
          <X size={16} />
        </button>
      </div>

      <div className="drawer-body">
        <div
          className={`message-card ${rootAuthor?.kind === "agent" ? "from-agent" : ""}`}
          style={{ borderBottom: "1px solid var(--border)", borderRadius: 0, paddingBottom: 14 }}
        >
          <div className={`avatar ${rootAuthor?.kind === "agent" ? "agent" : ""}`}>
            {(rootAuthor?.display_name ?? "?").slice(0, 1).toUpperCase()}
          </div>
          <div className="message-content">
            <div className="message-meta">
              <span className="message-author">{rootAuthor?.display_name ?? root.author_id}</span>
              {rootAuthor?.kind === "agent" && (
                <span className="badge badge-agent">
                  <Bot size={10} /> Agent
                </span>
              )}
            </div>
            <div className="message-body">{root.body}</div>
          </div>
        </div>

        {replies.map((r) => {
          const author = actorsById[r.author_id];
          return (
            <div key={r.id} className={`message-card ${author?.kind === "agent" ? "from-agent" : ""}`}>
              <div className={`avatar ${author?.kind === "agent" ? "agent" : ""}`}>
                {(author?.display_name ?? "?").slice(0, 1).toUpperCase()}
              </div>
              <div className="message-content">
                <div className="message-meta">
                  <span className="message-author">{author?.display_name ?? r.author_id}</span>
                  {author?.kind === "agent" && (
                    <span className="badge badge-agent">
                      <Bot size={10} /> Agent
                    </span>
                  )}
                </div>
                <div className="message-body">{r.body}</div>
              </div>
            </div>
          );
        })}
      </div>

      <div className="composer-wrap" style={{ padding: 12 }}>
        <div className="composer-box">
          <textarea
            className="composer-input"
            rows={1}
            placeholder="Reply in thread..."
            value={draft}
            onChange={(e) => setDraft(e.target.value)}
            onKeyDown={onKeyDown}
          />
          <button type="button" className="btn btn-primary btn-sm" disabled={sending || !draft.trim()} onClick={() => void send()}>
            <Send size={13} />
          </button>
        </div>
      </div>
    </aside>
  );
}
