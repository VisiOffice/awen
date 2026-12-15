import type { ReactNode } from "react";
import type { CustomEmoji } from "../lib/types";

// Lightweight, XSS-safe Markdown renderer for chat messages:
// fenced code blocks, inline code, **bold**, *italic*, ~~strike~~, https:// links,
// plus interactive @mentions, #channels, and custom :shortcode: workspace emoji.

export interface MarkdownBodyProps {
  text: string;
  currentHandle?: string;
  knownHandles?: Set<string>;
  knownChannels?: Set<string>;
  customEmojiMap?: Record<string, CustomEmoji>;
  onMentionClick?: (handle: string) => void;
  onChannelClick?: (channelName: string) => void;
}

export function renderEmojiGlyph(
  emoji: string,
  customEmojiMap?: Record<string, CustomEmoji>,
  className = "reaction-custom-emoji",
): ReactNode {
  if (emoji.startsWith(":") && emoji.endsWith(":") && emoji.length > 2) {
    const code = emoji.slice(1, -1).toLowerCase();
    const ce = customEmojiMap?.[code];
    if (ce) {
      return (
        <img
          src={ce.image_url}
          alt={`:${ce.shortcode}:`}
          title={`:${ce.shortcode}:`}
          className={className}
          loading="lazy"
        />
      );
    }
  }
  return emoji;
}

function renderCustomEmojiTokens(
  text: string,
  keyPrefix: string,
  customEmojiMap?: Record<string, CustomEmoji>,
): ReactNode[] {
  if (!customEmojiMap || !text.includes(":")) {
    return [text];
  }
  const emojiRe = /:([a-zA-Z0-9_-]{2,32}):/g;
  const out: ReactNode[] = [];
  let last = 0;
  let m: RegExpExecArray | null;
  let idx = 0;

  while ((m = emojiRe.exec(text)) !== null) {
    const code = m[1].toLowerCase();
    const ce = customEmojiMap[code];
    if (!ce) {
      continue;
    }
    if (m.index > last) {
      out.push(text.slice(last, m.index));
    }
    out.push(
      <img
        key={`${keyPrefix}-emj-${idx++}`}
        src={ce.image_url}
        alt={`:${ce.shortcode}:`}
        title={`:${ce.shortcode}:`}
        className="inline-custom-emoji"
        loading="lazy"
      />,
    );
    last = m.index + m[0].length;
  }

  if (last === 0) return [text];
  if (last < text.length) {
    out.push(text.slice(last));
  }
  return out;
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
      out.push(...renderCustomEmojiTokens(text.slice(last, tokenStart), `${keyPrefix}-ce-${idx}`, opts.customEmojiMap));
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
    out.push(...renderCustomEmojiTokens(text.slice(last), `${keyPrefix}-ce-tail`, opts.customEmojiMap));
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
      out.push(<del key={k}>{renderPlainWithTokens(tok.slice(2, -2), `${k}-d`, opts)}</del>);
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

function renderTextChunk(
  chunk: string,
  keyPrefix: string,
  opts: Omit<MarkdownBodyProps, "text">,
): ReactNode[] {
  if (!/^>/m.test(chunk)) {
    return [<span key={`${keyPrefix}-t`}>{renderInline(chunk, `${keyPrefix}-i`, opts)}</span>];
  }

  const lines = chunk.split("\n");
  const segments: Array<{ kind: "quote" | "text"; lines: string[] }> = [];
  for (const line of lines) {
    const qMatch = /^>\s?(.*)$/.exec(line);
    if (qMatch) {
      const prev = segments[segments.length - 1];
      if (prev && prev.kind === "quote") {
        prev.lines.push(qMatch[1]);
      } else {
        segments.push({ kind: "quote", lines: [qMatch[1]] });
      }
    } else {
      const prev = segments[segments.length - 1];
      if (prev && prev.kind === "text") {
        prev.lines.push(line);
      } else {
        segments.push({ kind: "text", lines: [line] });
      }
    }
  }

  const out: ReactNode[] = [];
  segments.forEach((seg, idx) => {
    if (seg.kind === "quote") {
      const joined = seg.lines.join("\n");
      out.push(
        <blockquote key={`${keyPrefix}-q-${idx}`} className="md-blockquote">
          {renderInline(joined, `${keyPrefix}-qi-${idx}`, opts)}
        </blockquote>,
      );
    } else {
      const copy = [...seg.lines];
      if (idx > 0 && segments[idx - 1].kind === "quote" && copy[0] === "") {
        copy.shift();
      }
      if (idx < segments.length - 1 && segments[idx + 1].kind === "quote" && copy[copy.length - 1] === "") {
        copy.pop();
      }
      const joined = copy.join("\n");
      if (joined.length > 0) {
        out.push(
          <span key={`${keyPrefix}-p-${idx}`}>{renderInline(joined, `${keyPrefix}-pi-${idx}`, opts)}</span>,
        );
      }
    }
  });
  return out;
}

export function MarkdownBody({
  text,
  currentHandle,
  knownHandles,
  knownChannels,
  customEmojiMap,
  onMentionClick,
  onChannelClick,
}: MarkdownBodyProps) {
  const opts = { currentHandle, knownHandles, knownChannels, customEmojiMap, onMentionClick, onChannelClick };
  const fenceRe = /```([a-zA-Z0-9_-]*)\n?([\s\S]*?)```/g;
  const blocks: ReactNode[] = [];
  let last = 0;
  let match: RegExpExecArray | null;
  let blockIdx = 0;

  while ((match = fenceRe.exec(text)) !== null) {
    if (match.index > last) {
      const plain = text.slice(last, match.index);
      blocks.push(...renderTextChunk(plain, `t-${blockIdx++}`, opts));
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
    blocks.push(...renderTextChunk(text.slice(last), `t-${blockIdx++}`, opts));
  }

  return <div className="message-body">{blocks}</div>;
}
