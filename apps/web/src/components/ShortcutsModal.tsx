import { X } from "lucide-react";

interface ShortcutsModalProps {
  onClose: () => void;
}

function isMacPlatform(): boolean {
  if (typeof navigator === "undefined") return true;
  return /mac|iphone|ipad|ipod/i.test(navigator.platform || navigator.userAgent);
}

interface ShortcutRow {
  label: string;
  keys: string[];
}

interface ShortcutGroup {
  title: string;
  items: ShortcutRow[];
}

export function ShortcutsModal({ onClose }: ShortcutsModalProps) {
  const mac = isMacPlatform();
  const mod = mac ? "⌘" : "Ctrl";
  const alt = mac ? "⌥" : "Alt";
  const shift = mac ? "⇧" : "Shift";

  const groups: ShortcutGroup[] = [
    {
      title: "Navigation",
      items: [
        { label: "Quick Switcher (channels, DMs & people)", keys: [mod, "K"] },
        { label: "Open Direct Messages switcher", keys: [mod, shift, "K"] },
        { label: "Open Threads inbox", keys: [mod, shift, "T"] },
        { label: "Search messages & Sync transcripts", keys: [mod, "G"] },
        { label: "Previous / Next channel", keys: [alt, "↑ / ↓"] },
        { label: "Previous / Next unread channel", keys: [alt, shift, "↑ / ↓"] },
        { label: "Switch workspace 1–9", keys: [alt, "1–9"] },
        { label: "Toggle sidebar", keys: [mod, shift, "D"] },
      ],
    },
    {
      title: "Messages & Unreads",
      items: [
        { label: "Close panel or mark channel read", keys: ["Esc"] },
        { label: "Mark all channels read", keys: [shift, "Esc"] },
        { label: "Edit your last message (empty composer)", keys: ["↑"] },
        { label: "Attach / upload file", keys: [mod, "U"] },
        { label: "New line in composer", keys: [shift, "Enter"] },
      ],
    },
    {
      title: "Formatting",
      items: [
        { label: "Bold selection", keys: [mod, "B"] },
        { label: "Italic selection", keys: [mod, "I"] },
        { label: "Strikethrough selection", keys: [mod, shift, "X"] },
        { label: "Inline code selection", keys: [mod, shift, "C"] },
      ],
    },
    {
      title: "Live Syncs & Help",
      items: [
        { label: "Start, join, or leave Live Sync", keys: [mod, shift, "H"] },
        { label: "Toggle microphone mute in Sync", keys: [mod, shift, "Space"] },
        { label: "Keyboard shortcuts cheat sheet", keys: ["?", "or", `${mod} /`] },
      ],
    },
  ];

  return (
    <div className="modal-backdrop" onClick={onClose}>
      <div className="modal shortcuts-modal" onClick={(e) => e.stopPropagation()}>
        <div className="modal-header">
          <span className="modal-title">Keyboard Shortcuts</span>
          <button type="button" className="icon-btn" onClick={onClose} title="Close (Esc)">
            <X size={16} />
          </button>
        </div>
        <div className="shortcuts-grid">
          {groups.map((group) => (
            <div key={group.title} className="shortcuts-group">
              <div className="shortcuts-group-title">{group.title}</div>
              {group.items.map((item) => (
                <div key={item.label} className="shortcut-row">
                  <span className="shortcut-label">{item.label}</span>
                  <span className="shortcut-keys">
                    {item.keys.map((k, idx) =>
                      k === "or" ? (
                        <span key={`${k}-${idx}`} style={{ fontSize: 11, color: "var(--text-muted)", padding: "0 2px" }}>
                          or
                        </span>
                      ) : (
                        <kbd key={`${k}-${idx}`} className="kbd">
                          {k}
                        </kbd>
                      ),
                    )}
                  </span>
                </div>
              ))}
            </div>
          ))}
        </div>
      </div>
    </div>
  );
}
