import { ExternalLink, Globe, Lock } from "lucide-react";
import type { ExternalThread } from "../lib/types";

export function isSafeExternalUrl(url?: string): boolean {
  if (!url) return false;
  return /^https?:\/\/\S+$/i.test(url.trim());
}

export function formatExternalThreadState(state: ExternalThread["state"]): string {
  switch (state) {
    case "waiting":
      return "Waiting";
    case "active":
      return "Active";
    case "resolved":
      return "Resolved";
    default:
      return state;
  }
}

export function ExternalThreadBadge({ ext }: { ext: ExternalThread }) {
  const stateLabel = formatExternalThreadState(ext.state);
  const safeUrl = isSafeExternalUrl(ext.url) ? ext.url!.trim() : "";

  return (
    <span
      className={`ext-thread-badge state-${ext.state}`}
      title={`${ext.label} (${ext.app} · ${ext.channel}) — ${stateLabel}`}
    >
      <span className="ext-thread-dot" aria-hidden="true" />
      <span className="ext-thread-state">{stateLabel}</span>
      {ext.label && <span className="ext-thread-label">· {ext.label}</span>}
      {safeUrl && (
        <a
          href={safeUrl}
          target="_blank"
          rel="noopener noreferrer"
          className="ext-thread-link"
          title={`Open in ${ext.app}`}
          aria-label={`Open external thread in ${ext.app}`}
          onClick={(e) => e.stopPropagation()}
        >
          <ExternalLink size={11} />
        </a>
      )}
    </span>
  );
}

export function ExternalThreadBanner({
  ext,
  internalMode,
}: {
  ext: ExternalThread;
  internalMode: boolean;
}) {
  const safeUrl = isSafeExternalUrl(ext.url) ? ext.url!.trim() : "";

  if (internalMode) {
    return (
      <div className="ext-thread-banner is-internal" role="status">
        <Lock size={13} className="ext-thread-banner-icon" />
        <span className="ext-thread-banner-text">
          <strong>Internal note</strong> — visible only to your team, not sent to visitor
        </span>
      </div>
    );
  }

  const isResolved = ext.state === "resolved";
  return (
    <div
      className={`ext-thread-banner ${isResolved ? "is-resolved" : `state-${ext.state}`}`}
      role="status"
    >
      <Globe size={13} className="ext-thread-banner-icon" />
      <span className="ext-thread-banner-text">
        {isResolved ? (
          <>
            <strong>Resolved {ext.label}</strong> — replying will reopen and message externally
          </>
        ) : (
          <>
            <strong>External {ext.label}</strong> — replies are sent to the visitor
          </>
        )}
      </span>
      {safeUrl && (
        <a
          href={safeUrl}
          target="_blank"
          rel="noopener noreferrer"
          className="ext-thread-banner-link"
          title={`Open in ${ext.app}`}
        >
          Open <ExternalLink size={11} />
        </a>
      )}
    </div>
  );
}

export function InternalNoteBadge() {
  return (
    <span className="internal-note-badge" title="Internal note — visible only to your team">
      <Lock size={10} />
      <span>Internal note — not sent to visitor</span>
    </span>
  );
}

export function resolveInternalNoteSend(
  trimmedBody: string,
  isExternalThread: boolean,
  internalMode: boolean,
): { body: string; internal: boolean } {
  if (!isExternalThread) {
    return { body: trimmedBody, internal: false };
  }
  if (internalMode) {
    return { body: trimmedBody, internal: true };
  }
  if (trimmedBody.startsWith("//")) {
    return {
      body: trimmedBody.replace(/^\/\/\s*/, ""),
      internal: true,
    };
  }
  return { body: trimmedBody, internal: false };
}
