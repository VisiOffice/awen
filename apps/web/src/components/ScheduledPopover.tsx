import { useEffect, useRef, useState } from "react";
import { Bell, CalendarClock, Clock, Send, Trash2, X } from "lucide-react";
import { formatScheduleTime } from "../lib/slash";
import type { Channel, Reminder, ScheduledMessage } from "../lib/types";

interface ScheduledPopoverProps {
  open: boolean;
  onToggle: () => void;
  onClose: () => void;
  disabled: boolean;
  hasDraft: boolean;
  draftPreview: string;
  channelName: string;
  scheduledMessages: ScheduledMessage[];
  reminders: Reminder[];
  channelsById: Record<string, Channel>;
  onScheduleMessage: (sendAtUnix: number) => Promise<void>;
  onCancelScheduled: (id: string) => Promise<void>;
  onCancelReminder: (id: string) => Promise<void>;
}

function toDatetimeLocalValue(date: Date): string {
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}T${pad(date.getHours())}:${pad(date.getMinutes())}`;
}

function getTomorrowAt9amUnix(): number {
  const d = new Date();
  d.setDate(d.getDate() + 1);
  d.setHours(9, 0, 0, 0);
  return Math.floor(d.getTime() / 1000);
}

export function ScheduledPopover({
  open,
  onToggle,
  onClose,
  disabled,
  hasDraft,
  draftPreview,
  channelName,
  scheduledMessages,
  reminders,
  channelsById,
  onScheduleMessage,
  onCancelScheduled,
  onCancelReminder,
}: ScheduledPopoverProps) {
  const anchorRef = useRef<HTMLDivElement | null>(null);
  const totalPending = scheduledMessages.length + reminders.length;
  const [tab, setTab] = useState<"schedule" | "pending">("schedule");
  const [customValue, setCustomValue] = useState("");
  const [busyId, setBusyId] = useState<string | null>(null);
  const [scheduling, setScheduling] = useState(false);
  const [error, setError] = useState<string | null>(null);

  // Reset tab & default custom date/time whenever the popover opens.
  useEffect(() => {
    if (!open) return;
    setError(null);
    setTab(!hasDraft && totalPending > 0 ? "pending" : "schedule");
    const defaultCustom = new Date(Date.now() + 30 * 60 * 1000);
    defaultCustom.setSeconds(0, 0);
    setCustomValue(toDatetimeLocalValue(defaultCustom));
  }, [open, hasDraft, totalPending]);

  useEffect(() => {
    if (!open) return;
    function onDocMouseDown(e: MouseEvent) {
      if (anchorRef.current && !anchorRef.current.contains(e.target as Node)) {
        onClose();
      }
    }
    function onDocKeyDown(e: KeyboardEvent) {
      if (e.key === "Escape") {
        onClose();
      }
    }
    document.addEventListener("mousedown", onDocMouseDown);
    document.addEventListener("keydown", onDocKeyDown);
    return () => {
      document.removeEventListener("mousedown", onDocMouseDown);
      document.removeEventListener("keydown", onDocKeyDown);
    };
  }, [open, onClose]);

  const nowUnix = Math.floor(Date.now() / 1000);
  const presets = [
    {
      label: "In 15 minutes",
      sendAt: nowUnix + 15 * 60,
    },
    {
      label: "In 1 hour",
      sendAt: nowUnix + 60 * 60,
    },
    {
      label: "Tomorrow 9:00 AM",
      sendAt: getTomorrowAt9amUnix(),
    },
  ];

  async function handleSchedule(sendAtUnix: number) {
    if (!hasDraft) {
      setError("Type a message in the composer first.");
      return;
    }
    if (sendAtUnix <= Math.floor(Date.now() / 1000)) {
      setError("Choose a time in the future.");
      return;
    }
    setError(null);
    setScheduling(true);
    try {
      await onScheduleMessage(sendAtUnix);
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to schedule message");
    } finally {
      setScheduling(false);
    }
  }

  async function handleCustomSubmit() {
    if (!customValue) {
      setError("Pick a date and time.");
      return;
    }
    const parsed = new Date(customValue);
    if (Number.isNaN(parsed.getTime())) {
      setError("Invalid date/time.");
      return;
    }
    await handleSchedule(Math.floor(parsed.getTime() / 1000));
  }

  async function handleCancelScheduledItem(id: string) {
    setBusyId(id);
    setError(null);
    try {
      await onCancelScheduled(id);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to cancel scheduled message");
    } finally {
      setBusyId(null);
    }
  }

  async function handleCancelReminderItem(id: string) {
    setBusyId(id);
    setError(null);
    try {
      await onCancelReminder(id);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Failed to cancel reminder");
    } finally {
      setBusyId(null);
    }
  }

  return (
    <div className="scheduled-anchor" ref={anchorRef}>
      <button
        type="button"
        className={`icon-btn scheduled-trigger ${open ? "active" : ""}`}
        title={
          totalPending > 0
            ? `Schedule for later (${totalPending} pending)`
            : "Schedule message for later & view reminders"
        }
        disabled={disabled}
        onClick={onToggle}
      >
        <Clock size={15} />
        {totalPending > 0 && <span className="scheduled-badge">{totalPending > 9 ? "9+" : totalPending}</span>}
      </button>

      {open && (
        <div className="scheduled-popover" role="dialog" aria-label="Schedule message and reminders">
          <div className="scheduled-popover-head">
            <div className="scheduled-tabs" role="tablist">
              <button
                type="button"
                role="tab"
                aria-selected={tab === "schedule"}
                className={`scheduled-tab ${tab === "schedule" ? "active" : ""}`}
                onClick={() => setTab("schedule")}
              >
                <CalendarClock size={13} />
                <span>Schedule</span>
              </button>
              <button
                type="button"
                role="tab"
                aria-selected={tab === "pending"}
                className={`scheduled-tab ${tab === "pending" ? "active" : ""}`}
                onClick={() => setTab("pending")}
              >
                <Clock size={13} />
                <span>Pending</span>
                {totalPending > 0 && <span className="scheduled-tab-count">{totalPending}</span>}
              </button>
            </div>
            <button
              type="button"
              className="icon-btn"
              style={{ width: 22, height: 22 }}
              onClick={onClose}
              title="Close"
            >
              <X size={13} />
            </button>
          </div>

          {error && <div className="scheduled-error">{error}</div>}

          {tab === "schedule" ? (
            <div className="scheduled-body">
              <div className="scheduled-section-label">Schedule for later</div>
              {hasDraft ? (
                <div className="scheduled-draft-preview">
                  <span className="scheduled-draft-dest">{channelName}</span>
                  <span className="scheduled-draft-text">{draftPreview}</span>
                </div>
              ) : (
                <div className="scheduled-empty-hint">
                  Type a message in the composer to schedule it for later.
                </div>
              )}

              <div className="scheduled-presets">
                {presets.map((p) => (
                  <button
                    key={p.label}
                    type="button"
                    className="scheduled-preset-btn"
                    disabled={!hasDraft || scheduling}
                    onClick={() => void handleSchedule(p.sendAt)}
                  >
                    <span className="scheduled-preset-label">{p.label}</span>
                    <span className="scheduled-preset-time">{formatScheduleTime(p.sendAt)}</span>
                  </button>
                ))}
              </div>

              <div className="scheduled-custom">
                <label className="scheduled-section-label" htmlFor="awen-schedule-custom-dt">
                  Custom date &amp; time
                </label>
                <div className="scheduled-custom-row">
                  <input
                    id="awen-schedule-custom-dt"
                    type="datetime-local"
                    className="scheduled-dt-input"
                    value={customValue}
                    min={toDatetimeLocalValue(new Date(Date.now() + 60 * 1000))}
                    onChange={(e) => setCustomValue(e.target.value)}
                    disabled={scheduling}
                  />
                  <button
                    type="button"
                    className="btn btn-primary btn-sm"
                    disabled={!hasDraft || !customValue || scheduling}
                    onClick={() => void handleCustomSubmit()}
                  >
                    <Send size={12} />
                    <span>Schedule</span>
                  </button>
                </div>
              </div>
            </div>
          ) : (
            <div className="scheduled-body scheduled-list-wrap">
              {totalPending === 0 ? (
                <div className="scheduled-empty-hint">
                  No pending scheduled messages or reminders. Try <code>/remind in 10m check deploy</code>!
                </div>
              ) : (
                <>
                  {scheduledMessages.length > 0 && (
                    <div className="scheduled-group">
                      <div className="scheduled-section-label">
                        Scheduled messages ({scheduledMessages.length})
                      </div>
                      {scheduledMessages.map((sm) => {
                        const ch = channelsById[sm.channel_id];
                        const chLabel = ch ? (ch.kind === "dm" || ch.kind === "group_dm" ? ch.name : `#${ch.name}`) : "channel";
                        return (
                          <div key={sm.id} className="scheduled-item">
                            <div className="scheduled-item-main">
                              <div className="scheduled-item-meta">
                                <span className="scheduled-item-channel">{chLabel}</span>
                                <span className="scheduled-item-time">{formatScheduleTime(sm.send_at)}</span>
                              </div>
                              <div className="scheduled-item-text">{sm.body}</div>
                            </div>
                            <button
                              type="button"
                              className="icon-btn scheduled-cancel-btn"
                              title="Cancel scheduled message"
                              disabled={busyId === sm.id}
                              onClick={() => void handleCancelScheduledItem(sm.id)}
                            >
                              <Trash2 size={13} />
                            </button>
                          </div>
                        );
                      })}
                    </div>
                  )}

                  {reminders.length > 0 && (
                    <div className="scheduled-group">
                      <div className="scheduled-section-label">
                        Reminders ({reminders.length})
                      </div>
                      {reminders.map((rem) => {
                        const ch = rem.channel_id ? channelsById[rem.channel_id] : undefined;
                        const chLabel = ch ? (ch.kind === "dm" || ch.kind === "group_dm" ? ch.name : `#${ch.name}`) : "";
                        return (
                          <div key={rem.id} className="scheduled-item">
                            <div className="scheduled-item-main">
                              <div className="scheduled-item-meta">
                                <span className="scheduled-item-rem-badge">
                                  <Bell size={11} />
                                  <span>{chLabel || "Reminder"}</span>
                                </span>
                                <span className="scheduled-item-time">{formatScheduleTime(rem.remind_at)}</span>
                              </div>
                              <div className="scheduled-item-text">{rem.text}</div>
                            </div>
                            <button
                              type="button"
                              className="icon-btn scheduled-cancel-btn"
                              title="Cancel reminder"
                              disabled={busyId === rem.id}
                              onClick={() => void handleCancelReminderItem(rem.id)}
                            >
                              <Trash2 size={13} />
                            </button>
                          </div>
                        );
                      })}
                    </div>
                  )}
                </>
              )}
            </div>
          )}
        </div>
      )}
    </div>
  );
}
