const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

export function isSameLocalDay(aSec: number, bSec: number): boolean {
  if (!aSec || !bSec) return false;
  const a = new Date(aSec * 1000);
  const b = new Date(bSec * 1000);
  return a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();
}

export function formatTime(unixSec: number): string {
  if (!unixSec) return "";
  return new Date(unixSec * 1000).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
}

export function formatGutterTime(unixSec: number): string {
  if (!unixSec) return "";
  const d = new Date(unixSec * 1000);
  const h = d.getHours() % 12 || 12;
  const m = String(d.getMinutes()).padStart(2, "0");
  return `${h}:${m}`;
}

export function formatDateDivider(unixSec: number, nowSec?: number): string {
  if (!unixSec) return "";
  const d = new Date(unixSec * 1000);
  const now = new Date((nowSec ?? Math.floor(Date.now() / 1000)) * 1000);
  const todayStart = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
  const yesterdayStart = new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1).getTime();
  const msgDayStart = new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();

  if (msgDayStart === todayStart) return "Today";
  if (msgDayStart === yesterdayStart) return "Yesterday";
  if (d.getFullYear() === now.getFullYear()) {
    return `${MONTHS[d.getMonth()]} ${d.getDate()}`;
  }
  return `${MONTHS[d.getMonth()]} ${d.getDate()}, ${d.getFullYear()}`;
}

export function formatDetailedTimestamp(unixSec: number, nowSec?: number): string {
  if (!unixSec) return "";
  const d = new Date(unixSec * 1000);
  const now = new Date((nowSec ?? Math.floor(Date.now() / 1000)) * 1000);
  const todayStart = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
  const yesterdayStart = new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1).getTime();
  const msgDayStart = new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();

  let dayLabel: string;
  if (msgDayStart === todayStart) {
    dayLabel = "Today";
  } else if (msgDayStart === yesterdayStart) {
    dayLabel = "Yesterday";
  } else if (d.getFullYear() === now.getFullYear()) {
    dayLabel = `${MONTHS[d.getMonth()]} ${d.getDate()}`;
  } else {
    dayLabel = `${MONTHS[d.getMonth()]} ${d.getDate()}, ${d.getFullYear()}`;
  }

  const timeWithSeconds = d.toLocaleTimeString([], {
    hour: "numeric",
    minute: "2-digit",
    second: "2-digit",
  });
  return `${dayLabel} at ${timeWithSeconds}`;
}

export function MessageTimestamp({
  unixSec,
  variant = "meta",
  edited = false,
  onClick,
}: {
  unixSec: number;
  variant?: "meta" | "gutter";
  edited?: boolean;
  onClick?: () => void;
}) {
  if (!unixSec) return null;
  const label = variant === "gutter" ? formatGutterTime(unixSec) : formatTime(unixSec);
  const detailed = formatDetailedTimestamp(unixSec);

  const inner = (
    <>
      <span className={variant === "gutter" ? "msg-gutter-time" : "message-time-label"}>
        {label}
        {edited && variant === "meta" ? " (edited)" : ""}
      </span>
      <span className="msg-time-tooltip" role="tooltip">
        {detailed}
      </span>
    </>
  );

  if (onClick) {
    return (
      <button
        type="button"
        className={`msg-time-trigger ${variant === "gutter" ? "gutter" : "meta"}`}
        aria-label={detailed}
        onClick={onClick}
      >
        {inner}
      </button>
    );
  }

  return (
    <span className={`msg-time-trigger ${variant === "gutter" ? "gutter" : "meta"}`} tabIndex={0} aria-label={detailed}>
      {inner}
    </span>
  );
}
