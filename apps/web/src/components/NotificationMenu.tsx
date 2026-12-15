import { useEffect, useRef } from "react";
import { AtSign, Bell, BellOff, Check, Moon } from "lucide-react";
import type { Channel, ChannelNotifLevel } from "../lib/types";

export interface NotificationMenuProps {
  channel: Channel;
  level: ChannelNotifLevel;
  dndUntil: number;
  nowSec: number;
  notifsEnabled: boolean;
  notifPermission: NotificationPermission | "unsupported";
  onSelectLevel: (level: ChannelNotifLevel) => void;
  onSetDnd: (payload: { dnd_until?: number; minutes?: number }) => void;
  onToggleBrowserNotifs: () => void;
  onClose: () => void;
}

function untilTomorrowUnix(): number {
  const next = new Date();
  next.setDate(next.getDate() + 1);
  next.setHours(9, 0, 0, 0);
  return Math.floor(next.getTime() / 1000);
}

export function formatDndUntil(dndUntil: number): string {
  const d = new Date(dndUntil * 1000);
  const now = new Date();
  const sameDay =
    d.getFullYear() === now.getFullYear() &&
    d.getMonth() === now.getMonth() &&
    d.getDate() === now.getDate();
  const timeStr = d.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
  if (sameDay) {
    return timeStr;
  }
  return `tomorrow ${timeStr}`;
}

export function NotificationMenu({
  channel,
  level,
  dndUntil,
  nowSec,
  notifsEnabled,
  notifPermission,
  onSelectLevel,
  onSetDnd,
  onToggleBrowserNotifs,
  onClose,
}: NotificationMenuProps) {
  const menuRef = useRef<HTMLDivElement | null>(null);
  const isDndActive = dndUntil > nowSec;
  const isDm = channel.kind === "dm" || channel.kind === "group_dm";
  const channelLabel = isDm ? channel.name : `#${channel.name}`;

  useEffect(() => {
    function onMouseDown(e: MouseEvent) {
      if (menuRef.current && !menuRef.current.contains(e.target as Node)) {
        const anchor = menuRef.current.parentElement;
        if (anchor && anchor.contains(e.target as Node)) return;
        onClose();
      }
    }
    function onKeyDown(e: KeyboardEvent) {
      if (e.key === "Escape") {
        e.stopPropagation();
        onClose();
      }
    }
    window.addEventListener("mousedown", onMouseDown);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("mousedown", onMouseDown);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, [onClose]);

  const levelOptions: Array<{
    value: ChannelNotifLevel;
    label: string;
    desc: string;
    icon: typeof Bell;
  }> = [
    {
      value: "all",
      label: "All messages",
      desc: "Notify on every new message",
      icon: Bell,
    },
    {
      value: "mentions",
      label: "Mentions only",
      desc: "Only @mentions, @here, and @channel",
      icon: AtSign,
    },
    {
      value: "muted",
      label: "Muted",
      desc: "Silence alerts and unread badge",
      icon: BellOff,
    },
  ];

  const dndPresets: Array<{
    id: string;
    label: string;
    active: boolean;
    onClick: () => void;
  }> = [
    {
      id: "off",
      label: "Off",
      active: !isDndActive,
      onClick: () => onSetDnd({ dnd_until: 0 }),
    },
    {
      id: "30m",
      label: "30 minutes",
      active: isDndActive && dndUntil - nowSec <= 35 * 60,
      onClick: () => onSetDnd({ minutes: 30 }),
    },
    {
      id: "1h",
      label: "1 hour",
      active: isDndActive && dndUntil - nowSec > 35 * 60 && dndUntil - nowSec <= 75 * 60,
      onClick: () => onSetDnd({ minutes: 60 }),
    },
    {
      id: "tomorrow",
      label: "Until tomorrow",
      active: isDndActive && dndUntil - nowSec > 75 * 60,
      onClick: () => onSetDnd({ dnd_until: untilTomorrowUnix() }),
    },
  ];

  const browserStatusText =
    notifPermission === "unsupported"
      ? "Unsupported"
      : notifPermission === "denied"
        ? "Blocked"
        : notifsEnabled
          ? "On"
          : "Off";

  return (
    <div
      ref={menuRef}
      className="notif-menu"
      role="dialog"
      aria-label={`Notification preferences for ${channelLabel}`}
    >
      <div className="notif-menu-section">
        <div className="notif-menu-label">Notifications for {channelLabel}</div>
        {levelOptions.map((opt) => {
          const Icon = opt.icon;
          const active = level === opt.value;
          return (
            <button
              key={opt.value}
              type="button"
              className={`notif-menu-item ${active ? "active" : ""}`}
              onClick={() => onSelectLevel(opt.value)}
            >
              <span className="notif-menu-icon">
                <Icon size={14} />
              </span>
              <span className="notif-menu-item-text">
                <span className="notif-menu-item-title">{opt.label}</span>
                <span className="notif-menu-item-desc">{opt.desc}</span>
              </span>
              {active && <Check size={14} className="notif-menu-check" />}
            </button>
          );
        })}
      </div>

      <div className="notif-menu-divider" />

      <div className="notif-menu-section">
        <div className="notif-menu-label-row">
          <span className="notif-menu-label" style={{ padding: 0 }}>
            <Moon size={11} style={{ verticalAlign: "-1px", marginRight: 5 }} />
            Do Not Disturb
          </span>
          {isDndActive && (
            <span className="notif-dnd-pill">Until {formatDndUntil(dndUntil)}</span>
          )}
        </div>
        <div className="notif-dnd-grid">
          {dndPresets.map((preset) => (
            <button
              key={preset.id}
              type="button"
              className={`notif-dnd-btn ${preset.active ? "active" : ""}`}
              onClick={preset.onClick}
            >
              {preset.label}
            </button>
          ))}
        </div>
      </div>

      <div className="notif-menu-divider" />

      <div className="notif-menu-section">
        <button
          type="button"
          className="notif-browser-row"
          onClick={onToggleBrowserNotifs}
          disabled={notifPermission === "unsupported"}
        >
          <span className="notif-menu-item-text">
            <span className="notif-menu-item-title">Browser notifications</span>
            <span className="notif-menu-item-desc">
              {notifPermission === "denied"
                ? "Enable in browser site settings"
                : "Desktop alerts when tab is in background"}
            </span>
          </span>
          <span className={`notif-toggle-pill ${notifsEnabled ? "on" : ""}`}>
            {browserStatusText}
          </span>
        </button>
      </div>
    </div>
  );
}
