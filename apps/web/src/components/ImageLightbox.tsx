import { useEffect, useState } from "react";
import {
  ChevronLeft,
  ChevronRight,
  Download,
  ExternalLink,
  RotateCcw,
  X,
  ZoomIn,
  ZoomOut,
} from "lucide-react";

export interface LightboxImage {
  id: string;
  url: string;
  filename: string;
  byte_size?: number;
  width?: number;
  height?: number;
  uploaderName?: string;
}

interface ImageLightboxProps {
  images: LightboxImage[];
  initialIndex: number;
  onClose: () => void;
}

function formatBytes(bytes?: number): string {
  if (!bytes || bytes <= 0) return "";
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

export function ImageLightbox({ images, initialIndex, onClose }: ImageLightboxProps) {
  const safeInitial = Math.max(0, Math.min(initialIndex, Math.max(0, images.length - 1)));
  const [index, setIndex] = useState(safeInitial);
  const [zoom, setZoom] = useState(1);

  useEffect(() => {
    setIndex(Math.max(0, Math.min(initialIndex, Math.max(0, images.length - 1))));
    setZoom(1);
  }, [initialIndex, images.length]);

  useEffect(() => {
    function onKeyDown(e: KeyboardEvent) {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        onClose();
        return;
      }
      if (images.length > 1 && e.key === "ArrowLeft") {
        e.preventDefault();
        e.stopPropagation();
        setIndex((i) => (i - 1 + images.length) % images.length);
        setZoom(1);
        return;
      }
      if (images.length > 1 && e.key === "ArrowRight") {
        e.preventDefault();
        e.stopPropagation();
        setIndex((i) => (i + 1) % images.length);
        setZoom(1);
        return;
      }
      if (e.key === "+" || e.key === "=") {
        e.preventDefault();
        setZoom((z) => Math.min(3, Math.round((z + 0.5) * 10) / 10));
        return;
      }
      if (e.key === "-") {
        e.preventDefault();
        setZoom((z) => Math.max(1, Math.round((z - 0.5) * 10) / 10));
        return;
      }
      if (e.key === "0") {
        e.preventDefault();
        setZoom(1);
      }
    }
    window.addEventListener("keydown", onKeyDown, true);
    return () => window.removeEventListener("keydown", onKeyDown, true);
  }, [images.length, onClose]);

  const current = images[index];
  if (!current) return null;

  const hasMultiple = images.length > 1;
  const sizeLabel = formatBytes(current.byte_size);
  const dimsLabel = current.width && current.height ? `${current.width}×${current.height}` : "";
  const metaParts = [sizeLabel, dimsLabel, current.uploaderName].filter(Boolean);

  function goPrev() {
    setIndex((i) => (i - 1 + images.length) % images.length);
    setZoom(1);
  }

  function goNext() {
    setIndex((i) => (i + 1) % images.length);
    setZoom(1);
  }

  return (
    <div
      className="lightbox-backdrop"
      role="dialog"
      aria-modal="true"
      aria-label={current.filename}
      onClick={onClose}
    >
      <div className="lightbox-topbar" onClick={(e) => e.stopPropagation()}>
        <div className="lightbox-meta">
          <div className="lightbox-filename" title={current.filename}>
            {current.filename}
          </div>
          <div className="lightbox-submeta">
            {hasMultiple && (
              <span className="lightbox-counter">
                {index + 1} / {images.length}
              </span>
            )}
            {metaParts.length > 0 && <span>{metaParts.join(" · ")}</span>}
          </div>
        </div>

        <div className="lightbox-actions">
          <button
            type="button"
            className="lightbox-btn"
            title="Zoom out (-)"
            disabled={zoom <= 1}
            onClick={() => setZoom((z) => Math.max(1, Math.round((z - 0.5) * 10) / 10))}
          >
            <ZoomOut size={16} />
          </button>
          <button
            type="button"
            className="lightbox-btn lightbox-zoom-label"
            title="Reset zoom (0)"
            onClick={() => setZoom(1)}
          >
            {Math.round(zoom * 100)}%
          </button>
          <button
            type="button"
            className="lightbox-btn"
            title="Zoom in (+)"
            disabled={zoom >= 3}
            onClick={() => setZoom((z) => Math.min(3, Math.round((z + 0.5) * 10) / 10))}
          >
            <ZoomIn size={16} />
          </button>
          {zoom > 1 && (
            <button
              type="button"
              className="lightbox-btn"
              title="Reset zoom"
              onClick={() => setZoom(1)}
            >
              <RotateCcw size={15} />
            </button>
          )}
          <a
            href={current.url}
            download={current.filename}
            target="_blank"
            rel="noreferrer"
            className="lightbox-btn"
            title="Download image"
          >
            <Download size={16} />
          </a>
          <a
            href={current.url}
            target="_blank"
            rel="noreferrer"
            className="lightbox-btn"
            title="Open original in new tab"
          >
            <ExternalLink size={16} />
          </a>
          <button
            type="button"
            className="lightbox-btn lightbox-close-btn"
            title="Close (Esc)"
            aria-label="Close lightbox"
            onClick={onClose}
          >
            <X size={18} />
          </button>
        </div>
      </div>

      <div className="lightbox-stage">
        {hasMultiple && (
          <button
            type="button"
            className="lightbox-nav prev"
            title="Previous image (←)"
            aria-label="Previous image"
            onClick={(e) => {
              e.stopPropagation();
              goPrev();
            }}
          >
            <ChevronLeft size={26} />
          </button>
        )}

        <div
          className={`lightbox-img-wrap ${zoom > 1 ? "zoomed" : ""}`}
          onClick={(e) => e.stopPropagation()}
        >
          <img
            src={current.url}
            alt={current.filename}
            className="lightbox-img"
            style={{ transform: `scale(${zoom})` }}
            onClick={() => setZoom((z) => (z > 1 ? 1 : 2))}
            draggable={false}
          />
        </div>

        {hasMultiple && (
          <button
            type="button"
            className="lightbox-nav next"
            title="Next image (→)"
            aria-label="Next image"
            onClick={(e) => {
              e.stopPropagation();
              goNext();
            }}
          >
            <ChevronRight size={26} />
          </button>
        )}
      </div>

      <div className="lightbox-footer" onClick={(e) => e.stopPropagation()}>
        <span>
          {hasMultiple ? "← / → to cycle images · " : ""}
          Click image to {zoom > 1 ? "reset zoom" : "zoom"} · Esc to close
        </span>
      </div>
    </div>
  );
}
