import type { RefObject } from "react";
import {
  Bold,
  Code,
  Italic,
  Link,
  List,
  Quote,
  SquareCode,
  Strikethrough,
} from "lucide-react";

export const FMT_BAR_STORAGE_KEY = "awen_fmt_bar_v1";

export function loadFmtBarVisible(): boolean {
  try {
    return localStorage.getItem(FMT_BAR_STORAGE_KEY) === "1";
  } catch {
    return false;
  }
}

export function saveFmtBarVisible(visible: boolean): void {
  try {
    localStorage.setItem(FMT_BAR_STORAGE_KEY, visible ? "1" : "0");
  } catch {
    // ignore storage errors
  }
}

export function prependQuoteReply(currentDraft: string, quotedBody: string, fallback = ""): string {
  const source = quotedBody.replace(/\r\n/g, "\n").trim() || fallback.trim();
  const rawLines = source ? source.split("\n").map((line) => line.trimEnd()) : [""];
  const maxLines = 3;
  const picked = rawLines.slice(0, maxLines).map((line) => (line.length > 240 ? `${line.slice(0, 239)}…` : line));
  if (rawLines.length > maxLines && picked.length > 0) {
    picked[picked.length - 1] = `${picked[picked.length - 1]} …`;
  }
  const quoteBlock = picked.map((line) => `> ${line}`).join("\n");
  const prefix = `${quoteBlock}\n\n`;
  return currentDraft ? `${prefix}${currentDraft}` : prefix;
}

export interface FormattingToolbarProps {
  textareaRef: RefObject<HTMLTextAreaElement | null>;
  value: string;
  onChange: (nextValue: string, nextCaret?: number) => void;
  disabled?: boolean;
}

export function FormattingToolbar({
  textareaRef,
  value,
  onChange,
  disabled = false,
}: FormattingToolbarProps) {
  function commit(nextValue: string, selStart: number, selEnd: number) {
    onChange(nextValue, selEnd);
    const el = textareaRef.current;
    if (!el) return;
    window.requestAnimationFrame(() => {
      el.focus();
      el.setSelectionRange(selStart, selEnd);
    });
  }

  function getSelection(): { start: number; end: number; selected: string } {
    const el = textareaRef.current;
    const start = el?.selectionStart ?? value.length;
    const end = el?.selectionEnd ?? value.length;
    return { start, end, selected: value.slice(start, end) };
  }

  function applyWrap(prefix: string, suffix: string, placeholder: string) {
    if (disabled) return;
    const { start, end, selected } = getSelection();

    if (selected.length > 0) {
      const hasOuterWrap =
        start >= prefix.length &&
        value.slice(start - prefix.length, start) === prefix &&
        value.slice(end, end + suffix.length) === suffix;

      if (hasOuterWrap) {
        const next = `${value.slice(0, start - prefix.length)}${selected}${value.slice(end + suffix.length)}`;
        commit(next, start - prefix.length, end - prefix.length);
        return;
      }

      const next = `${value.slice(0, start)}${prefix}${selected}${suffix}${value.slice(end)}`;
      const nextStart = start + prefix.length;
      commit(next, nextStart, nextStart + selected.length);
      return;
    }

    const next = `${value.slice(0, start)}${prefix}${placeholder}${suffix}${value.slice(end)}`;
    const nextStart = start + prefix.length;
    commit(next, nextStart, nextStart + placeholder.length);
  }

  function applyCodeBlock() {
    if (disabled) return;
    const { start, end, selected } = getSelection();
    const before = value.slice(0, start);
    const after = value.slice(end);
    const lead = before.length > 0 && !before.endsWith("\n") ? "\n" : "";
    const trail = after.length > 0 && !after.startsWith("\n") ? "\n" : "";
    const content = selected || "code";
    const open = `${lead}\`\`\`\n`;
    const close = `\n\`\`\`${trail}`;
    const next = `${before}${open}${content}${close}${after}`;
    const nextStart = before.length + open.length;
    commit(next, nextStart, nextStart + content.length);
  }

  function applyLink() {
    if (disabled) return;
    const { start, end, selected } = getSelection();
    const before = value.slice(0, start);
    const after = value.slice(end);

    if (selected.length > 0) {
      const trimmed = selected.trim();
      if (/^https?:\/\/\S+$/i.test(trimmed)) {
        const label = "text";
        const next = `${before}[${label}](${trimmed})${after}`;
        commit(next, start + 1, start + 1 + label.length);
        return;
      }
      const urlPlaceholder = "https://";
      const next = `${before}[${selected}](${urlPlaceholder})${after}`;
      const urlStart = start + 1 + selected.length + 2;
      commit(next, urlStart, urlStart + urlPlaceholder.length);
      return;
    }

    const label = "text";
    const next = `${before}[${label}](https://)${after}`;
    commit(next, start + 1, start + 1 + label.length);
  }

  function applyLinePrefix(linePrefix: string) {
    if (disabled) return;
    const { start, end, selected } = getSelection();
    const lineStart = start === 0 ? 0 : value.lastIndexOf("\n", start - 1) + 1;

    if (selected.length > 0) {
      const block = value.slice(lineStart, end);
      const lines = block.split("\n");
      const allPrefixed = lines.every((line) => line.startsWith(linePrefix));
      const updated = lines
        .map((line) => (allPrefixed ? line.slice(linePrefix.length) : `${linePrefix}${line}`))
        .join("\n");
      const next = `${value.slice(0, lineStart)}${updated}${value.slice(end)}`;
      commit(next, lineStart, lineStart + updated.length);
      return;
    }

    const lineEndIdx = value.indexOf("\n", start);
    const lineEnd = lineEndIdx === -1 ? value.length : lineEndIdx;
    const currentLine = value.slice(lineStart, lineEnd);

    if (currentLine.startsWith(linePrefix)) {
      const next = `${value.slice(0, lineStart)}${currentLine.slice(linePrefix.length)}${value.slice(lineEnd)}`;
      const nextPos = Math.max(lineStart, start - linePrefix.length);
      commit(next, nextPos, nextPos);
      return;
    }

    const next = `${value.slice(0, lineStart)}${linePrefix}${value.slice(lineStart)}`;
    const nextPos = start + linePrefix.length;
    commit(next, nextPos, nextPos);
  }

  return (
    <div className="fmt-toolbar" role="toolbar" aria-label="Text formatting">
      <button
        type="button"
        className="fmt-btn"
        title="Bold (⌘B)"
        aria-label="Bold"
        disabled={disabled}
        onMouseDown={(e) => e.preventDefault()}
        onClick={() => applyWrap("**", "**", "bold")}
      >
        <Bold size={13} />
      </button>
      <button
        type="button"
        className="fmt-btn"
        title="Italic (⌘I)"
        aria-label="Italic"
        disabled={disabled}
        onMouseDown={(e) => e.preventDefault()}
        onClick={() => applyWrap("_", "_", "italic")}
      >
        <Italic size={13} />
      </button>
      <button
        type="button"
        className="fmt-btn"
        title="Strikethrough (⌘⇧X)"
        aria-label="Strikethrough"
        disabled={disabled}
        onMouseDown={(e) => e.preventDefault()}
        onClick={() => applyWrap("~~", "~~", "strike")}
      >
        <Strikethrough size={13} />
      </button>

      <span className="fmt-sep" aria-hidden="true" />

      <button
        type="button"
        className="fmt-btn"
        title="Inline code (⌘⇧C)"
        aria-label="Inline code"
        disabled={disabled}
        onMouseDown={(e) => e.preventDefault()}
        onClick={() => applyWrap("`", "`", "code")}
      >
        <Code size={13} />
      </button>
      <button
        type="button"
        className="fmt-btn"
        title="Code block"
        aria-label="Code block"
        disabled={disabled}
        onMouseDown={(e) => e.preventDefault()}
        onClick={applyCodeBlock}
      >
        <SquareCode size={13} />
      </button>

      <span className="fmt-sep" aria-hidden="true" />

      <button
        type="button"
        className="fmt-btn"
        title="Link"
        aria-label="Link"
        disabled={disabled}
        onMouseDown={(e) => e.preventDefault()}
        onClick={applyLink}
      >
        <Link size={13} />
      </button>
      <button
        type="button"
        className="fmt-btn"
        title="Bulleted list"
        aria-label="Bulleted list"
        disabled={disabled}
        onMouseDown={(e) => e.preventDefault()}
        onClick={() => applyLinePrefix("- ")}
      >
        <List size={13} />
      </button>
      <button
        type="button"
        className="fmt-btn"
        title="Blockquote"
        aria-label="Blockquote"
        disabled={disabled}
        onMouseDown={(e) => e.preventDefault()}
        onClick={() => applyLinePrefix("> ")}
      >
        <Quote size={13} />
      </button>
    </div>
  );
}
