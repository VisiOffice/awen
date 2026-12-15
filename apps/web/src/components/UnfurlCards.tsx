import { useState } from "react";
import { ExternalLink, Globe, X } from "lucide-react";
import type { LinkUnfurl } from "../lib/types";

interface UnfurlCardsProps {
  unfurls?: LinkUnfurl[];
  onDismiss?: () => void | Promise<void>;
}

function getHostname(url: string): string {
  try {
    return new URL(url).hostname.replace(/^www\./, "");
  } catch {
    return "";
  }
}

export function UnfurlCards({ unfurls, onDismiss }: UnfurlCardsProps) {
  const [brokenImages, setBrokenImages] = useState<Record<string, boolean>>({});
  const [dismissing, setDismissing] = useState(false);

  if (!unfurls || unfurls.length === 0) return null;

  async function handleDismiss() {
    if (!onDismiss || dismissing) return;
    setDismissing(true);
    try {
      await onDismiss();
    } finally {
      setDismissing(false);
    }
  }

  return (
    <div className="unfurl-list">
      {unfurls.map((u, idx) => {
        const siteLabel = u.site_name?.trim() || getHostname(u.url);
        const showThumb = Boolean(u.image_url && !brokenImages[u.image_url]);
        return (
          <div key={`${u.url}-${idx}`} className="unfurl-card">
            <div className="unfurl-card-main">
              {siteLabel && (
                <div className="unfurl-site">
                  <Globe size={11} />
                  <span>{siteLabel}</span>
                </div>
              )}
              <a
                href={u.url}
                target="_blank"
                rel="noreferrer"
                className="unfurl-title"
                title={u.url}
              >
                <span>{u.title?.trim() || u.url}</span>
                <ExternalLink size={11} className="unfurl-title-icon" />
              </a>
              {u.description && <p className="unfurl-desc">{u.description}</p>}
            </div>

            {showThumb && u.image_url && (
              <a
                href={u.url}
                target="_blank"
                rel="noreferrer"
                className="unfurl-thumb-wrap"
                tabIndex={-1}
              >
                <img
                  src={u.image_url}
                  alt={u.title || siteLabel || "Link preview"}
                  className="unfurl-thumb"
                  loading="lazy"
                  onError={() =>
                    setBrokenImages((prev) => ({
                      ...prev,
                      [u.image_url!]: true,
                    }))
                  }
                />
              </a>
            )}

            {onDismiss && (
              <button
                type="button"
                className="unfurl-dismiss-btn"
                title="Remove link preview"
                aria-label="Remove link preview"
                disabled={dismissing}
                onClick={() => void handleDismiss()}
              >
                <X size={13} />
              </button>
            )}
          </div>
        );
      })}
    </div>
  );
}
