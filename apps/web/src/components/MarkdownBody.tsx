import type { ReactNode } from "react";

// Lightweight, XSS-safe Markdown renderer for chat messages:
// fenced code blocks, inline code, **bold**, *italic*, ~~strike~~, https:// links,
// plus interactive @mentions and #channels.

export interface MarkdownBodyProps {
  text: string;
  currentHandle?: string;
  knownHandles?: Set<string>;
  knownChannels?: Set<string>;
  onMentionClick?: (handle: string) => void;
  onChannelClick?: (channelName: string) => void;
}

function renderPlainWithTokens(
  text: string,
  keyPrefix: string,
  opts: Omit<MarkdownBodyProps, "text">,
): ReactNode[] {
  // Match @handle or #channel only when preceded by start-of-string or non-word/non-slash char
  // so emails (user@domain.com) and URL fragments are never falsely matched.
  const refRe = /(^|[\s([{"'.,:;!?])((?:@[a-zA-Z0-9._-]+|#[a-zA-Z0-9_-]+))/g;
  const out: ReactNode[] = [];
  let last = 0;
  let m: RegExpExecArray | null;
  let idx = 0;

  while ((m = refRe.exec(text)) !== null) {
    const prefix = m[1];
    const token = m[2];
    const tokenStart = m.index + prefix.length;
    if (tokenStart > last) {
      out.push(text.slice(last, tokenStart));
    }
    const k = `${keyPrefix}-ref-${idx++}`;
    if (token.startsWith("@")) {
      const handle = token.slice(1).toLowerCase();
      const isSpecial = handle === "here" || handle === "channel" || handle === "everyone";
      const isKnown = isSpecial || (opts.knownHandles ? opts.knownHandles.has(handle) : false);
      const isMe = isSpecial || (opts.currentHandle ? handle === opts.currentHandle.toLowerCase() : false);
      if (isKnown) {
        out.push(
          <button
            key={k}
            type="button"
            className={`mention-chip ${isMe ? "me" : ""}`}
            onClick={() => !isSpecial && opts.onMentionClick?.(handle)}
          >
            {token}
          </button>,
        );
      } else {
        out.push(token);
      }
    } else if (token.startsWith("#")) {
      const chName = token.slice(1).toLowerCase();
      const isKnown = opts.knownChannels ? opts.knownChannels.has(chName) : false;
      if (isKnown) {
        out.push(
          <button
            key={k}
            type="button"
            className="channel-chip"
            onClick={() => opts.onChannelClick?.(chName)}
          >
            {token}
          </button>,
        );
      } else {
        out.push(token);
      }
    } else {
      out.push(token);
    }
    last = tokenStart + token.length;
  }

  if (last < text.length) {
    out.push(text.slice(last));
  }
  return out;
}

function renderInline(
  text: string,
  keyPrefix: string,
  opts: Omit<MarkdownBodyProps, "text">,
): ReactNode[] {
  const tokenRe = /(`[^`\n]+`|\*\*[^*\n]+\*\*|~~[^~\n]+~~|\*[^*\n]+\*|https?:\/\/[^\s<>()]+)/g;
  const out: ReactNode[] = [];
  let last = 0;
  let match: RegExpExecArray | null;
  let idx = 0;

  while ((match = tokenRe.exec(text)) !== null) {
    if (match.index > last) {
      out.push(...renderPlainWithTokens(text.slice(last, match.index), `${keyPrefix}-p${idx++}`, opts));
    }
    const tok = match[0];
    const k = `${keyPrefix}-${idx++}`;
    if (tok.startsWith("`") && tok.endsWith("`")) {
      out.push(
        <code key={k} className="inline-code">
          {tok.slice(1, -1)}
        </code>,
      );
    } else if (tok.startsWith("**") && tok.endsWith("**")) {
      out.push(<strong key={k}>{renderPlainWithTokens(tok.slice(2, -2), `${k}-b`, opts)}</strong>);
    } else if (tok.startsWith("~~") && tok.endsWith("~~")) {
      out.push(<del key={k}>{tok.slice(2, -2)}</del>);
    } else if (tok.startsWith("*") && tok.endsWith("*")) {
      out.push(<em key={k}>{renderPlainWithTokens(tok.slice(1, -1), `${k}-e`, opts)}</em>);
    } else if (tok.startsWith("http://") || tok.startsWith("https://")) {
      out.push(
        <a key={k} href={tok} target="_blank" rel="noreferrer" className="msg-link">
          {tok}
        </a>,
      );
    } else {
      out.push(tok);
    }
    last = match.index + tok.length;
  }
  if (last < text.length) {
    out.push(...renderPlainWithTokens(text.slice(last), `${keyPrefix}-tail`, opts));
  }
  return out;
}

export function MarkdownBody({
  text,
  currentHandle,
  knownHandles,
  knownChannels,
  onMentionClick,
  onChannelClick,
}: MarkdownBodyProps) {
  const opts = { currentHandle, knownHandles, knownChannels, onMentionClick, onChannelClick };
  const fenceRe = /```([a-zA-Z0-9_-]*)\n?([\s\S]*?)```/g;
  const blocks: ReactNode[] = [];
  let last = 0;
  let match: RegExpExecArray | null;
  let blockIdx = 0;

  while ((match = fenceRe.exec(text)) !== null) {
    if (match.index > last) {
      const plain = text.slice(last, match.index);
      blocks.push(
        <span key={`t-${blockIdx++}`}>{renderInline(plain, `i-${blockIdx}`, opts)}</span>,
      );
    }
    const lang = match[1];
    const code = match[2].replace(/\n$/, "");
    blocks.push(
      <pre key={`c-${blockIdx++}`} className="code-block" style={{ margin: "6px 0" }}>
        {lang && <div style={{ fontSize: 10, color: "var(--text-muted)", marginBottom: 4 }}>{lang}</div>}
        <code>{code}</code>
      </pre>,
    );
    last = match.index + match[0].length;
  }

  if (last < text.length) {
    blocks.push(
      <span key={`t-${blockIdx++}`}>{renderInline(text.slice(last), `i-${blockIdx}`, opts)}</span>,
    );
  }

  return <div className="message-body">{blocks}</div>;
}
