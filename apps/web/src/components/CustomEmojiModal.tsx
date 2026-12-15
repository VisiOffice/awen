import { useEffect, useMemo, useRef, useState, type ChangeEvent, type DragEvent, type FormEvent } from "react";
import { ImagePlus, Search, SmilePlus, Trash2, Upload, X } from "lucide-react";
import type { AwenApi } from "../lib/api";
import type { Actor, CustomEmoji } from "../lib/types";

const MAX_DATA_URL_BYTES = 128 * 1024;
const SHORTCODE_RE = /^[a-z0-9_-]{2,32}$/;

function suggestShortcodeFromFilename(filename: string): string {
  const base = filename.replace(/\.[^.]+$/, "");
  const cleaned = base
    .toLowerCase()
    .replace(/[^a-z0-9_-]+/g, "_")
    .replace(/^[_-]+|[_-]+$/g, "")
    .slice(0, 32);
  return cleaned;
}

function fileToRawDataUrl(file: File): Promise<string> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => {
      if (typeof reader.result === "string") resolve(reader.result);
      else reject(new Error("Failed to read image file"));
    };
    reader.onerror = () => reject(new Error("Failed to read image file"));
    reader.readAsDataURL(file);
  });
}

async function fileToCompactDataUrl(file: File): Promise<string> {
  // Preserve animated GIFs directly if they already fit inside the 128 KB data URI budget.
  if (file.type === "image/gif") {
    const raw = await fileToRawDataUrl(file);
    if (raw.length <= MAX_DATA_URL_BYTES) {
      return raw;
    }
  }

  const objectUrl = URL.createObjectURL(file);
  try {
    const img = await new Promise<HTMLImageElement>((resolve, reject) => {
      const el = new Image();
      el.onload = () => resolve(el);
      el.onerror = () => reject(new Error("Could not decode image file"));
      el.src = objectUrl;
    });

    const maxDims = [128, 96, 64];
    for (const maxDim of maxDims) {
      const scale = Math.min(1, maxDim / Math.max(img.width || 1, img.height || 1));
      const width = Math.max(1, Math.round((img.width || maxDim) * scale));
      const height = Math.max(1, Math.round((img.height || maxDim) * scale));

      const canvas = document.createElement("canvas");
      canvas.width = width;
      canvas.height = height;
      const ctx = canvas.getContext("2d");
      if (!ctx) throw new Error("Canvas is not available in this browser");
      ctx.clearRect(0, 0, width, height);
      ctx.drawImage(img, 0, 0, width, height);

      const webp = canvas.toDataURL("image/webp", 0.86);
      if (webp.startsWith("data:image/webp") && webp.length <= MAX_DATA_URL_BYTES) {
        return webp;
      }
      const png = canvas.toDataURL("image/png");
      if (png.length <= MAX_DATA_URL_BYTES) {
        return png;
      }
    }

    throw new Error("Image is too large even after resizing (must fit within 128 KB)");
  } finally {
    URL.revokeObjectURL(objectUrl);
  }
}

export function CustomEmojiModal({
  api,
  workspaceId,
  workspaceName,
  workspaceRole,
  me,
  actorsById,
  customEmoji,
  onCreated,
  onDeleted,
  onClose,
}: {
  api: AwenApi;
  workspaceId: string;
  workspaceName: string;
  workspaceRole?: string;
  me: Actor | null;
  actorsById: Record<string, Actor>;
  customEmoji: CustomEmoji[];
  onCreated: (emoji: CustomEmoji) => void;
  onDeleted: (shortcode: string) => void;
  onClose: () => void;
}) {
  const [shortcode, setShortcode] = useState("");
  const [file, setFile] = useState<File | null>(null);
  const [previewUrl, setPreviewUrl] = useState("");
  const [filter, setFilter] = useState("");
  const [busy, setBusy] = useState(false);
  const [deletingCode, setDeletingCode] = useState<string | null>(null);
  const [error, setError] = useState("");
  const [dragging, setDragging] = useState(false);
  const fileInputRef = useRef<HTMLInputElement | null>(null);

  useEffect(() => {
    if (!file) {
      setPreviewUrl("");
      return;
    }
    const url = URL.createObjectURL(file);
    setPreviewUrl(url);
    return () => URL.revokeObjectURL(url);
  }, [file]);

  useEffect(() => {
    function onKeyDown(e: KeyboardEvent) {
      if (e.key === "Escape") onClose();
    }
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [onClose]);

  const normalizedShortcode = shortcode.trim().replace(/^:+|:+$/g, "").toLowerCase();
  const isAdminOrOwner =
    workspaceRole === "owner" ||
    workspaceRole === "admin" ||
    (!workspaceRole && me?.kind === "human");

  const filteredList = useMemo(() => {
    const q = filter.trim().toLowerCase().replace(/^:|:$/g, "");
    if (!q) return customEmoji;
    return customEmoji.filter((ce) => ce.shortcode.toLowerCase().includes(q));
  }, [customEmoji, filter]);

  function selectFile(picked: File | null | undefined) {
    if (!picked) return;
    const okType =
      picked.type === "image/png" ||
      picked.type === "image/gif" ||
      picked.type === "image/webp" ||
      picked.type === "image/jpeg";
    if (!okType) {
      setError("Please choose a PNG, GIF, WebP, or JPEG image.");
      return;
    }
    if (picked.size > 2 * 1024 * 1024) {
      setError("Image must be 2 MB or smaller.");
      return;
    }
    setError("");
    setFile(picked);
    if (!shortcode.trim()) {
      setShortcode(suggestShortcodeFromFilename(picked.name));
    }
  }

  function handleFileChange(e: ChangeEvent<HTMLInputElement>) {
    selectFile(e.target.files?.[0]);
    e.target.value = "";
  }

  function handleDrop(e: DragEvent<HTMLDivElement>) {
    e.preventDefault();
    setDragging(false);
    selectFile(e.dataTransfer.files?.[0]);
  }

  async function handleSubmit(e: FormEvent) {
    e.preventDefault();
    setError("");
    if (!file) {
      setError("Select an image file first.");
      return;
    }
    if (!SHORTCODE_RE.test(normalizedShortcode)) {
      setError("Shortcode must be 2–32 lowercase letters, numbers, underscores, or hyphens.");
      return;
    }
    if (customEmoji.some((ce) => ce.shortcode.toLowerCase() === normalizedShortcode)) {
      setError(`:${normalizedShortcode}: already exists in this workspace.`);
      return;
    }

    setBusy(true);
    try {
      // Try S3 presigned upload first; fall back seamlessly to compact canvas-resized data URL
      // when object storage isn't reachable (e.g. local dev without MinIO).
      let created: CustomEmoji | null = null;
      let shouldFallbackToDataUrl = false;

      try {
        const res = await api.createEmoji(workspaceId, {
          shortcode: normalizedShortcode,
          filename: file.name || `${normalizedShortcode}.png`,
          mime_type: file.type || "image/png",
          byte_size: file.size,
        });
        if (res.upload_url) {
          try {
            const put = await fetch(res.upload_url, {
              method: "PUT",
              body: file,
            });
            if (put.ok) {
              created = res.emoji;
            } else {
              await api.deleteEmoji(workspaceId, res.emoji.shortcode).catch(() => {});
              shouldFallbackToDataUrl = true;
            }
          } catch {
            await api.deleteEmoji(workspaceId, res.emoji.shortcode).catch(() => {});
            shouldFallbackToDataUrl = true;
          }
        } else {
          created = res.emoji;
        }
      } catch (err) {
        const msg = err instanceof Error ? err.message : "";
        if (msg.toLowerCase().includes("object storage")) {
          shouldFallbackToDataUrl = true;
        } else {
          throw err;
        }
      }

      if (shouldFallbackToDataUrl) {
        const dataUrl = await fileToCompactDataUrl(file);
        const fallbackRes = await api.createEmoji(workspaceId, {
          shortcode: normalizedShortcode,
          image_url: dataUrl,
        });
        created = fallbackRes.emoji;
      }

      if (created) {
        onCreated(created);
        setShortcode("");
        setFile(null);
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to add custom emoji");
    } finally {
      setBusy(false);
    }
  }

  async function handleDelete(sc: string) {
    setError("");
    setDeletingCode(sc);
    try {
      await api.deleteEmoji(workspaceId, sc);
      onDeleted(sc);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to delete custom emoji");
    } finally {
      setDeletingCode(null);
    }
  }

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <div
        className="modal-card custom-emoji-modal"
        style={{ maxWidth: 560 }}
        onClick={(e) => e.stopPropagation()}
      >
        <div className="modal-header">
          <h3 className="modal-title" style={{ display: "flex", alignItems: "center", gap: 8 }}>
            <SmilePlus size={17} color="var(--accent)" /> Custom Emoji · {workspaceName}
          </h3>
          <button type="button" className="icon-btn" onClick={onClose}>
            <X size={16} />
          </button>
        </div>

        {error && <div className="error-banner">{error}</div>}

        <form onSubmit={handleSubmit} className="custom-emoji-form">
          <input
            ref={fileInputRef}
            type="file"
            accept="image/png,image/gif,image/webp,image/jpeg"
            style={{ display: "none" }}
            onChange={handleFileChange}
          />

          <div
            className={`custom-emoji-dropzone ${dragging ? "dragging" : ""}`}
            onClick={() => fileInputRef.current?.click()}
            onDragOver={(e) => {
              e.preventDefault();
              setDragging(true);
            }}
            onDragLeave={() => setDragging(false)}
            onDrop={handleDrop}
          >
            {previewUrl ? (
              <div className="custom-emoji-preview-row">
                <img src={previewUrl} alt="Emoji preview" className="custom-emoji-preview-lg" />
                <div className="custom-emoji-preview-meta">
                  <div style={{ fontWeight: 600, fontSize: 13 }}>
                    {normalizedShortcode ? `:${normalizedShortcode}:` : file?.name}
                  </div>
                  <div style={{ fontSize: 11.5, color: "var(--text-muted)", display: "flex", alignItems: "center", gap: 6 }}>
                    <span>Inline preview:</span>
                    <img src={previewUrl} alt="" className="inline-custom-emoji" />
                    <span>Click to replace</span>
                  </div>
                </div>
              </div>
            ) : (
              <div className="custom-emoji-dropzone-empty">
                <ImagePlus size={20} color="var(--text-muted)" />
                <div>
                  <div style={{ fontSize: 13, fontWeight: 600 }}>Upload PNG, GIF, or WebP</div>
                  <div style={{ fontSize: 11.5, color: "var(--text-muted)" }}>
                    Square images (128×128) look crispest · Drag &amp; drop or click
                  </div>
                </div>
              </div>
            )}
          </div>

          <div className="custom-emoji-input-row">
            <div className="field" style={{ flex: 1, marginBottom: 0 }}>
              <label>Shortcode</label>
              <div className="custom-emoji-code-wrap">
                <span className="custom-emoji-colon">:</span>
                <input
                  className="custom-emoji-code-input"
                  placeholder="shipit"
                  value={shortcode}
                  onChange={(e) => setShortcode(e.target.value.toLowerCase().replace(/[^a-z0-9_-]/g, ""))}
                  maxLength={32}
                />
                <span className="custom-emoji-colon">:</span>
              </div>
            </div>
            <button
              type="submit"
              className="btn btn-primary"
              style={{ alignSelf: "flex-end", height: 38 }}
              disabled={busy || !file || !normalizedShortcode}
            >
              <Upload size={14} />
              <span>{busy ? "Adding..." : "Add Emoji"}</span>
            </button>
          </div>
        </form>

        <div className="custom-emoji-list-header">
          <span className="emoji-section-label" style={{ padding: 0 }}>
            Workspace Emoji ({customEmoji.length})
          </span>
          {customEmoji.length > 5 && (
            <div className="emoji-search-wrap" style={{ width: 190, marginBottom: 0 }}>
              <Search size={12} color="var(--text-muted)" />
              <input
                className="emoji-search"
                placeholder="Filter shortcodes..."
                value={filter}
                onChange={(e) => setFilter(e.target.value)}
              />
            </div>
          )}
        </div>

        <div className="custom-emoji-list">
          {filteredList.length === 0 ? (
            <div className="custom-emoji-empty">
              {customEmoji.length === 0
                ? "No custom emoji yet. Upload one above and use it anywhere with :shortcode:!"
                : "No custom emoji match that filter."}
            </div>
          ) : (
            filteredList.map((ce) => {
              const creator = actorsById[ce.created_by];
              const canDelete = Boolean(me && (ce.created_by === me.id || isAdminOrOwner));
              return (
                <div key={ce.id} className="custom-emoji-row">
                  <img
                    src={ce.image_url}
                    alt={`:${ce.shortcode}:`}
                    className="custom-emoji-thumb"
                    loading="lazy"
                  />
                  <div className="custom-emoji-row-info">
                    <code className="custom-emoji-shortcode">:{ce.shortcode}:</code>
                    <span className="custom-emoji-creator">
                      Added by {creator ? creator.display_name : ce.created_by}
                    </span>
                  </div>
                  {canDelete && (
                    <button
                      type="button"
                      className="icon-btn btn-danger-ghost"
                      title={`Delete :${ce.shortcode}:`}
                      disabled={deletingCode === ce.shortcode}
                      onClick={() => void handleDelete(ce.shortcode)}
                    >
                      <Trash2 size={14} />
                    </button>
                  )}
                </div>
              );
            })
          )}
        </div>
      </div>
    </div>
  );
}
