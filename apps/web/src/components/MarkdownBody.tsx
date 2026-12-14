import type { ReactNode } from "react";

// Lightweight, XSS-safe Markdown renderer for chat messages:
// fenced code blocks, inline code, **bold**, *italic*, ~~strike~~, and https:// links.

function renderInline(text: string, keyPrefix: string): ReactNode[] {
  const tokenRe = /(`[^`\n]+`|\*\*[^*\n]+\*\*|~~[^~\n]+~~|\*[^*\n]+\*|https?:\/\/[^\s<>()]+)/g;
  const out: ReactNode[] = [];
  let last = 0;
  let match: RegExpExecArray | null;
  let idx = 0;

  while ((match = tokenRe.exec(text)) !== null) {
    if (match.index > last) {
      out.push(text.slice(last, match.index));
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
      out.push(<strong key={k}>{tok.slice(2, -2)}</strong>);
    } else if (tok.startsWith("~~") && tok.endsWith("~~")) {
      out.push(<del key={k}>{tok.slice(2, -2)}</del>);
    } else if (tok.startsWith("*") && tok.endsWith("*")) {
      out.push(<em key={k}>{tok.slice(1, -1)}</em>);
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
    out.push(text.slice(last));
  }
  return out;
}

export function MarkdownBody({ text }: { text: string }) {
  const fenceRe = /```([a-zA-Z0-9_-]*)\n?([\s\S]*?)```/g;
  const blocks: ReactNode[] = [];
  let last = 0;
  let match: RegExpExecArray | null;
  let blockIdx = 0;

  while ((match = fenceRe.exec(text)) !== null) {
    if (match.index > last) {
      const plain = text.slice(last, match.index);
      blocks.push(
        <span key={`t-${blockIdx++}`}>{renderInline(plain, `i-${blockIdx}`)}</span>,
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
      <span key={`t-${blockIdx++}`}>{renderInline(text.slice(last), `i-${blockIdx}`)}</span>,
    );
  }

  return <div className="message-body">{blocks}</div>;
}
