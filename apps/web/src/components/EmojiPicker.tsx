import { useEffect, useMemo, useRef, useState } from "react";
import { Plus, Search } from "lucide-react";
import type { CustomEmoji } from "../lib/types";
import { renderEmojiGlyph } from "./MarkdownBody";

interface EmojiEntry {
  e: string;
  n: string;
  cat: "smileys" | "gestures" | "work" | "symbols";
}

const EMOJI_CATALOG: EmojiEntry[] = [
  // Smileys & People
  { e: "😀", n: "grinning happy smile", cat: "smileys" },
  { e: "😄", n: "smile joy happy", cat: "smileys" },
  { e: "😂", n: "joy laugh lol tears", cat: "smileys" },
  { e: "🤣", n: "rofl laugh funny", cat: "smileys" },
  { e: "😊", n: "blush warm smile", cat: "smileys" },
  { e: "😉", n: "wink", cat: "smileys" },
  { e: "😍", n: "heart eyes love", cat: "smileys" },
  { e: "🥰", n: "hearts love smiling", cat: "smileys" },
  { e: "😎", n: "cool sunglasses", cat: "smileys" },
  { e: "🤩", n: "star struck amazed", cat: "smileys" },
  { e: "🤔", n: "thinking hmm curious", cat: "smileys" },
  { e: "🤨", n: "raised eyebrow skeptical", cat: "smileys" },
  { e: "😐", n: "neutral meh", cat: "smileys" },
  { e: "🙄", n: "eye roll", cat: "smileys" },
  { e: "😬", n: "grimace awkward", cat: "smileys" },
  { e: "😅", n: "sweat smile phew", cat: "smileys" },
  { e: "😮", n: "open mouth surprised wow", cat: "smileys" },
  { e: "🤯", n: "mind blown exploding", cat: "smileys" },
  { e: "😢", n: "cry sad tear", cat: "smileys" },
  { e: "😭", n: "sob crying", cat: "smileys" },
  { e: "😤", n: "triumph hmph frustrated", cat: "smileys" },
  { e: "😡", n: "angry mad", cat: "smileys" },
  { e: "🥳", n: "party celebrate birthday", cat: "smileys" },
  { e: "😴", n: "sleeping tired zzz", cat: "smileys" },
  { e: "🫠", n: "melting face", cat: "smileys" },
  { e: "🫡", n: "salute yes sir", cat: "smileys" },
  { e: "🫶", n: "heart hands", cat: "smileys" },
  { e: "🤖", n: "robot agent bot ai", cat: "smileys" },

  // Gestures
  { e: "👍", n: "thumbs up yes +1 approve ok", cat: "gestures" },
  { e: "👎", n: "thumbs down no -1", cat: "gestures" },
  { e: "👏", n: "clap applause bravo", cat: "gestures" },
  { e: "🙌", n: "raised hands hooray celebrate", cat: "gestures" },
  { e: "🙏", n: "pray thanks please grateful", cat: "gestures" },
  { e: "🤝", n: "handshake deal agree", cat: "gestures" },
  { e: "👌", n: "ok hand perfect", cat: "gestures" },
  { e: "✌️", n: "peace victory", cat: "gestures" },
  { e: "🤞", n: "crossed fingers luck hope", cat: "gestures" },
  { e: "👋", n: "wave hello hi bye", cat: "gestures" },
  { e: "💪", n: "muscle strong flex", cat: "gestures" },
  { e: "👀", n: "eyes looking watch review", cat: "gestures" },
  { e: "🧠", n: "brain smart idea", cat: "gestures" },
  { e: "🫵", n: "point you", cat: "gestures" },

  // Work & Dev
  { e: "🚀", n: "rocket launch ship deploy fast", cat: "work" },
  { e: "🔥", n: "fire hot lit flame", cat: "work" },
  { e: "✨", n: "sparkles magic clean polish", cat: "work" },
  { e: "🎉", n: "tada party confetti celebrate", cat: "work" },
  { e: "🐛", n: "bug issue defect", cat: "work" },
  { e: "🔧", n: "wrench fix tool", cat: "work" },
  { e: "🛠️", n: "tools build engineering", cat: "work" },
  { e: "⚡", n: "zap lightning fast perf", cat: "work" },
  { e: "💡", n: "bulb idea tip", cat: "work" },
  { e: "📌", n: "pin pushpin important", cat: "work" },
  { e: "📎", n: "paperclip attach file", cat: "work" },
  { e: "📝", n: "memo note docs write", cat: "work" },
  { e: "📊", n: "chart metrics analytics", cat: "work" },
  { e: "🔒", n: "lock secure auth private", cat: "work" },
  { e: "🔑", n: "key token secret", cat: "work" },
  { e: "🧪", n: "test tube experiment qa", cat: "work" },
  { e: "📦", n: "package release build", cat: "work" },
  { e: "🚢", n: "ship deploy release", cat: "work" },
  { e: "☕", n: "coffee break morning", cat: "work" },
  { e: "🎧", n: "headphones sync audio focus", cat: "work" },
  { e: "🎙️", n: "mic microphone sync voice", cat: "work" },

  // Symbols
  { e: "✅", n: "check done complete green yes", cat: "symbols" },
  { e: "❌", n: "x cross cancel no fail", cat: "symbols" },
  { e: "⚠️", n: "warning alert caution", cat: "symbols" },
  { e: "🚨", n: "siren incident urgent alert", cat: "symbols" },
  { e: "❤️", n: "red heart love", cat: "symbols" },
  { e: "💙", n: "blue heart", cat: "symbols" },
  { e: "💜", n: "purple heart", cat: "symbols" },
  { e: "💯", n: "100 hundred perfect", cat: "symbols" },
  { e: "⭐", n: "star favorite", cat: "symbols" },
  { e: "🎯", n: "target bullseye goal", cat: "symbols" },
  { e: "🏁", n: "checkered flag finish done", cat: "symbols" },
  { e: "⏱️", n: "stopwatch timer quick", cat: "symbols" },
  { e: "💬", n: "speech bubble chat comment", cat: "symbols" },
  { e: "🔔", n: "bell notify notification", cat: "symbols" },
  { e: "🔕", n: "mute bell off silent", cat: "symbols" },
  { e: "➕", n: "plus add", cat: "symbols" },
  { e: "➡️", n: "arrow right next", cat: "symbols" },
  { e: "🟢", n: "green circle online live", cat: "symbols" },
  { e: "🟡", n: "yellow circle away pending", cat: "symbols" },
  { e: "🔴", n: "red circle busy blocked", cat: "symbols" },
];

const RECENT_KEY = "awen_recent_emojis_v1";

function loadRecent(): string[] {
  try {
    const raw = localStorage.getItem(RECENT_KEY);
    if (!raw) return ["👍", "🚀", "🔥", "👀", "✅", "🎉", "❤️", "🤔"];
    const arr = JSON.parse(raw);
    return Array.isArray(arr) ? arr.slice(0, 12) : [];
  } catch {
    return ["👍", "🚀", "🔥", "👀", "✅", "🎉"];
  }
}

function saveRecent(emoji: string) {
  try {
    const next = [emoji, ...loadRecent().filter((x) => x !== emoji)].slice(0, 12);
    localStorage.setItem(RECENT_KEY, JSON.stringify(next));
  } catch {
    // ignore storage errors
  }
}

const CATEGORIES: Array<{ id: "all" | "custom" | EmojiEntry["cat"]; label: string }> = [
  { id: "all", label: "All" },
  { id: "custom", label: "Custom" },
  { id: "smileys", label: "Faces" },
  { id: "gestures", label: "Hands" },
  { id: "work", label: "Work" },
  { id: "symbols", label: "Symbols" },
];

export function EmojiPicker({
  onSelect,
  onClose,
  align = "right",
  placement = "below",
  customEmoji = [],
  onOpenManageCustom,
}: {
  onSelect: (emoji: string) => void;
  onClose: () => void;
  align?: "left" | "right";
  placement?: "below" | "above";
  customEmoji?: CustomEmoji[];
  onOpenManageCustom?: () => void;
}) {
  const [query, setQuery] = useState("");
  const [cat, setCat] = useState<"all" | "custom" | EmojiEntry["cat"]>("all");
  const [recent] = useState<string[]>(() => loadRecent());
  const rootRef = useRef<HTMLDivElement | null>(null);

  const customEmojiMap = useMemo(() => {
    const m: Record<string, CustomEmoji> = {};
    for (const ce of customEmoji) m[ce.shortcode.toLowerCase()] = ce;
    return m;
  }, [customEmoji]);

  useEffect(() => {
    function onPointerDown(e: MouseEvent) {
      if (rootRef.current && !rootRef.current.contains(e.target as Node)) {
        onClose();
      }
    }
    function onKeyDown(e: KeyboardEvent) {
      if (e.key === "Escape") onClose();
    }
    window.addEventListener("mousedown", onPointerDown);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("mousedown", onPointerDown);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, [onClose]);

  const filteredCustom = useMemo(() => {
    const q = query.trim().toLowerCase().replace(/^:|:$/g, "");
    if (cat !== "all" && cat !== "custom") return [];
    if (!q) return customEmoji;
    return customEmoji.filter((ce) => ce.shortcode.toLowerCase().includes(q));
  }, [query, cat, customEmoji]);

  const filtered = useMemo(() => {
    if (cat === "custom") return [];
    const q = query.trim().toLowerCase().replace(/^:|:$/g, "");
    return EMOJI_CATALOG.filter((item) => {
      if (cat !== "all" && item.cat !== cat) return false;
      if (!q) return true;
      return item.n.includes(q) || item.e === q;
    });
  }, [query, cat]);

  const visibleRecent = useMemo(() => {
    return recent.filter((e) => {
      if (e.startsWith(":") && e.endsWith(":") && e.length > 2) {
        return Boolean(customEmojiMap[e.slice(1, -1).toLowerCase()]);
      }
      return true;
    });
  }, [recent, customEmojiMap]);

  function pick(emoji: string) {
    saveRecent(emoji);
    onSelect(emoji);
    onClose();
  }

  const visibleCats = customEmoji.length > 0 ? CATEGORIES : CATEGORIES.filter((c) => c.id !== "custom");
  const showCustomSection =
    filteredCustom.length > 0 || (cat === "custom" && !query.trim());

  return (
    <div
      ref={rootRef}
      className={`emoji-picker ${align === "left" ? "align-left" : "align-right"} ${placement === "above" ? "place-above" : ""}`}
      onClick={(e) => e.stopPropagation()}
    >
      <div className="emoji-search-wrap">
        <Search size={13} color="var(--text-muted)" />
        <input
          className="emoji-search"
          autoFocus
          placeholder="Search emoji..."
          value={query}
          onChange={(e) => setQuery(e.target.value)}
        />
        {onOpenManageCustom && (
          <button
            type="button"
            className="emoji-add-custom-btn"
            title="Add or manage custom workspace emoji"
            onClick={() => {
              onClose();
              onOpenManageCustom();
            }}
          >
            <Plus size={11} />
            <span>Custom</span>
          </button>
        )}
      </div>

      {!query.trim() && (
        <div className="emoji-cats">
          {visibleCats.map((c) => (
            <button
              key={c.id}
              type="button"
              className={`emoji-cat-btn ${cat === c.id ? "active" : ""}`}
              onClick={() => setCat(c.id)}
            >
              {c.label}
            </button>
          ))}
        </div>
      )}

      <div className="emoji-scroll">
        {showCustomSection && (
          <>
            <div className="emoji-section-label">Custom</div>
            {filteredCustom.length > 0 ? (
              <div className="emoji-grid">
                {filteredCustom.map((ce) => (
                  <button
                    key={`c-${ce.id}`}
                    type="button"
                    className="emoji-cell"
                    title={`:${ce.shortcode}:`}
                    onClick={() => pick(`:${ce.shortcode}:`)}
                  >
                    <img
                      src={ce.image_url}
                      alt={`:${ce.shortcode}:`}
                      className="picker-custom-emoji"
                      loading="lazy"
                    />
                  </button>
                ))}
              </div>
            ) : (
              <div style={{ padding: "8px 4px", fontSize: 12, color: "var(--text-muted)" }}>
                No custom emoji yet.
              </div>
            )}
          </>
        )}

        {!query.trim() && cat === "all" && visibleRecent.length > 0 && (
          <>
            <div className="emoji-section-label">Recent</div>
            <div className="emoji-grid">
              {visibleRecent.map((e) => (
                <button key={`r-${e}`} type="button" className="emoji-cell" title={e} onClick={() => pick(e)}>
                  {renderEmojiGlyph(e, customEmojiMap, "picker-custom-emoji")}
                </button>
              ))}
            </div>
            <div className="emoji-section-label">All</div>
          </>
        )}

        {filtered.length > 0 && (
          <div className="emoji-grid">
            {filtered.map((item) => (
              <button
                key={`${item.cat}-${item.e}`}
                type="button"
                className="emoji-cell"
                title={item.n.split(" ")[0]}
                onClick={() => pick(item.e)}
              >
                {item.e}
              </button>
            ))}
          </div>
        )}

        {filtered.length === 0 && filteredCustom.length === 0 && (
          <div style={{ padding: 12, fontSize: 12, color: "var(--text-muted)", textAlign: "center" }}>
            No matching emoji
          </div>
        )}
      </div>
    </div>
  );
}
