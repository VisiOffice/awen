import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ClipboardEvent,
  type DragEvent,
  type KeyboardEvent,
} from "react";
import {
  Bell,
  BellOff,
  Bookmark,
  Bot,
  Check,
  ChevronDown,
  ExternalLink,
  FileText,
  Hash,
  HelpCircle,
  Info,
  Lock,
  LogOut,
  MessageCircle,
  MessageSquare,
  PanelLeft,
  Paperclip,
  Pencil,
  Pin,
  Plus,
  Radio,
  Search,
  Send,
  Smile,
  SmilePlus,
  Trash2,
  UserPlus,
  X,
} from "lucide-react";
import { ActivityView } from "./components/ActivityView";
import { AuthScreen } from "./components/AuthScreen";
import { ChannelDetailsDrawer, type ChannelDetailsTab } from "./components/ChannelDetailsDrawer";
import { EmojiPicker } from "./components/EmojiPicker";
import { JamPanel } from "./components/JamPanel";
import { LaterView } from "./components/LaterView";
import { MarkdownBody } from "./components/MarkdownBody";
import {
  AddMemberModal,
  CreateChannelModal,
  SearchModal,
  SpawnAgentModal,
  type SearchHitSelection,
} from "./components/Modals";
import { QuickSwitcherModal, type QuickSwitcherMode } from "./components/QuickSwitcherModal";
import { ShortcutsModal } from "./components/ShortcutsModal";
import { ThreadPanel } from "./components/ThreadPanel";
import { ThreadsView } from "./components/ThreadsView";
import { AwenApi } from "./lib/api";
import {
  channelDraftKey,
  clearDraftEntry,
  getDraftText,
  loadDrafts,
  persistDrafts,
  pruneBlankDrafts,
  setDraftEntry,
  threadDraftKey,
  type DraftMap,
} from "./lib/drafts";
import type {
  ActivityItem,
  Actor,
  Attachment,
  AuthSessionResponse,
  AwenEvent,
  BookmarkItem,
  Channel,
  ChannelPin,
  Jam,
  JamJoinResponse,
  JamTranscript,
  Message,
  Reaction,
  SessionConfig,
  ThreadSummary,
  Workspace,
  WsServerFrame,
} from "./lib/types";
import { AwenSocket, type WsStatus } from "./lib/ws";
import {
  SLASH_COMMANDS,
  findComposerToken,
  matchSlashAutocomplete,
  parseSlashCommand,
  type SlashCommandDef,
} from "./lib/slash";

const SESSION_KEY = "awen_web_session_v1";
const MUTED_KEY = "awen_muted_channels_v1";
const NOTIFS_KEY = "awen_desktop_notifs_v1";
const QUICK_REACTIONS = ["👍", "🚀", "🔥", "👀", "✅"];

function formatActorStatus(actor?: Pick<Actor, "status_emoji" | "status_text"> | null): string {
  if (!actor) return "";
  return [actor.status_emoji?.trim(), actor.status_text?.trim()].filter(Boolean).join(" ");
}

function parseStatusArgs(raw: string): { statusText: string; statusEmoji: string } {
  const trimmed = raw.trim();
  if (!trimmed || trimmed.toLowerCase() === "clear") {
    return { statusText: "", statusEmoji: "" };
  }
  const match = /^(\p{Extended_Pictographic}(?:\uFE0F|\u200D\p{Extended_Pictographic})*)\s*(.*)$/u.exec(trimmed);
  if (match) {
    return {
      statusEmoji: match[1].slice(0, 80),
      statusText: match[2].trim().slice(0, 80),
    };
  }
  return { statusText: trimmed.slice(0, 80), statusEmoji: "" };
}

function getDmPeerIds(ch: Channel, meId?: string): string[] {
  if (!ch.dm_key || !ch.dm_key.startsWith("dm:")) return [];
  const all = ch.dm_key.slice(3).split(",").filter(Boolean);
  const peers = all.filter((id) => id !== meId);
  return peers.length > 0 ? peers : all;
}

function loadStringArray(key: string): string[] {
  try {
    const raw = localStorage.getItem(key);
    if (!raw) return [];
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed.filter((x): x is string => typeof x === "string") : [];
  } catch {
    return [];
  }
}

function loadLocalSession(): SessionConfig | null {
  try {
    const raw = localStorage.getItem(SESSION_KEY);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as Partial<SessionConfig>;
    if (parsed && typeof parsed.token === "string" && parsed.token) {
      return { serverUrl: parsed.serverUrl || "", token: parsed.token, mode: "token" };
    }
  } catch {
    // ignore corrupt storage
  }
  return null;
}

function parseUrlPath(): { orgSlug: string; channelName: string } {
  const parts = window.location.pathname.split("/").filter(Boolean);
  if (parts.length === 0) return { orgSlug: "", channelName: "" };
  const orgSlug = decodeURIComponent(parts[0]);
  const channelName = parts[1] === "c" && parts[2] ? decodeURIComponent(parts[2]) : "";
  return { orgSlug, channelName };
}

function formatTime(unixSec: number): string {
  if (!unixSec) return "";
  return new Date(unixSec * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
}

function formatBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

function formatRelativeTime(unixSec?: number): string {
  if (!unixSec) return "";
  const diff = Math.max(0, Math.floor(Date.now() / 1000) - unixSec);
  if (diff < 60) return "just now";
  if (diff < 3600) return `${Math.floor(diff / 60)}m ago`;
  if (diff < 86400) return `${Math.floor(diff / 3600)}h ago`;
  return `${Math.floor(diff / 86400)}d ago`;
}

export function App() {
  const [authProbe, setAuthProbe] = useState<AuthSessionResponse | null>(null);
  const [probing, setProbing] = useState(true);
  const [session, setSession] = useState<SessionConfig | null>(null);
  const [wsStatus, setWsStatus] = useState<WsStatus>("disconnected");
  const [me, setMe] = useState<Actor | null>(null);
  const [workspaces, setWorkspaces] = useState<Workspace[]>([]);
  const [activeWorkspaceId, setActiveWorkspaceId] = useState<string>("");
  const [actors, setActors] = useState<Actor[]>([]);
  const [onlineActorIds, setOnlineActorIds] = useState<Set<string>>(() => new Set());
  const [channels, setChannels] = useState<Channel[]>([]);
  const [activeChannelId, setActiveChannelId] = useState<string>("");
  const [messagesByChannel, setMessagesByChannel] = useState<Record<string, Message[]>>({});
  const [hasMoreByChannel, setHasMoreByChannel] = useState<Record<string, boolean>>({});
  const [loadingOlder, setLoadingOlder] = useState(false);
  const [highlightedMsgId, setHighlightedMsgId] = useState<string | null>(null);
  const [reactionsByMsg, setReactionsByMsg] = useState<Record<string, Reaction[]>>({});
  const [unreadByChannel, setUnreadByChannel] = useState<Record<string, number>>({});
  const [typingByChannel, setTypingByChannel] = useState<Record<string, Record<string, number>>>({});
  const [activeJamByChannel, setActiveJamByChannel] = useState<Record<string, Jam | null>>({});

  // Right drawer & global Threads view state
  const [openThreadId, setOpenThreadId] = useState<string | null>(null);
  const [threadReplies, setThreadReplies] = useState<Message[]>([]);
  const [detailsTab, setDetailsTab] = useState<ChannelDetailsTab | null>(null);
  const [pinsByChannel, setPinsByChannel] = useState<Record<string, ChannelPin[]>>({});
  const [membersRefreshTick, setMembersRefreshTick] = useState(0);
  const [filesRefreshTick, setFilesRefreshTick] = useState(0);
  const [mainView, setMainView] = useState<"channel" | "threads" | "activity" | "later">("channel");
  const [threadsList, setThreadsList] = useState<ThreadSummary[]>([]);
  const [threadsLoading, setThreadsLoading] = useState(false);
  const [activityItems, setActivityItems] = useState<ActivityItem[]>([]);
  const [activityLoading, setActivityLoading] = useState(false);
  const [bookmarks, setBookmarks] = useState<BookmarkItem[]>([]);
  const [bookmarksLoading, setBookmarksLoading] = useState(false);
  const [joinedJam, setJoinedJam] = useState<JamJoinResponse | null>(null);
  const [jamTranscripts, setJamTranscripts] = useState<JamTranscript[]>([]);

  // Composer, inline editing & modals
  const [drafts, setDrafts] = useState<DraftMap>(() => loadDrafts());
  const [editingMsgId, setEditingMsgId] = useState<string | null>(null);
  const [editingDraft, setEditingDraft] = useState("");
  const [pendingAttachmentsByChannel, setPendingAttachmentsByChannel] = useState<Record<string, Attachment[]>>({});
  const [pendingAttachmentsByThread, setPendingAttachmentsByThread] = useState<Record<string, Attachment[]>>({});
  const [uploading, setUploading] = useState(false);
  const [uploadError, setUploadError] = useState("");
  const [sending, setSending] = useState(false);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const [showNewChannel, setShowNewChannel] = useState(false);
  const [showSpawnAgent, setShowSpawnAgent] = useState(false);
  const [showAddMember, setShowAddMember] = useState(false);
  const [showSearch, setShowSearch] = useState(false);
  const [searchInitialQuery, setSearchInitialQuery] = useState("");
  const [quickSwitcherMode, setQuickSwitcherMode] = useState<QuickSwitcherMode | null>(null);
  const [showShortcuts, setShowShortcuts] = useState(false);
  const [sidebarCollapsed, setSidebarCollapsed] = useState(false);
  const [showWsMenu, setShowWsMenu] = useState(false);
  const wsMenuRef = useRef<HTMLDivElement | null>(null);
  const composerInputRef = useRef<HTMLTextAreaElement | null>(null);
  const [slashIndex, setSlashIndex] = useState(0);
  const [slashDismissed, setSlashDismissed] = useState(false);
  const [composerCaret, setComposerCaret] = useState(0);
  const [tokenIndex, setTokenIndex] = useState(0);
  const [tokenDismissed, setTokenDismissed] = useState(false);
  const [slashNotice, setSlashNotice] = useState<{ kind: "info" | "error" | "help" | "who"; text: string } | null>(
    null,
  );
  const [emojiTarget, setEmojiTarget] = useState<
    { kind: "composer" } | { kind: "message"; messageId: string } | null
  >(null);
  const [mutedChannelIds, setMutedChannelIds] = useState<string[]>(() => loadStringArray(MUTED_KEY));
  const [notifsEnabled, setNotifsEnabled] = useState<boolean>(() => {
    if (typeof Notification === "undefined") return false;
    return Notification.permission === "granted" && localStorage.getItem(NOTIFS_KEY) !== "off";
  });
  const [unreadDividerByChannel, setUnreadDividerByChannel] = useState<Record<string, string>>({});
  const [bootError, setBootError] = useState("");

  const socketRef = useRef<AwenSocket | null>(null);
  const lastTypingSentRef = useRef<number>(0);
  const messagesEndRef = useRef<HTMLDivElement | null>(null);
  const messagesScrollRef = useRef<HTMLDivElement | null>(null);
  const loadingOlderRef = useRef(false);
  const pendingScrollRestoreRef = useRef<{
    channelId: string;
    prevScrollHeight: number;
    prevScrollTop: number;
  } | null>(null);
  const pendingJumpRef = useRef<{ channelId: string; messageId: string; seq?: number } | null>(null);
  const highlightTimerRef = useRef<number | null>(null);
  const prevTimelineRef = useRef<{ channelId: string; lastId: string | null; count: number }>({
    channelId: "",
    lastId: null,
    count: 0,
  });

  // Initial probe of /api/auth/session (detects OIDC cookie session OR local mode).
  useEffect(() => {
    let cancelled = false;
    const probeApi = new AwenApi("", "");
    probeApi
      .getAuthSession()
      .then((res) => {
        if (cancelled) return;
        setAuthProbe(res);
        if (res.signedIn) {
          setSession({ serverUrl: "", token: "", mode: "cookie" });
          if (res.workspaces && res.workspaces.length > 0) {
            setWorkspaces(res.workspaces);
            const { orgSlug } = parseUrlPath();
            const match = res.workspaces.find((w) => w.slug === orgSlug);
            setActiveWorkspaceId(match ? match.id : res.workspaces[0].id);
          }
        } else if (res.authMode === "local") {
          const saved = loadLocalSession();
          if (saved) setSession(saved);
        }
      })
      .catch(() => {
        if (cancelled) return;
        const saved = loadLocalSession();
        if (saved) setSession(saved);
      })
      .finally(() => {
        if (!cancelled) setProbing(false);
      });
    return () => {
      cancelled = true;
    };
  }, []);

  const api = useMemo(
    () => (session ? new AwenApi(session.serverUrl, session.token) : null),
    [session],
  );

  const workspace = useMemo(
    () => workspaces.find((w) => w.id === activeWorkspaceId) ?? workspaces[0] ?? null,
    [workspaces, activeWorkspaceId],
  );

  const actorsById = useMemo(() => {
    const m: Record<string, Actor> = {};
    for (const a of actors) m[a.id] = a;
    return m;
  }, [actors]);

  const channelsById = useMemo(() => {
    const m: Record<string, Channel> = {};
    for (const c of channels) m[c.id] = c;
    return m;
  }, [channels]);

  const knownHandles = useMemo(() => new Set(actors.map((a) => a.handle.toLowerCase())), [actors]);
  const knownChannels = useMemo(
    () => new Set(channels.filter((c) => c.kind === "public" || c.kind === "private").map((c) => c.name.toLowerCase())),
    [channels],
  );
  const mutedSet = useMemo(() => new Set(mutedChannelIds), [mutedChannelIds]);
  const bookmarkedIds = useMemo(() => new Set(bookmarks.map((b) => b.message_id)), [bookmarks]);

  const actorsByIdRef = useRef<Record<string, Actor>>({});
  actorsByIdRef.current = actorsById;
  const channelsByIdRef = useRef<Record<string, Channel>>({});
  channelsByIdRef.current = channelsById;
  const mutedSetRef = useRef<Set<string>>(new Set());
  mutedSetRef.current = mutedSet;
  const notifsEnabledRef = useRef(false);
  notifsEnabledRef.current = notifsEnabled;
  const unreadRef = useRef<Record<string, number>>({});
  unreadRef.current = unreadByChannel;
  const messagesByChannelRef = useRef<Record<string, Message[]>>({});
  messagesByChannelRef.current = messagesByChannel;
  const hasMoreByChannelRef = useRef<Record<string, boolean>>({});
  hasMoreByChannelRef.current = hasMoreByChannel;

  const activeChannel = activeChannelId ? channelsById[activeChannelId] ?? null : null;
  const activeMessages = activeChannelId ? messagesByChannel[activeChannelId] ?? [] : [];
  const activePins = activeChannelId ? pinsByChannel[activeChannelId] ?? [] : [];
  const pinnedMessageIds = useMemo(() => new Set(activePins.map((p) => p.message_id)), [activePins]);
  const activeJamInChannel = activeChannelId ? activeJamByChannel[activeChannelId] ?? null : null;

  const draftsRef = useRef(drafts);
  draftsRef.current = drafts;

  const draft = activeChannelId ? getDraftText(drafts, channelDraftKey(activeChannelId)) : "";
  const pendingAttachments = activeChannelId ? (pendingAttachmentsByChannel[activeChannelId] ?? []) : [];

  const draftChannelIds = useMemo(() => {
    const set = new Set<string>();
    for (const [key, entry] of Object.entries(drafts)) {
      if (key.startsWith("ch:") && entry.text.trim().length > 0) {
        set.add(key.slice(3));
      }
    }
    for (const [cid, list] of Object.entries(pendingAttachmentsByChannel)) {
      if (list.length > 0) {
        set.add(cid);
      }
    }
    return set;
  }, [drafts, pendingAttachmentsByChannel]);

  const setDraftForKey = useCallback((key: string, text: string) => {
    if (!key) return;
    setDrafts((prev) => {
      const next = setDraftEntry(prev, key, text);
      if (next === prev) return prev;
      persistDrafts(next);
      return next;
    });
  }, []);

  const clearDraftForKey = useCallback((key: string) => {
    if (!key) return;
    setDrafts((prev) => {
      const next = clearDraftEntry(prev, key);
      if (next === prev) return prev;
      persistDrafts(next);
      return next;
    });
  }, []);

  const setDraft = useCallback(
    (text: string) => {
      if (!activeChannelId) return;
      setDraftForKey(channelDraftKey(activeChannelId), text);
    },
    [activeChannelId, setDraftForKey],
  );

  const updateThreadPendingAttachments = useCallback(
    (rootId: string, updater: (prev: Attachment[]) => Attachment[]) => {
      if (!rootId) return;
      setPendingAttachmentsByThread((prev) => {
        const cur = prev[rootId] ?? [];
        const next = updater(cur);
        if (next.length === 0) {
          if (!(rootId in prev)) return prev;
          const copy = { ...prev };
          delete copy[rootId];
          return copy;
        }
        return { ...prev, [rootId]: next };
      });
    },
    [],
  );

  useEffect(() => {
    setSlashDismissed(false);
    setTokenDismissed(false);
    setUploadError("");
    setEmojiTarget((cur) => (cur?.kind === "composer" ? null : cur));
    setDrafts((prev) => pruneBlankDrafts(prev));
    const restored = activeChannelId ? getDraftText(draftsRef.current, channelDraftKey(activeChannelId)) : "";
    setComposerCaret(restored.length);
  }, [activeChannelId]);

  useEffect(() => {
    setDrafts((prev) => pruneBlankDrafts(prev));
  }, [openThreadId]);

  const openThreadRoot = useMemo(() => {
    if (!openThreadId) return null;
    return (
      activeMessages.find((m) => m.id === openThreadId) ??
      threadsList.find((t) => t.root.id === openThreadId)?.root ??
      activityItems.find((a) => a.message.id === openThreadId)?.message ??
      bookmarks.find((b) => b.message.id === openThreadId)?.message ??
      null
    );
  }, [openThreadId, activeMessages, threadsList, activityItems, bookmarks]);

  // Sync browser URL path to /<org-slug>/c/<channel-name> (path-based org routing).
  useEffect(() => {
    if (!workspace) return;
    const desired = activeChannel
      ? `/${encodeURIComponent(workspace.slug)}/c/${encodeURIComponent(activeChannel.name)}`
      : `/${encodeURIComponent(workspace.slug)}`;
    if (window.location.pathname !== desired) {
      window.history.replaceState(null, "", desired);
    }
  }, [workspace, activeChannel]);

  // Dynamic browser tab title with unmuted unread count: "(3) #general — Awen"
  useEffect(() => {
    let totalUnread = 0;
    for (const [cid, count] of Object.entries(unreadByChannel)) {
      if (!mutedSet.has(cid) && count > 0) totalUnread += count;
    }
    const chLabel = activeChannel
      ? activeChannel.kind === "dm" || activeChannel.kind === "group_dm"
        ? activeChannel.name
        : `#${activeChannel.name}`
      : workspace?.name ?? "";
    const base = chLabel ? `${chLabel} — Awen` : "Awen";
    document.title = totalUnread > 0 ? `(${totalUnread}) ${base}` : base;
  }, [unreadByChannel, mutedSet, activeChannel, workspace]);

  function toggleChannelMute(channelId: string, forceMute?: boolean): boolean {
    let nextMuted = false;
    setMutedChannelIds((prev) => {
      const exists = prev.includes(channelId);
      nextMuted = forceMute !== undefined ? forceMute : !exists;
      const next = nextMuted ? (exists ? prev : [...prev, channelId]) : prev.filter((id) => id !== channelId);
      try {
        localStorage.setItem(MUTED_KEY, JSON.stringify(next));
      } catch {
        // ignore
      }
      return next;
    });
    return nextMuted;
  }

  async function toggleDesktopNotifications() {
    if (typeof Notification === "undefined") {
      setSlashNotice({ kind: "error", text: "Browser desktop notifications are not supported here." });
      return;
    }
    if (Notification.permission === "denied") {
      setSlashNotice({
        kind: "error",
        text: "Notifications are blocked in your browser site settings for chat.visioffice.app.",
      });
      return;
    }
    if (Notification.permission === "default") {
      const perm = await Notification.requestPermission();
      const on = perm === "granted";
      setNotifsEnabled(on);
      try {
        localStorage.setItem(NOTIFS_KEY, on ? "on" : "off");
      } catch {
        // ignore
      }
      setSlashNotice({
        kind: "info",
        text: on ? "Desktop notifications enabled." : "Desktop notifications not enabled.",
      });
      return;
    }
    const next = !notifsEnabled;
    setNotifsEnabled(next);
    try {
      localStorage.setItem(NOTIFS_KEY, next ? "on" : "off");
    } catch {
      // ignore
    }
    setSlashNotice({
      kind: "info",
      text: next ? "Desktop notifications enabled." : "Desktop notifications paused.",
    });
  }

  const handleSignOut = useCallback(async () => {
    socketRef.current?.close();
    socketRef.current = null;

    if (session?.mode === "cookie" && api) {
      try {
        const res = await api.logout();
        if (res.signout_url && res.signout_url !== "/") {
          window.location.href = res.signout_url;
          return;
        }
      } catch {
        // fall through to local cleanup
      }
    }

    localStorage.removeItem(SESSION_KEY);
    setSession(null);
    setMe(null);
    setWorkspaces([]);
    setActiveWorkspaceId("");
    setActors([]);
    setChannels([]);
    setActiveChannelId("");
    setMessagesByChannel({});
    setHasMoreByChannel({});
    setLoadingOlder(false);
    loadingOlderRef.current = false;
    setHighlightedMsgId(null);
    pendingJumpRef.current = null;
    pendingScrollRestoreRef.current = null;
    setReactionsByMsg({});
    setPinsByChannel({});
    setPendingAttachmentsByChannel({});
    setPendingAttachmentsByThread({});
    setJoinedJam(null);
    setOpenThreadId(null);
    setDetailsTab(null);
    setMainView("channel");
    setActivityItems([]);
    setBookmarks([]);
  }, [session, api]);

  // Global Slack-compatible keyboard shortcuts
  const hotkeyHandlerRef = useRef<(e: globalThis.KeyboardEvent) => void>(() => {});
  useEffect(() => {
    const onKey = (e: globalThis.KeyboardEvent) => hotkeyHandlerRef.current(e);
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);

  // Prune expired typing indicators every 2s
  useEffect(() => {
    const timer = window.setInterval(() => {
      const cutoff = Date.now() - 5000;
      setTypingByChannel((prev) => {
        let changed = false;
        const next: Record<string, Record<string, number>> = {};
        for (const [cid, map] of Object.entries(prev)) {
          const kept: Record<string, number> = {};
          for (const [aid, ts] of Object.entries(map)) {
            if (ts > cutoff) kept[aid] = ts;
            else changed = true;
          }
          if (Object.keys(kept).length > 0) next[cid] = kept;
        }
        return changed ? next : prev;
      });
    }, 2000);
    return () => window.clearInterval(timer);
  }, []);

  // Load active workspace data on session or activeWorkspaceId change
  useEffect(() => {
    if (!api || !session) return;
    let cancelled = false;
    setBootError("");

    async function hydrate() {
      try {
        const identity = await api!.me(activeWorkspaceId || undefined);
        if (cancelled) return;
        setMe(identity.actor);
        const wsList =
          identity.workspaces && identity.workspaces.length > 0 ? identity.workspaces : [identity.workspace];
        setWorkspaces(wsList);
        if (!activeWorkspaceId) {
          const { orgSlug } = parseUrlPath();
          const match = wsList.find((w) => w.slug === orgSlug);
          setActiveWorkspaceId(match ? match.id : identity.workspace.id);
        }

        const wsId = identity.workspace.id;
        const [actorRes, channelRes, bookmarkRes, presenceRes] = await Promise.all([
          api!.listActors(wsId),
          api!.listChannels(wsId),
          api!.listBookmarks(wsId).catch(() => ({ bookmarks: [] })),
          api!.getPresence(wsId).catch(() => ({ online_actor_ids: [] as string[] })),
        ]);
        if (cancelled) return;
        setActors(actorRes.actors ?? []);
        setOnlineActorIds(new Set(presenceRes.online_actor_ids ?? []));
        const chs = channelRes.channels ?? [];
        setChannels(chs);
        setBookmarks(bookmarkRes.bookmarks ?? []);

        // Hydrate server-computed unread counts!
        const unreads: Record<string, number> = {};
        for (const ch of chs) {
          if (ch.unread_count && ch.unread_count > 0) {
            unreads[ch.id] = ch.unread_count;
          }
        }
        setUnreadByChannel(unreads);

        if (chs.length > 0) {
          const { channelName } = parseUrlPath();
          const byUrl = channelName ? chs.find((c) => c.name === channelName) : undefined;
          setActiveChannelId((prev) =>
            prev && chs.some((c) => c.id === prev) ? prev : (byUrl?.id ?? chs[0].id),
          );
        } else {
          setActiveChannelId("");
        }
      } catch (err) {
        if (!cancelled) {
          setBootError(err instanceof Error ? err.message : "Session expired or server unreachable");
        }
      }
    }

    void hydrate();
    return () => {
      cancelled = true;
    };
  }, [api, session, activeWorkspaceId]);

  // Load messages, hydrated reactions, active Jam, and mark-read when activeChannelId changes
  useEffect(() => {
    if (!api || !activeChannelId) return;
    let cancelled = false;
    const priorUnread = unreadRef.current[activeChannelId] ?? 0;
    const pendingJump =
      pendingJumpRef.current?.channelId === activeChannelId ? pendingJumpRef.current : null;

    setUnreadByChannel((prev) => {
      if (!prev[activeChannelId]) return prev;
      const copy = { ...prev };
      delete copy[activeChannelId];
      return copy;
    });

    async function loadChannel() {
      try {
        const jamPromise = api!.getActiveJam(activeChannelId);
        const pinPromise = api!.listChannelPins(activeChannelId).catch(() => ({ pins: [] as ChannelPin[] }));
        let msgs: Message[] = [];
        let hasMore = false;

        if (pendingJump) {
          if (pendingJump.seq && pendingJump.seq > 0) {
            const msgRes = await api!.listMessages(activeChannelId, {
              around_seq: pendingJump.seq,
              limit: 100,
            });
            msgs = msgRes.messages ?? [];
            hasMore = Boolean(msgRes.has_more);
          } else {
            const firstRes = await api!.listMessages(activeChannelId, { limit: 200 });
            msgs = firstRes.messages ?? [];
            hasMore = Boolean(firstRes.has_more);
            let pages = 0;
            while (!msgs.some((m) => m.id === pendingJump.messageId) && hasMore && msgs.length > 0 && pages < 4) {
              if (cancelled) return;
              const olderRes = await api!.listMessages(activeChannelId, {
                before_seq: msgs[0].seq,
                limit: 200,
              });
              const older = olderRes.messages ?? [];
              hasMore = Boolean(olderRes.has_more);
              if (older.length === 0) break;
              const existingIds = new Set(msgs.map((m) => m.id));
              const uniqueOlder = older.filter((m) => !existingIds.has(m.id));
              if (uniqueOlder.length === 0) break;
              msgs = [...uniqueOlder, ...msgs];
              pages += 1;
            }
            if (!msgs.some((m) => m.id === pendingJump.messageId)) {
              if (pendingJumpRef.current?.messageId === pendingJump.messageId) {
                pendingJumpRef.current = null;
              }
            }
          }
        } else {
          const msgRes = await api!.listMessages(activeChannelId, { limit: 50 });
          msgs = msgRes.messages ?? [];
          hasMore = Boolean(msgRes.has_more);
        }

        const [jamRes, pinRes] = await Promise.all([jamPromise, pinPromise]);
        if (cancelled) return;

        if (pendingJump && msgs.some((m) => m.id === pendingJump.messageId)) {
          pendingJumpRef.current = pendingJump;
        }
        setMessagesByChannel((prev) => ({ ...prev, [activeChannelId]: msgs }));
        setPinsByChannel((prev) => ({ ...prev, [activeChannelId]: pinRes.pins ?? [] }));
        setHasMoreByChannel((prev) => ({ ...prev, [activeChannelId]: hasMore }));
        if (priorUnread > 0 && msgs.length > 0) {
          const fromOthers = msgs.filter((m) => m.author_id !== meRef.current?.id);
          const targetIdx = Math.max(0, fromOthers.length - priorUnread);
          const firstUnread = fromOthers[targetIdx];
          if (firstUnread) {
            setUnreadDividerByChannel((prev) => ({ ...prev, [activeChannelId]: firstUnread.id }));
          }
        } else {
          setUnreadDividerByChannel((prev) => {
            if (!prev[activeChannelId]) return prev;
            const copy = { ...prev };
            delete copy[activeChannelId];
            return copy;
          });
        }
        setReactionsByMsg((prev) => {
          const next = { ...prev };
          for (const m of msgs) {
            if (m.reactions) next[m.id] = m.reactions;
          }
          return next;
        });
        setActiveJamByChannel((prev) => ({
          ...prev,
          [activeChannelId]: jamRes.active ? jamRes.jam : null,
        }));
        const lastSeq = msgs.length > 0 ? msgs[msgs.length - 1].seq : 0;
        if (lastSeq > 0) {
          void api!.markRead(activeChannelId, lastSeq).catch(() => {});
        }
      } catch {
        // handled by UI
      }
    }

    void loadChannel();

    return () => {
      cancelled = true;
    };
  }, [api, activeChannelId]);

  const refreshThreads = useCallback(async () => {
    if (!api || !activeWorkspaceId) return;
    setThreadsLoading(true);
    try {
      const res = await api.listThreads(activeWorkspaceId, 30);
      setThreadsList(res.threads ?? []);
    } catch {
      // ignore
    } finally {
      setThreadsLoading(false);
    }
  }, [api, activeWorkspaceId]);

  useEffect(() => {
    if (mainView === "threads") {
      void refreshThreads();
    }
  }, [mainView, refreshThreads]);

  const refreshActivity = useCallback(async () => {
    if (!api || !activeWorkspaceId) return;
    setActivityLoading(true);
    try {
      const res = await api.listActivity(activeWorkspaceId, 50);
      setActivityItems(res.items ?? []);
    } catch {
      // ignore
    } finally {
      setActivityLoading(false);
    }
  }, [api, activeWorkspaceId]);

  useEffect(() => {
    if (mainView === "activity") {
      void refreshActivity();
    }
  }, [mainView, refreshActivity]);

  const refreshBookmarks = useCallback(async () => {
    if (!api || !activeWorkspaceId) return;
    setBookmarksLoading(true);
    try {
      const res = await api.listBookmarks(activeWorkspaceId);
      setBookmarks(res.bookmarks ?? []);
    } catch {
      // ignore
    } finally {
      setBookmarksLoading(false);
    }
  }, [api, activeWorkspaceId]);

  useEffect(() => {
    if (mainView === "later") {
      void refreshBookmarks();
    }
  }, [mainView, refreshBookmarks]);

  // Load thread replies when openThreadId changes
  useEffect(() => {
    if (!api || !activeChannelId || !openThreadId) {
      setThreadReplies([]);
      return;
    }
    let cancelled = false;
    api
      .listMessages(activeChannelId, { thread_root_id: openThreadId, limit: 100 })
      .then((res) => {
        if (cancelled) return;
        const list = res.messages ?? [];
        setThreadReplies(list);
        setReactionsByMsg((prev) => {
          const next = { ...prev };
          for (const m of list) {
            if (m.reactions) next[m.id] = m.reactions;
          }
          return next;
        });
      })
      .catch(() => {
        if (!cancelled) setThreadReplies([]);
      });
    return () => {
      cancelled = true;
    };
  }, [api, activeChannelId, openThreadId]);

  // Load persisted Jam transcripts when joinedJam changes
  useEffect(() => {
    if (!api || !joinedJam) {
      setJamTranscripts([]);
      return;
    }
    let cancelled = false;
    api
      .listJamTranscripts(joinedJam.jam.id)
      .then((res) => {
        if (!cancelled) setJamTranscripts(res.transcripts ?? []);
      })
      .catch(() => {
        if (!cancelled) setJamTranscripts([]);
      });
    return () => {
      cancelled = true;
    };
  }, [api, joinedJam]);

  // Handle incoming WebSocket events
  const activeChannelRef = useRef(activeChannelId);
  activeChannelRef.current = activeChannelId;
  const openThreadRef = useRef(openThreadId);
  openThreadRef.current = openThreadId;
  const joinedJamRef = useRef(joinedJam);
  joinedJamRef.current = joinedJam;
  const meRef = useRef(me);
  meRef.current = me;

  const handleEvent = useCallback(
    (evt: AwenEvent) => {
      let payload: unknown = null;
      try {
        payload = JSON.parse(evt.payload_json);
      } catch {
        return;
      }

      switch (evt.type) {
        case "channel.created": {
          const ch = payload as Channel;
          setChannels((prev) => (prev.some((c) => c.id === ch.id) ? prev : [...prev, ch]));
          socketRef.current?.subscribe([ch.id]);
          break;
        }

        case "channel.updated": {
          const ch = payload as Channel;
          if (ch.archived_at && ch.archived_at > 0) {
            setChannels((prev) => {
              const remaining = prev.filter((c) => c.id !== ch.id);
              if (activeChannelRef.current === ch.id) {
                const fallback = remaining.find((c) => c.name === "general") ?? remaining[0];
                setActiveChannelId(fallback?.id ?? "");
              }
              return remaining;
            });
          } else {
            setChannels((prev) =>
              prev.map((c) => (c.id === ch.id ? { ...c, name: ch.name, topic: ch.topic } : c)),
            );
          }
          break;
        }

        case "message.created": {
          const msg = payload as Message;
          if (msg.attachments && msg.attachments.length > 0 && msg.channel_id === activeChannelRef.current) {
            setFilesRefreshTick((n) => n + 1);
          }
          if (msg.thread_root_id) {
            setMessagesByChannel((prev) => {
              const list = prev[msg.channel_id] ?? [];
              let updated = list.map((m) => {
                if (m.id !== msg.thread_root_id) return m;
                const existingParts = m.thread_participant_ids ?? [];
                const nextParts = existingParts.includes(msg.author_id)
                  ? existingParts
                  : [...existingParts, msg.author_id].slice(-4);
                return {
                  ...m,
                  reply_count: m.reply_count + 1,
                  last_reply_at: msg.created_at,
                  thread_participant_ids: nextParts,
                };
              });
              if (msg.also_send_to_channel && !updated.some((m) => m.id === msg.id)) {
                updated = [...updated, msg];
              }
              return { ...prev, [msg.channel_id]: updated };
            });
            if (openThreadRef.current === msg.thread_root_id) {
              setThreadReplies((prev) => (prev.some((r) => r.id === msg.id) ? prev : [...prev, msg]));
            }
            if (msg.also_send_to_channel) {
              if (msg.channel_id === activeChannelRef.current && !document.hidden) {
                void api?.markRead(msg.channel_id, msg.seq).catch(() => {});
              } else if (msg.author_id !== meRef.current?.id) {
                setUnreadByChannel((prev) => ({
                  ...prev,
                  [msg.channel_id]: (prev[msg.channel_id] ?? 0) + 1,
                }));
              }
            }
          } else {
            setMessagesByChannel((prev) => {
              const list = prev[msg.channel_id] ?? [];
              if (list.some((m) => m.id === msg.id)) return prev;
              return { ...prev, [msg.channel_id]: [...list, msg] };
            });
            if (msg.channel_id === activeChannelRef.current && !document.hidden) {
              void api?.markRead(msg.channel_id, msg.seq).catch(() => {});
            } else if (msg.author_id !== meRef.current?.id) {
              setUnreadByChannel((prev) => ({
                ...prev,
                [msg.channel_id]: (prev[msg.channel_id] ?? 0) + 1,
              }));
            }

            // Desktop notification for incoming unmuted messages when hidden, DM, or @mentioned
            if (
              msg.author_id !== meRef.current?.id &&
              notifsEnabledRef.current &&
              typeof Notification !== "undefined" &&
              Notification.permission === "granted" &&
              !mutedSetRef.current.has(msg.channel_id)
            ) {
              const ch = channelsByIdRef.current[msg.channel_id];
              const author = actorsByIdRef.current[msg.author_id];
              const myHandle = meRef.current?.handle?.toLowerCase() ?? "";
              const bodyLower = (msg.body ?? "").toLowerCase();
              const isMention =
                (myHandle && bodyLower.includes(`@${myHandle}`)) ||
                bodyLower.includes("@here") ||
                bodyLower.includes("@channel");
              const isDm = ch?.kind === "dm" || ch?.kind === "group_dm";
              const shouldNotify = document.hidden || msg.channel_id !== activeChannelRef.current || isMention;
              if (shouldNotify && (document.hidden || isDm || isMention)) {
                const title = isDm
                  ? `${author?.display_name ?? "Direct message"}`
                  : `${author?.display_name ?? "Awen"} in #${ch?.name ?? "channel"}`;
                const n = new Notification(title, {
                  body: (msg.body || "Sent an attachment").slice(0, 140),
                  tag: `awen-${msg.channel_id}`,
                });
                n.onclick = () => {
                  window.focus();
                  setActiveChannelId(msg.channel_id);
                  setOpenThreadId(null);
                  n.close();
                };
              }
            }
          }
          break;
        }

        case "message.updated": {
          const msg = payload as Message;
          setMessagesByChannel((prev) => ({
            ...prev,
            [msg.channel_id]: (prev[msg.channel_id] ?? []).map((m) => (m.id === msg.id ? msg : m)),
          }));
          setThreadReplies((prev) => prev.map((r) => (r.id === msg.id ? msg : r)));
          break;
        }

        case "message.deleted": {
          const del = payload as { message_id: string; channel_id: string; thread_root_id?: string };
          setMessagesByChannel((prev) => {
            const list = prev[del.channel_id] ?? [];
            const filtered = list
              .filter((m) => m.id !== del.message_id)
              .map((m) =>
                del.thread_root_id && m.id === del.thread_root_id
                  ? { ...m, reply_count: Math.max(0, m.reply_count - 1) }
                  : m,
              );
            return { ...prev, [del.channel_id]: filtered };
          });
          setThreadReplies((prev) => prev.filter((r) => r.id !== del.message_id));
          setBookmarks((prev) => prev.filter((b) => b.message_id !== del.message_id));
          setPinsByChannel((prev) => {
            const list = prev[del.channel_id];
            if (!list || !list.some((p) => p.message_id === del.message_id)) return prev;
            return { ...prev, [del.channel_id]: list.filter((p) => p.message_id !== del.message_id) };
          });
          if (del.channel_id === activeChannelRef.current) {
            setFilesRefreshTick((n) => n + 1);
          }
          break;
        }

        case "channel.pin_added": {
          const pin = payload as ChannelPin;
          if (!pin || !pin.channel_id || !pin.message_id) break;
          setPinsByChannel((prev) => {
            const list = prev[pin.channel_id] ?? [];
            const filtered = list.filter((p) => p.message_id !== pin.message_id);
            return { ...prev, [pin.channel_id]: [pin, ...filtered] };
          });
          break;
        }

        case "channel.pin_removed": {
          const pin = payload as { channel_id: string; message_id: string };
          if (!pin || !pin.channel_id || !pin.message_id) break;
          setPinsByChannel((prev) => {
            const list = prev[pin.channel_id] ?? [];
            return { ...prev, [pin.channel_id]: list.filter((p) => p.message_id !== pin.message_id) };
          });
          break;
        }

        case "member.joined": {
          const joined = payload as { channel_id?: string };
          if (!joined?.channel_id || joined.channel_id === activeChannelRef.current) {
            setMembersRefreshTick((n) => n + 1);
          }
          break;
        }

        case "channel.member_removed": {
          const rem = payload as { channel_id: string; actor_id: string };
          if (!rem?.channel_id) break;
          if (rem.channel_id === activeChannelRef.current) {
            setMembersRefreshTick((n) => n + 1);
          }
          if (rem.actor_id === meRef.current?.id) {
            setChannels((prev) => {
              const remaining = prev.filter((c) => c.id !== rem.channel_id);
              if (activeChannelRef.current === rem.channel_id) {
                const fallback = remaining.find((c) => c.name === "general") ?? remaining[0];
                setActiveChannelId(fallback?.id ?? "");
                setDetailsTab(null);
              }
              return remaining;
            });
          }
          break;
        }

        case "reaction.added": {
          const rx = payload as Reaction;
          setReactionsByMsg((prev) => {
            const list = prev[rx.message_id] ?? [];
            if (list.some((r) => r.actor_id === rx.actor_id && r.emoji === rx.emoji)) return prev;
            return { ...prev, [rx.message_id]: [...list, rx] };
          });
          break;
        }

        case "reaction.removed": {
          const rx = payload as Reaction;
          setReactionsByMsg((prev) => {
            const list = prev[rx.message_id] ?? [];
            return {
              ...prev,
              [rx.message_id]: list.filter((r) => !(r.actor_id === rx.actor_id && r.emoji === rx.emoji)),
            };
          });
          break;
        }

        case "jam.started": {
          const jam = payload as Jam;
          setActiveJamByChannel((prev) => ({ ...prev, [jam.channel_id]: jam }));
          break;
        }

        case "jam.ended": {
          const jam = payload as Jam;
          setActiveJamByChannel((prev) => ({ ...prev, [jam.channel_id]: null }));
          if (joinedJamRef.current?.jam.id === jam.id) {
            setJoinedJam(null);
          }
          break;
        }

        case "jam.transcript": {
          const tr = payload as JamTranscript;
          if (joinedJamRef.current?.jam.id === tr.jam_id) {
            setJamTranscripts((prev) => (prev.some((x) => x.id === tr.id) ? prev : [...prev, tr]));
          }
          break;
        }

        case "actor.status_updated": {
          const p = payload as { actor_id?: string; status_text?: string; status_emoji?: string };
          if (!p?.actor_id) break;
          const nextText = p.status_text ?? "";
          const nextEmoji = p.status_emoji ?? "";
          setActors((prev) =>
            prev.map((a) =>
              a.id === p.actor_id ? { ...a, status_text: nextText, status_emoji: nextEmoji } : a,
            ),
          );
          setMe((prev) =>
            prev && prev.id === p.actor_id
              ? { ...prev, status_text: nextText, status_emoji: nextEmoji }
              : prev,
          );
          break;
        }
      }
    },
    [api],
  );

  // Connect live WebSocket when session + workspace are ready
  useEffect(() => {
    if (!session || !workspace) return;
    const sock = new AwenSocket(
      session.serverUrl,
      session.token,
      {
        onStatus: setWsStatus,
        onFrame: (frame: WsServerFrame) => {
          if (frame.op === "hello") {
            setOnlineActorIds((prev) => {
              if (prev.has(frame.actor_id)) return prev;
              const next = new Set(prev);
              next.add(frame.actor_id);
              return next;
            });
            api
              ?.getPresence(frame.workspace_id)
              .then((res) => {
                const next = new Set(res.online_actor_ids ?? []);
                next.add(frame.actor_id);
                setOnlineActorIds(next);
              })
              .catch(() => {});
          } else if (frame.op === "event") {
            handleEvent(frame.event);
          } else if (frame.op === "ephemeral" && frame.type === "presence.updated") {
            const actorId = frame.payload?.actor_id ?? frame.actor_id;
            const online = frame.payload?.online ?? frame.online;
            if (actorId && typeof online === "boolean") {
              setOnlineActorIds((prev) => {
                const has = prev.has(actorId);
                if (online && has) return prev;
                if (!online && !has) return prev;
                const next = new Set(prev);
                if (online) next.add(actorId);
                else next.delete(actorId);
                return next;
              });
            }
          } else if (frame.op === "ephemeral" && frame.type === "typing" && frame.channel_id) {
            if (frame.actor_id === meRef.current?.id) return;
            const cid = frame.channel_id;
            setTypingByChannel((prev) => ({
              ...prev,
              [cid]: { ...(prev[cid] ?? {}), [frame.actor_id]: Date.now() },
            }));
          }
        },
      },
      workspace.id,
    );
    socketRef.current = sock;
    sock.connect();
    return () => {
      sock.close();
      socketRef.current = null;
    };
  }, [session, workspace?.id, handleEvent, api]);

  const triggerMessageHighlight = useCallback((messageId: string) => {
    if (highlightTimerRef.current !== null) {
      window.clearTimeout(highlightTimerRef.current);
      highlightTimerRef.current = null;
    }
    setHighlightedMsgId(null);
    window.requestAnimationFrame(() => {
      const escaped = typeof CSS !== "undefined" && typeof CSS.escape === "function" ? CSS.escape(messageId) : messageId;
      const el =
        messagesScrollRef.current?.querySelector(`[data-msg-id="${escaped}"]`) ??
        document.querySelector(`[data-msg-id="${escaped}"]`);
      if (el) {
        el.scrollIntoView({ behavior: "smooth", block: "center" });
      }
      setHighlightedMsgId(messageId);
      highlightTimerRef.current = window.setTimeout(() => {
        setHighlightedMsgId((cur) => (cur === messageId ? null : cur));
        highlightTimerRef.current = null;
      }, 2500);
    });
  }, []);

  useEffect(() => {
    return () => {
      if (highlightTimerRef.current !== null) {
        window.clearTimeout(highlightTimerRef.current);
      }
    };
  }, []);

  const loadOlderMessages = useCallback(
    async (channelId: string) => {
      if (!api || loadingOlderRef.current) return;
      if (!hasMoreByChannelRef.current[channelId]) return;
      const current = messagesByChannelRef.current[channelId] ?? [];
      const oldestMsg = current[0];
      if (!oldestMsg) return;

      loadingOlderRef.current = true;
      setLoadingOlder(true);
      try {
        const res = await api.listMessages(channelId, {
          before_seq: oldestMsg.seq,
          limit: 50,
        });
        const older = res.messages ?? [];
        const latestExisting = messagesByChannelRef.current[channelId] ?? [];
        const existingIds = new Set(latestExisting.map((m) => m.id));
        const uniqueOlder = older.filter((m) => !existingIds.has(m.id));

        if (uniqueOlder.length > 0 && activeChannelRef.current === channelId && messagesScrollRef.current) {
          pendingScrollRestoreRef.current = {
            channelId,
            prevScrollHeight: messagesScrollRef.current.scrollHeight,
            prevScrollTop: messagesScrollRef.current.scrollTop,
          };
        }

        setHasMoreByChannel((prev) => ({ ...prev, [channelId]: Boolean(res.has_more) }));
        if (uniqueOlder.length > 0) {
          setMessagesByChannel((prev) => {
            const list = prev[channelId] ?? [];
            const ids = new Set(list.map((m) => m.id));
            const toPrepend = older.filter((m) => !ids.has(m.id));
            if (toPrepend.length === 0) return prev;
            return { ...prev, [channelId]: [...toPrepend, ...list] };
          });
          setReactionsByMsg((prev) => {
            const next = { ...prev };
            for (const m of uniqueOlder) {
              if (m.reactions) next[m.id] = m.reactions;
            }
            return next;
          });
        }
      } catch {
        // ignore transient errors; user can retry via scroll or button
      } finally {
        loadingOlderRef.current = false;
        setLoadingOlder(false);
      }
    },
    [api],
  );

  const handleMessagesScroll = useCallback(() => {
    const el = messagesScrollRef.current;
    if (!el || !activeChannelId || loadingOlderRef.current) return;
    if (!hasMoreByChannelRef.current[activeChannelId]) return;
    if (el.scrollTop < 120) {
      void loadOlderMessages(activeChannelId);
    }
  }, [activeChannelId, loadOlderMessages]);

  const jumpToMessage = useCallback(
    async (target: SearchHitSelection, opts?: { keepThread?: boolean }) => {
      setMainView("channel");
      if (!opts?.keepThread) {
        setOpenThreadId(null);
      }

      const { channelId, messageId, seq } = target;
      if (!messageId) {
        pendingJumpRef.current = null;
        setActiveChannelId(channelId);
        return;
      }

      if (activeChannelRef.current !== channelId) {
        pendingJumpRef.current = { channelId, messageId, seq };
        setActiveChannelId(channelId);
        return;
      }

      const current = messagesByChannelRef.current[channelId] ?? [];
      if (current.some((m) => m.id === messageId)) {
        if (messagesScrollRef.current) {
          pendingJumpRef.current = null;
          triggerMessageHighlight(messageId);
        } else {
          pendingJumpRef.current = { channelId, messageId, seq };
        }
        return;
      }

      if (!api) return;
      pendingJumpRef.current = { channelId, messageId, seq };

      try {
        if (seq && seq > 0) {
          const res = await api.listMessages(channelId, { around_seq: seq, limit: 100 });
          const fetched = res.messages ?? [];
          setHasMoreByChannel((prev) => ({ ...prev, [channelId]: Boolean(res.has_more) }));
          setMessagesByChannel((prev) => {
            const existing = prev[channelId] ?? [];
            const fetchedIds = new Set(fetched.map((m) => m.id));
            const overlaps = existing.some((m) => fetchedIds.has(m.id));
            if (overlaps) {
              const mergedMap = new Map<string, Message>();
              for (const m of fetched) mergedMap.set(m.id, m);
              for (const m of existing) mergedMap.set(m.id, m);
              const merged = Array.from(mergedMap.values()).sort((a, b) => a.seq - b.seq);
              return { ...prev, [channelId]: merged };
            }
            return { ...prev, [channelId]: fetched };
          });
          setReactionsByMsg((prev) => {
            const next = { ...prev };
            for (const m of fetched) {
              if (m.reactions) next[m.id] = m.reactions;
            }
            return next;
          });
          if (!fetched.some((m) => m.id === messageId) && pendingJumpRef.current?.messageId === messageId) {
            pendingJumpRef.current = null;
          }
          return;
        }

        let accumulated = [...current];
        let hasMore = hasMoreByChannelRef.current[channelId] ?? true;
        let pages = 0;
        const collectedNew: Message[] = [];

        while (!accumulated.some((m) => m.id === messageId) && hasMore && pages < 5) {
          const beforeSeq = accumulated.length > 0 ? accumulated[0].seq : undefined;
          const res = await api.listMessages(channelId, { before_seq: beforeSeq, limit: 200 });
          const batch = res.messages ?? [];
          hasMore = Boolean(res.has_more);
          if (batch.length === 0) break;
          const existingIds = new Set(accumulated.map((m) => m.id));
          const uniqueBatch = batch.filter((m) => !existingIds.has(m.id));
          if (uniqueBatch.length === 0) break;
          accumulated = [...uniqueBatch, ...accumulated];
          collectedNew.push(...uniqueBatch);
          pages += 1;
        }

        setHasMoreByChannel((prev) => ({ ...prev, [channelId]: hasMore }));
        if (collectedNew.length > 0) {
          setMessagesByChannel((prev) => {
            const existing = prev[channelId] ?? [];
            const mergedMap = new Map<string, Message>();
            for (const m of accumulated) mergedMap.set(m.id, m);
            for (const m of existing) mergedMap.set(m.id, m);
            const merged = Array.from(mergedMap.values()).sort((a, b) => a.seq - b.seq);
            return { ...prev, [channelId]: merged };
          });
          setReactionsByMsg((prev) => {
            const next = { ...prev };
            for (const m of collectedNew) {
              if (m.reactions) next[m.id] = m.reactions;
            }
            return next;
          });
        }
        if (!accumulated.some((m) => m.id === messageId) && pendingJumpRef.current?.messageId === messageId) {
          pendingJumpRef.current = null;
        }
      } catch {
        if (pendingJumpRef.current?.messageId === messageId) {
          pendingJumpRef.current = null;
        }
      }
    },
    [api, triggerMessageHighlight],
  );

  // Preserve exact scroll offset after prepending older messages
  useLayoutEffect(() => {
    const restore = pendingScrollRestoreRef.current;
    if (!restore || restore.channelId !== activeChannelId) return;
    const el = messagesScrollRef.current;
    if (!el) return;
    pendingScrollRestoreRef.current = null;
    el.scrollTop = el.scrollHeight - restore.prevScrollHeight + restore.prevScrollTop;
  }, [activeMessages, activeChannelId]);

  // Auto-scroll timeline ONLY on channel switch, initial load, or newly appended messages (never on prepend)
  useEffect(() => {
    if (mainView !== "channel") return;
    const prev = prevTimelineRef.current;
    const lastId = activeMessages.length > 0 ? activeMessages[activeMessages.length - 1].id : null;
    const count = activeMessages.length;

    const jump = pendingJumpRef.current;
    if (jump) {
      if (jump.channelId === activeChannelId) {
        if (activeMessages.some((m) => m.id === jump.messageId)) {
          pendingJumpRef.current = null;
          prevTimelineRef.current = { channelId: activeChannelId, lastId, count };
          triggerMessageHighlight(jump.messageId);
          return;
        }
        // Jump fetch still in flight for this channel; suppress scroll-to-bottom
        prevTimelineRef.current = { channelId: activeChannelId, lastId, count };
        return;
      } else {
        // User navigated to a different channel manually
        pendingJumpRef.current = null;
      }
    }

    const switchedChannel = prev.channelId !== activeChannelId;
    const initialHydrate = prev.channelId === activeChannelId && prev.count === 0 && count > 0;
    const appendedNew =
      prev.channelId === activeChannelId &&
      count > 0 &&
      lastId !== null &&
      lastId !== prev.lastId &&
      count >= prev.count;

    prevTimelineRef.current = { channelId: activeChannelId, lastId, count };

    if (switchedChannel || initialHydrate) {
      if (count > 0) {
        messagesEndRef.current?.scrollIntoView({ behavior: "auto" });
      }
    } else if (appendedNew) {
      messagesEndRef.current?.scrollIntoView({ behavior: "smooth" });
    }
  }, [activeMessages, activeChannelId, mainView, triggerMessageHighlight]);

  // Close workspace switcher popover on outside click or Escape
  useEffect(() => {
    if (!showWsMenu) return;
    function onPointerDown(e: MouseEvent) {
      if (wsMenuRef.current && !wsMenuRef.current.contains(e.target as Node)) {
        setShowWsMenu(false);
      }
    }
    function onKeyDown(e: globalThis.KeyboardEvent) {
      if (e.key === "Escape") setShowWsMenu(false);
    }
    window.addEventListener("mousedown", onPointerDown);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("mousedown", onPointerDown);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, [showWsMenu]);

  async function handleFilesSelected(files: FileList | File[]) {
    const channelId = activeChannelId;
    if (!api || !channelId) return;
    const arr = Array.from(files);
    if (arr.length === 0) return;
    setUploading(true);
    setUploadError("");
    try {
      for (const f of arr) {
        const uploaded = await api.uploadFile(channelId, f);
        setPendingAttachmentsByChannel((prev) => ({
          ...prev,
          [channelId]: [...(prev[channelId] ?? []), uploaded.attachment],
        }));
      }
    } catch (err) {
      setUploadError(err instanceof Error ? err.message : "Upload failed");
    } finally {
      setUploading(false);
    }
  }

  function handlePaste(e: ClipboardEvent<HTMLTextAreaElement>) {
    const items = e.clipboardData?.files;
    if (items && items.length > 0) {
      e.preventDefault();
      void handleFilesSelected(items);
    }
  }

  function handleDrop(e: DragEvent<HTMLElement>) {
    e.preventDefault();
    if (e.dataTransfer?.files && e.dataTransfer.files.length > 0) {
      void handleFilesSelected(e.dataTransfer.files);
    }
  }

  const slashSuggestions = useMemo(
    () => (slashDismissed ? [] : matchSlashAutocomplete(draft)),
    [draft, slashDismissed],
  );

  const tokenMatch = useMemo(
    () => (slashSuggestions.length > 0 || tokenDismissed ? null : findComposerToken(draft, composerCaret)),
    [draft, composerCaret, slashSuggestions.length, tokenDismissed],
  );

  type TokenSuggestion =
    | { kind: "actor"; id: string; insert: string; label: string; sub: string; isAgent: boolean }
    | { kind: "channel"; id: string; insert: string; label: string; sub: string; isPrivate: boolean };

  const tokenSuggestions = useMemo<TokenSuggestion[]>(() => {
    if (!tokenMatch) return [];
    const q = tokenMatch.query;
    if (tokenMatch.trigger === "@") {
      const items: TokenSuggestion[] = actors
        .filter(
          (a) =>
            a.status === "active" &&
            (!q || a.handle.toLowerCase().includes(q) || a.display_name.toLowerCase().includes(q)),
        )
        .slice(0, 8)
        .map((a) => ({
          kind: "actor",
          id: a.id,
          insert: `@${a.handle}`,
          label: a.display_name,
          sub: `@${a.handle}`,
          isAgent: a.kind === "agent",
        }));
      if (!q || "here".startsWith(q)) {
        items.push({
          kind: "actor",
          id: "_here",
          insert: "@here",
          label: "here",
          sub: "Notify active people in channel",
          isAgent: false,
        });
      }
      if (!q || "channel".startsWith(q)) {
        items.push({
          kind: "actor",
          id: "_channel",
          insert: "@channel",
          label: "channel",
          sub: "Notify everyone in channel",
          isAgent: false,
        });
      }
      return items;
    }
    return channels
      .filter(
        (c) =>
          (c.kind === "public" || c.kind === "private") &&
          (!q || c.name.toLowerCase().includes(q)),
      )
      .slice(0, 8)
      .map((c) => ({
        kind: "channel",
        id: c.id,
        insert: `#${c.name}`,
        label: c.name,
        sub: c.topic || (c.kind === "private" ? "Private channel" : "Public channel"),
        isPrivate: c.kind === "private",
      }));
  }, [tokenMatch, actors, channels]);

  useEffect(() => {
    setSlashIndex(0);
  }, [draft]);

  useEffect(() => {
    setTokenIndex(0);
  }, [tokenMatch?.trigger, tokenMatch?.query]);

  function applyTokenSelection(item: TokenSuggestion) {
    if (!tokenMatch) return;
    const nextDraft = `${draft.slice(0, tokenMatch.start)}${item.insert} ${draft.slice(tokenMatch.end)}`;
    const nextCaret = tokenMatch.start + item.insert.length + 1;
    setDraft(nextDraft);
    setComposerCaret(nextCaret);
    setTokenDismissed(false);
    window.requestAnimationFrame(() => {
      const el = composerInputRef.current;
      if (el) {
        el.focus();
        el.setSelectionRange(nextCaret, nextCaret);
      }
    });
  }

  function insertEmojiAtCaret(emoji: string) {
    const el = composerInputRef.current;
    const start = el?.selectionStart ?? draft.length;
    const end = el?.selectionEnd ?? draft.length;
    const nextDraft = `${draft.slice(0, start)}${emoji}${draft.slice(end)}`;
    const nextCaret = start + emoji.length;
    setDraft(nextDraft);
    setComposerCaret(nextCaret);
    window.requestAnimationFrame(() => {
      if (el) {
        el.focus();
        el.setSelectionRange(nextCaret, nextCaret);
      }
    });
  }

  async function executeSlashCommand(rawInput: string): Promise<boolean> {
    const parsed = parseSlashCommand(rawInput);
    if (!parsed || !api || !workspace || !activeChannel) return false;
    const { command, args } = parsed;
    const sourceChannelId = activeChannel.id;
    const sourceDraftKey = channelDraftKey(sourceChannelId);

    switch (command) {
      case "help": {
        setSlashNotice({ kind: "help", text: "Slash commands" });
        clearDraftForKey(sourceDraftKey);
        return true;
      }

      case "agent": {
        clearDraftForKey(sourceDraftKey);
        setSlashNotice(null);
        if (me?.kind !== "human") {
          setSlashNotice({ kind: "error", text: "Only human workspace members can spawn AI agents." });
          return true;
        }
        setShowSpawnAgent(true);
        return true;
      }

      case "search": {
        clearDraftForKey(sourceDraftKey);
        setSlashNotice(null);
        setSearchInitialQuery(args);
        setShowSearch(true);
        return true;
      }

      case "jam": {
        clearDraftForKey(sourceDraftKey);
        setSlashNotice(null);
        const title = args || `${activeChannel.name} Jam`;
        const res = await api.startOrJoinJam(activeChannel.id, title);
        setOpenThreadId(null);
        setDetailsTab(null);
        setJoinedJam(res);
        setActiveJamByChannel((prev) => ({ ...prev, [activeChannel.id]: res.jam }));
        return true;
      }

      case "leave": {
        clearDraftForKey(sourceDraftKey);
        if (!joinedJam) {
          setSlashNotice({ kind: "info", text: "You are not currently in a Jam." });
          return true;
        }
        setJoinedJam(null);
        setSlashNotice({ kind: "info", text: "Left the active Jam." });
        return true;
      }

      case "topic": {
        if (!args) {
          setSlashNotice({ kind: "error", text: "Usage: /topic <new topic> (or /topic clear)" });
          return true;
        }
        const nextTopic = args.toLowerCase() === "clear" ? "" : args;
        const updated = await api.updateChannel(activeChannel.id, { topic: nextTopic });
        setChannels((prev) => prev.map((c) => (c.id === updated.id ? { ...c, topic: updated.topic } : c)));
        clearDraftForKey(sourceDraftKey);
        setSlashNotice({
          kind: "info",
          text: updated.topic ? `Updated topic for #${updated.name}.` : `Cleared topic for #${updated.name}.`,
        });
        return true;
      }

      case "rename": {
        const clean = args.replace(/^#/, "").trim().toLowerCase().replace(/[^a-z0-9-_]/g, "-");
        if (!clean) {
          setSlashNotice({ kind: "error", text: "Usage: /rename <new-name>" });
          return true;
        }
        const updated = await api.updateChannel(activeChannel.id, { name: clean });
        setChannels((prev) => prev.map((c) => (c.id === updated.id ? { ...c, name: updated.name } : c)));
        clearDraftForKey(sourceDraftKey);
        setSlashNotice({ kind: "info", text: `Renamed channel to #${updated.name}.` });
        return true;
      }

      case "archive": {
        const updated = await api.updateChannel(activeChannel.id, { archived: true });
        setChannels((prev) => {
          const remaining = prev.filter((c) => c.id !== updated.id);
          const fallback = remaining.find((c) => c.name === "general") ?? remaining[0];
          setActiveChannelId(fallback?.id ?? "");
          return remaining;
        });
        clearDraftForKey(sourceDraftKey);
        setPendingAttachmentsByChannel((prev) => {
          if (!(sourceChannelId in prev)) return prev;
          const copy = { ...prev };
          delete copy[sourceChannelId];
          return copy;
        });
        setSlashNotice({ kind: "info", text: `Archived #${activeChannel.name}.` });
        return true;
      }

      case "mute": {
        toggleChannelMute(activeChannel.id, true);
        clearDraftForKey(sourceDraftKey);
        setSlashNotice({ kind: "info", text: `Muted #${activeChannel.name}.` });
        return true;
      }

      case "unmute": {
        toggleChannelMute(activeChannel.id, false);
        clearDraftForKey(sourceDraftKey);
        setSlashNotice({ kind: "info", text: `Unmuted #${activeChannel.name}.` });
        return true;
      }

      case "status": {
        const { statusText, statusEmoji } = parseStatusArgs(args);
        const updated = await api.updateMyStatus(statusText, statusEmoji, workspace.id);
        setMe((prev) =>
          prev
            ? { ...prev, status_text: updated.status_text ?? "", status_emoji: updated.status_emoji ?? "" }
            : updated,
        );
        setActors((prev) =>
          prev.map((a) =>
            a.id === updated.id
              ? { ...a, status_text: updated.status_text ?? "", status_emoji: updated.status_emoji ?? "" }
              : a,
          ),
        );
        const formatted = formatActorStatus(updated);
        clearDraftForKey(sourceDraftKey);
        setSlashNotice({
          kind: "info",
          text: formatted ? `Status set to: ${formatted}` : "Status cleared.",
        });
        return true;
      }

      case "who": {
        clearDraftForKey(sourceDraftKey);
        setSlashNotice({ kind: "who", text: "Workspace directory" });
        return true;
      }

      case "open":
      case "join": {
        const target = args.replace(/^#/, "").trim().toLowerCase();
        if (!target) {
          setSlashNotice({ kind: "error", text: "Usage: /open #channel" });
          return true;
        }
        const match =
          channels.find((c) => c.name.toLowerCase() === target) ??
          channels.find((c) => c.name.toLowerCase().startsWith(target));
        if (!match) {
          setSlashNotice({ kind: "error", text: `No channel matching #${target}. Use /channel ${target} to create it.` });
          return true;
        }
        clearDraftForKey(sourceDraftKey);
        setActiveChannelId(match.id);
        setOpenThreadId(null);
        setSlashNotice(null);
        return true;
      }

      case "channel": {
        if (!args) {
          clearDraftForKey(sourceDraftKey);
          setShowNewChannel(true);
          return true;
        }
        const tokens = args.split(/\s+/);
        let kind: Channel["kind"] = "public";
        if (tokens.length > 1 && (tokens[tokens.length - 1] === "private" || tokens[tokens.length - 1] === "--private")) {
          kind = "private";
          tokens.pop();
        }
        const name = tokens.join("-").replace(/^#/, "").toLowerCase().replace(/[^a-z0-9-_]/g, "-");
        if (!name) {
          setSlashNotice({ kind: "error", text: "Usage: /channel <name> [private]" });
          return true;
        }
        const existing = channels.find((c) => c.name.toLowerCase() === name && (c.kind === "public" || c.kind === "private"));
        if (existing) {
          clearDraftForKey(sourceDraftKey);
          setActiveChannelId(existing.id);
          setOpenThreadId(null);
          setSlashNotice({ kind: "info", text: `Switched to existing channel #${existing.name}.` });
          return true;
        }
        const created = await api.createChannel(workspace.id, name, kind, "");
        clearDraftForKey(sourceDraftKey);
        setChannels((prev) => (prev.some((c) => c.id === created.id) ? prev : [...prev, created]));
        setActiveChannelId(created.id);
        setOpenThreadId(null);
        setSlashNotice({ kind: "info", text: `Created ${kind} channel #${created.name}.` });
        return true;
      }

      case "dm":
      case "msg": {
        const dmMatch = /^@?(\S+)(?:\s+([\s\S]*))?$/.exec(args);
        if (!dmMatch) {
          setSlashNotice({ kind: "error", text: "Usage: /dm @handle [message]" });
          return true;
        }
        const targetHandle = dmMatch[1].toLowerCase();
        const dmBody = (dmMatch[2] ?? "").trim();
        const targetActor =
          actors.find((a) => a.handle.toLowerCase() === targetHandle) ??
          actors.find((a) => a.display_name.toLowerCase() === targetHandle) ??
          actors.find((a) => a.handle.toLowerCase().startsWith(targetHandle));
        if (!targetActor) {
          setSlashNotice({ kind: "error", text: `No user or agent found matching @${targetHandle}.` });
          return true;
        }
        if (targetActor.id === me?.id) {
          setSlashNotice({ kind: "error", text: "Pick another workspace member or AI agent to DM." });
          return true;
        }
        const dm = await api.createOrGetDm(workspace.id, [targetActor.id]);
        clearDraftForKey(sourceDraftKey);
        setChannels((prev) => (prev.some((c) => c.id === dm.id) ? prev : [...prev, dm]));
        setActiveChannelId(dm.id);
        setOpenThreadId(null);
        setSlashNotice(null);
        if (dmBody) {
          const sent = await api.postMessage(dm.id, dmBody);
          setMessagesByChannel((prev) => {
            const list = prev[dm.id] ?? [];
            if (list.some((m) => m.id === sent.id)) return prev;
            return { ...prev, [dm.id]: [...list, sent] };
          });
        }
        return true;
      }

      case "shrug": {
        const shrugText = args ? `${args} ¯\\_(ツ)_/¯` : "¯\\_(ツ)_/¯";
        const created = await api.postMessage(activeChannel.id, shrugText);
        setMessagesByChannel((prev) => {
          const list = prev[activeChannel.id] ?? [];
          if (list.some((m) => m.id === created.id)) return prev;
          return { ...prev, [activeChannel.id]: [...list, created] };
        });
        clearDraftForKey(sourceDraftKey);
        setSlashNotice(null);
        return true;
      }

      case "me": {
        if (!args) {
          setSlashNotice({ kind: "error", text: "Usage: /me <action>" });
          return true;
        }
        const created = await api.postMessage(activeChannel.id, `*${args}*`);
        setMessagesByChannel((prev) => {
          const list = prev[activeChannel.id] ?? [];
          if (list.some((m) => m.id === created.id)) return prev;
          return { ...prev, [activeChannel.id]: [...list, created] };
        });
        clearDraftForKey(sourceDraftKey);
        setSlashNotice(null);
        return true;
      }

      default: {
        setSlashNotice({
          kind: "error",
          text: `Unknown command /${command}. Type /help to see available commands.`,
        });
        return true;
      }
    }
  }

  function applySlashSelection(cmd: SlashCommandDef, executeIfNoArgs: boolean) {
    if (executeIfNoArgs && !cmd.requiresArgs) {
      setSending(true);
      void executeSlashCommand(`/${cmd.name}`)
        .catch((err) => setSlashNotice({ kind: "error", text: err instanceof Error ? err.message : "Command failed" }))
        .finally(() => setSending(false));
      return;
    }
    setDraft(`/${cmd.name} `);
    setSlashDismissed(false);
    composerInputRef.current?.focus();
  }

  async function sendMessage() {
    const channelId = activeChannelId;
    const channelAttachments = channelId ? (pendingAttachmentsByChannel[channelId] ?? []) : [];
    if (!api || !channelId || (!draft.trim() && channelAttachments.length === 0) || sending) return;
    const body = draft.trim();
    if (body.startsWith("/") && channelAttachments.length === 0) {
      setSending(true);
      try {
        await executeSlashCommand(body);
      } catch (err) {
        setSlashNotice({ kind: "error", text: err instanceof Error ? err.message : "Command failed" });
      } finally {
        setSending(false);
      }
      return;
    }
    const attIds = channelAttachments.map((a) => a.id);
    setSending(true);
    try {
      const created = await api.postMessage(channelId, body, { attachment_ids: attIds });
      setMessagesByChannel((prev) => {
        const list = prev[channelId] ?? [];
        if (list.some((m) => m.id === created.id)) return prev;
        return { ...prev, [channelId]: [...list, created] };
      });
      clearDraftForKey(channelDraftKey(channelId));
      setPendingAttachmentsByChannel((prev) => {
        if (!(channelId in prev)) return prev;
        const copy = { ...prev };
        delete copy[channelId];
        return copy;
      });
      setUploadError("");
      setSlashNotice(null);
      setUnreadDividerByChannel((prev) => {
        if (!prev[channelId]) return prev;
        const copy = { ...prev };
        delete copy[channelId];
        return copy;
      });
    } finally {
      setSending(false);
    }
  }

  async function saveEdit(msgId: string) {
    if (!api || !editingDraft.trim()) return;
    const updated = await api.editMessage(msgId, editingDraft.trim());
    setMessagesByChannel((prev) => ({
      ...prev,
      [updated.channel_id]: (prev[updated.channel_id] ?? []).map((m) => (m.id === updated.id ? updated : m)),
    }));
    setEditingMsgId(null);
    setEditingDraft("");
  }

  async function toggleReaction(msgId: string, emoji: string) {
    if (!api || !me) return;
    const existing = (reactionsByMsg[msgId] ?? []).some((r) => r.actor_id === me.id && r.emoji === emoji);
    if (existing) {
      await api.removeReaction(msgId, emoji);
    } else {
      await api.addReaction(msgId, emoji);
    }
  }

  async function togglePinMessage(msgId: string) {
    if (!api || !activeChannelId) return;
    const isPinned = pinnedMessageIds.has(msgId);
    if (isPinned) {
      await api.unpinMessage(activeChannelId, msgId);
      setPinsByChannel((prev) => ({
        ...prev,
        [activeChannelId]: (prev[activeChannelId] ?? []).filter((p) => p.message_id !== msgId),
      }));
    } else {
      const item = await api.pinMessage(activeChannelId, msgId);
      setPinsByChannel((prev) => {
        const list = prev[activeChannelId] ?? [];
        return { ...prev, [activeChannelId]: [item, ...list.filter((p) => p.message_id !== item.message_id)] };
      });
    }
  }

  function toggleDetailsDrawer(tab: ChannelDetailsTab) {
    if (detailsTab === tab && !joinedJam && !openThreadId) {
      setDetailsTab(null);
      return;
    }
    setJoinedJam(null);
    setOpenThreadId(null);
    setDetailsTab(tab);
  }

  async function toggleBookmark(msgId: string) {
    if (!api) return;
    const wsId = workspace?.id || activeWorkspaceId || undefined;
    if (bookmarkedIds.has(msgId)) {
      setBookmarks((prev) => prev.filter((b) => b.message_id !== msgId));
      try {
        await api.removeBookmark(msgId, wsId);
      } catch {
        void refreshBookmarks();
      }
    } else {
      try {
        const added = await api.addBookmark(msgId, wsId);
        setBookmarks((prev) => [added, ...prev.filter((b) => b.message_id !== added.message_id)]);
      } catch {
        // ignore
      }
    }
  }

  async function openDirectMessage(targetActor: Actor) {
    if (!api || !workspace || targetActor.id === me?.id) return;
    const dm = await api.createOrGetDm(workspace.id, [targetActor.id]);
    setChannels((prev) => (prev.some((c) => c.id === dm.id) ? prev : [...prev, dm]));
    setMainView("channel");
    setActiveChannelId(dm.id);
    setOpenThreadId(null);
  }

  function wrapComposerSelection(prefix: string, suffix = prefix) {
    const el = composerInputRef.current;
    if (!el) return;
    const start = el.selectionStart ?? draft.length;
    const end = el.selectionEnd ?? draft.length;
    const selected = draft.slice(start, end);
    const nextDraft = `${draft.slice(0, start)}${prefix}${selected}${suffix}${draft.slice(end)}`;
    setDraft(nextDraft);
    const nextStart = start + prefix.length;
    const nextEnd = nextStart + selected.length;
    setComposerCaret(nextEnd);
    window.requestAnimationFrame(() => {
      el.focus();
      el.setSelectionRange(nextStart, nextEnd);
    });
  }

  function onComposerKeyDown(e: KeyboardEvent<HTMLTextAreaElement>) {
    // Slack-style formatting shortcuts inside composer
    const mod = e.metaKey || e.ctrlKey;
    if (mod && !e.altKey) {
      const k = e.key.toLowerCase();
      if (!e.shiftKey && k === "b") {
        e.preventDefault();
        wrapComposerSelection("**");
        return;
      }
      if (!e.shiftKey && k === "i") {
        e.preventDefault();
        wrapComposerSelection("_");
        return;
      }
      if (e.shiftKey && k === "x") {
        e.preventDefault();
        wrapComposerSelection("~~");
        return;
      }
      if (e.shiftKey && k === "c") {
        e.preventDefault();
        wrapComposerSelection("`");
        return;
      }
    }

    if (slashSuggestions.length > 0) {
      if (e.key === "ArrowDown") {
        e.preventDefault();
        setSlashIndex((i) => (i + 1) % slashSuggestions.length);
        return;
      }
      if (e.key === "ArrowUp") {
        e.preventDefault();
        setSlashIndex((i) => (i - 1 + slashSuggestions.length) % slashSuggestions.length);
        return;
      }
      if (e.key === "Escape") {
        e.preventDefault();
        setSlashDismissed(true);
        return;
      }
      if (e.key === "Tab") {
        e.preventDefault();
        const selected = slashSuggestions[slashIndex] ?? slashSuggestions[0];
        if (selected) applySlashSelection(selected, false);
        return;
      }
      if (e.key === "Enter" && !e.shiftKey) {
        e.preventDefault();
        const selected = slashSuggestions[slashIndex] ?? slashSuggestions[0];
        if (selected) {
          applySlashSelection(selected, true);
          return;
        }
      }
    } else if (tokenSuggestions.length > 0) {
      if (e.key === "ArrowDown") {
        e.preventDefault();
        setTokenIndex((i) => (i + 1) % tokenSuggestions.length);
        return;
      }
      if (e.key === "ArrowUp") {
        e.preventDefault();
        setTokenIndex((i) => (i - 1 + tokenSuggestions.length) % tokenSuggestions.length);
        return;
      }
      if (e.key === "Escape") {
        e.preventDefault();
        setTokenDismissed(true);
        return;
      }
      if (e.key === "Tab" || (e.key === "Enter" && !e.shiftKey)) {
        e.preventDefault();
        const selected = tokenSuggestions[tokenIndex] ?? tokenSuggestions[0];
        if (selected) applyTokenSelection(selected);
        return;
      }
    } else if (e.key === "Escape" && slashNotice) {
      e.preventDefault();
      setSlashNotice(null);
      return;
    } else if (e.key === "ArrowUp" && !draft && !e.altKey && !e.metaKey && !e.ctrlKey && !e.shiftKey) {
      // Slack-style Up arrow in empty composer edits your last sent message
      const ownMessages = activeMessages.filter((m) => m.author_id === me?.id && !m.deleted_at);
      const lastOwn = ownMessages[ownMessages.length - 1];
      if (lastOwn) {
        e.preventDefault();
        setEditingMsgId(lastOwn.id);
        setEditingDraft(lastOwn.body);
        return;
      }
    }

    if (e.key === "Enter" && !e.shiftKey) {
      e.preventDefault();
      void sendMessage();
      return;
    }
    const now = Date.now();
    if (activeChannelId && now - lastTypingSentRef.current > 2500) {
      lastTypingSentRef.current = now;
      socketRef.current?.sendTyping(activeChannelId);
    }
  }

  async function handleStartOrJoinJam() {
    if (!api || !activeChannel) return;
    const res = await api.startOrJoinJam(activeChannel.id, `${activeChannel.name} Jam`);
    setOpenThreadId(null);
    setDetailsTab(null);
    setJoinedJam(res);
    setActiveJamByChannel((prev) => ({ ...prev, [activeChannel.id]: res.jam }));
  }

  async function markAllChannelsRead() {
    if (!api) return;
    const unreadIds = Object.keys(unreadByChannel).filter((cid) => (unreadByChannel[cid] ?? 0) > 0);
    setUnreadByChannel({});
    setUnreadDividerByChannel({});
    for (const cid of unreadIds) {
      const list = messagesByChannel[cid] ?? [];
      const lastSeq = list.length > 0 ? list[list.length - 1].seq : 0;
      if (lastSeq > 0) {
        void api.markRead(cid, lastSeq).catch(() => {});
      }
    }
  }

  // Keep global Slack hotkey handler synced with latest state
  hotkeyHandlerRef.current = (e: globalThis.KeyboardEvent) => {
    if (!workspace) return;
    const mod = e.metaKey || e.ctrlKey;
    const key = e.key.toLowerCase();

    // ⌘K / Ctrl+K -> Quick Switcher; ⌘⇧K / Ctrl+Shift+K -> DM Switcher
    if (mod && !e.altKey && key === "k") {
      e.preventDefault();
      const targetMode: QuickSwitcherMode = e.shiftKey ? "dm" : "all";
      setQuickSwitcherMode((cur) => (cur === targetMode ? null : targetMode));
      return;
    }

    // ⌘G / Ctrl+G or ⌘⇧F -> Full Message Search
    if (mod && !e.altKey && ((!e.shiftKey && key === "g") || (e.shiftKey && key === "f"))) {
      e.preventDefault();
      setQuickSwitcherMode(null);
      setShowSearch((prev) => !prev);
      return;
    }

    // ? (when not typing in a field) or ⌘/ / Ctrl+/ -> Keyboard Shortcuts cheat sheet
    const target = e.target as HTMLElement | null;
    const isTypingTarget =
      Boolean(target) &&
      (target!.tagName === "INPUT" ||
        target!.tagName === "TEXTAREA" ||
        target!.tagName === "SELECT" ||
        target!.isContentEditable);

    if (
      (mod && !e.altKey && (e.key === "/" || e.key === "?")) ||
      (!mod && !e.altKey && e.key === "?" && !isTypingTarget)
    ) {
      e.preventDefault();
      setShowShortcuts((prev) => !prev);
      return;
    }

    // ⌘⇧T / Ctrl+Shift+T -> Open / toggle Threads view
    if (mod && e.shiftKey && !e.altKey && key === "t") {
      e.preventDefault();
      setMainView((prev) => (prev === "threads" ? "channel" : "threads"));
      setOpenThreadId(null);
      return;
    }

    // ⌘⇧D / Ctrl+Shift+D -> Toggle Sidebar
    if (mod && e.shiftKey && !e.altKey && key === "d") {
      e.preventDefault();
      setSidebarCollapsed((prev) => !prev);
      return;
    }

    // ⌘⇧H / Ctrl+Shift+H -> Start / Join or Leave Voice Jam (Slack Huddle)
    if (mod && e.shiftKey && !e.altKey && key === "h") {
      e.preventDefault();
      if (joinedJam) {
        setJoinedJam(null);
      } else {
        void handleStartOrJoinJam();
      }
      return;
    }

    // ⌘U / Ctrl+U -> Attach / upload file
    if (mod && !e.shiftKey && !e.altKey && key === "u") {
      if (activeChannel && !uploading) {
        e.preventDefault();
        fileInputRef.current?.click();
      }
      return;
    }

    // ⌥↑ / ⌥↓ -> Prev / Next channel; ⌥⇧↑ / ⌥⇧↓ -> Prev / Next unread channel
    if (e.altKey && !mod && (e.key === "ArrowUp" || e.key === "ArrowDown")) {
      const ordered = [
        ...channels.filter((c) => c.kind === "public" || c.kind === "private"),
        ...channels.filter((c) => c.kind === "dm" || c.kind === "group_dm"),
      ];
      if (ordered.length === 0) return;
      e.preventDefault();
      const dir = e.key === "ArrowDown" ? 1 : -1;
      const curIdx = Math.max(0, ordered.findIndex((c) => c.id === activeChannelId));
      if (e.shiftKey) {
        for (let step = 1; step <= ordered.length; step++) {
          const cand = ordered[(curIdx + dir * step + ordered.length) % ordered.length];
          if ((unreadByChannel[cand.id] ?? 0) > 0) {
            setMainView("channel");
            setActiveChannelId(cand.id);
            setOpenThreadId(null);
            return;
          }
        }
        return;
      }
      const next = ordered[(curIdx + dir + ordered.length) % ordered.length];
      setMainView("channel");
      setActiveChannelId(next.id);
      setOpenThreadId(null);
      return;
    }

    // ⌥1–⌥9 -> Switch workspace 1–9
    if (e.altKey && !mod && !e.shiftKey && /^[1-9]$/.test(e.key)) {
      const idx = Number(e.key) - 1;
      const targetWs = workspaces[idx];
      if (targetWs && targetWs.id !== workspace.id) {
        e.preventDefault();
        setActiveWorkspaceId(targetWs.id);
        setActiveChannelId("");
        setOpenThreadId(null);
        setJoinedJam(null);
        setMainView("channel");
        setActivityItems([]);
        setBookmarks([]);
      }
      return;
    }

    // ⇧Esc -> Mark ALL channels read
    if (e.key === "Escape" && e.shiftKey && !mod && !e.altKey) {
      e.preventDefault();
      void markAllChannelsRead();
      return;
    }

    // Esc -> Layered close (popovers -> modals -> thread -> mark active channel read)
    if (e.key === "Escape" && !mod && !e.altKey && !e.shiftKey) {
      if (quickSwitcherMode) {
        setQuickSwitcherMode(null);
        return;
      }
      if (showShortcuts) {
        setShowShortcuts(false);
        return;
      }
      if (showSearch) {
        setShowSearch(false);
        return;
      }
      if (showNewChannel) {
        setShowNewChannel(false);
        return;
      }
      if (showSpawnAgent) {
        setShowSpawnAgent(false);
        return;
      }
      if (showAddMember) {
        setShowAddMember(false);
        return;
      }
      if (showWsMenu) {
        setShowWsMenu(false);
        return;
      }
      if (emojiTarget) {
        setEmojiTarget(null);
        return;
      }
      if (editingMsgId) {
        setEditingMsgId(null);
        setEditingDraft("");
        return;
      }
      if (openThreadId) {
        setOpenThreadId(null);
        return;
      }
      if (detailsTab) {
        setDetailsTab(null);
        return;
      }
      if (activeChannelId) {
        setUnreadByChannel((prev) => {
          if (!prev[activeChannelId]) return prev;
          const copy = { ...prev };
          delete copy[activeChannelId];
          return copy;
        });
        setUnreadDividerByChannel((prev) => {
          if (!prev[activeChannelId]) return prev;
          const copy = { ...prev };
          delete copy[activeChannelId];
          return copy;
        });
      }
    }
  };

  if (probing) {
    return (
      <div className="auth-page">
        <div style={{ color: "var(--text-secondary)", fontSize: 14 }}>Loading Awen...</div>
      </div>
    );
  }

  if (!session) {
    return (
      <AuthScreen
        initialServerUrl=""
        authProbe={authProbe}
        onAuthenticated={(cfg) => {
          if (cfg.mode === "token") {
            localStorage.setItem(SESSION_KEY, JSON.stringify(cfg));
          }
          setSession(cfg);
        }}
      />
    );
  }

  if (bootError) {
    return (
      <div className="auth-page">
        <div className="auth-card">
          <h2 className="auth-title" style={{ marginBottom: 10 }}>
            Connection Issue
          </h2>
          <div className="error-banner">{bootError}</div>
          <p className="auth-subtitle">
            Make sure <code>awen-server</code> is reachable, or sign in again.
          </p>
          <button type="button" className="btn btn-primary btn-full" onClick={() => void handleSignOut()}>
            Back to Sign In
          </button>
        </div>
      </div>
    );
  }

  const roomChannels = channels.filter((c) => c.kind === "public" || c.kind === "private");
  const dmChannels = channels.filter((c) => c.kind === "dm" || c.kind === "group_dm");
  const humans = actors.filter((a) => a.kind === "human");
  const agents = actors.filter((a) => a.kind === "agent");
  const typingNames = Object.keys(typingByChannel[activeChannelId] ?? {}).map(
    (aid) => actorsById[aid]?.display_name ?? aid,
  );
  const hasDrawer = Boolean(joinedJam || openThreadRoot || (detailsTab && activeChannel && mainView === "channel"));

  return (
    <div className={`app-shell ${hasDrawer ? "with-drawer" : ""} ${sidebarCollapsed ? "sidebar-collapsed" : ""}`}>
      {/* Left Sidebar */}
      {!sidebarCollapsed && (
      <aside className="sidebar">
        <div className="sidebar-header" ref={wsMenuRef}>
          <button
            type="button"
            className={`ws-trigger ${showWsMenu ? "open" : ""}`}
            onClick={() => setShowWsMenu((v) => !v)}
            title={wsStatus === "connected" ? `${workspace?.name ?? "Workspace"} (Connected)` : `${workspace?.name ?? "Workspace"} (${wsStatus})`}
          >
            <span className="ws-monogram">
              {(workspace?.name ?? "A").trim().slice(0, 1).toUpperCase()}
              <span className={`ws-monogram-dot ${wsStatus}`} />
            </span>
            <span className="ws-trigger-name">{workspace?.name ?? "Loading..."}</span>
            <ChevronDown size={15} className={`ws-trigger-caret ${showWsMenu ? "open" : ""}`} />
          </button>

          {showWsMenu && (
            <div className="ws-menu" role="menu">
              <div className="ws-menu-label">Workspaces</div>
              {workspaces.map((w) => {
                const active = w.id === workspace?.id;
                return (
                  <button
                    key={w.id}
                    type="button"
                    role="menuitem"
                    className={`ws-menu-item ${active ? "active" : ""}`}
                    onClick={() => {
                      setShowWsMenu(false);
                      if (w.id !== workspace?.id) {
                        setActiveWorkspaceId(w.id);
                        setActiveChannelId("");
                        setOpenThreadId(null);
                        setDetailsTab(null);
                        setJoinedJam(null);
                        setMainView("channel");
                        setActivityItems([]);
                        setBookmarks([]);
                      }
                    }}
                  >
                    <span className="ws-monogram sm">{w.name.trim().slice(0, 1).toUpperCase()}</span>
                    <span className="ws-menu-item-text">
                      <span className="ws-menu-item-name">{w.name}</span>
                      {w.role && <span className="ws-menu-item-role">{w.role}</span>}
                    </span>
                    {active && <Check size={14} className="ws-menu-check" />}
                  </button>
                );
              })}

              <div className="ws-menu-divider" />
              <div className="ws-menu-status">
                <span className={`status-dot ${wsStatus}`} />
                <span>{wsStatus === "connected" ? "Connected · Live" : `Realtime: ${wsStatus}`}</span>
              </div>
              {authProbe?.visiofficeOrgs && authProbe.accountsConsoleUrl && (
                <a
                  href={authProbe.accountsConsoleUrl}
                  target="_blank"
                  rel="noreferrer"
                  className="ws-menu-link"
                  onClick={() => setShowWsMenu(false)}
                >
                  <span>Manage organisations</span>
                  <ExternalLink size={12} />
                </a>
              )}
            </div>
          )}
        </div>

        <button
          type="button"
          className="sidebar-search-btn"
          onClick={() => setQuickSwitcherMode("all")}
          title="Quick Switcher (⌘K) · Search messages (⌘G)"
        >
          <span style={{ display: "flex", alignItems: "center", gap: 7 }}>
            <Search size={13} /> Jump to...
          </span>
          <span className="kbd">⌘K</span>
        </button>

        <div className="sidebar-scroll">
          <button
            type="button"
            className={`nav-item threads-nav-btn ${mainView === "threads" ? "active" : ""}`}
            onClick={() => {
              setMainView("threads");
              setOpenThreadId(null);
              setDetailsTab(null);
            }}
            title="All your threads (⌘⇧T)"
          >
            <MessageSquare size={14} />
            <span className="nav-label">Threads</span>
          </button>

          <button
            type="button"
            className={`nav-item threads-nav-btn ${mainView === "activity" ? "active" : ""}`}
            onClick={() => {
              setMainView("activity");
              setOpenThreadId(null);
            }}
            title="Mentions and reactions"
          >
            <Bell size={14} />
            <span className="nav-label">Activity</span>
          </button>

          <button
            type="button"
            className={`nav-item threads-nav-btn ${mainView === "later" ? "active" : ""}`}
            onClick={() => {
              setMainView("later");
              setOpenThreadId(null);
            }}
            title="Saved messages for later"
          >
            <Bookmark size={14} />
            <span className="nav-label">Later</span>
            {bookmarks.length > 0 && <span className="nav-count-pill">{bookmarks.length}</span>}
          </button>

          <div className="section-header" style={{ marginTop: 8 }}>
            <span>Channels</span>
            <button type="button" className="icon-btn" title="New Channel" onClick={() => setShowNewChannel(true)}>
              <Plus size={14} />
            </button>
          </div>
          {roomChannels.map((ch) => {
            const unread = unreadByChannel[ch.id] ?? 0;
            const liveJam = activeJamByChannel[ch.id];
            const isMuted = mutedSet.has(ch.id);
            const isActive = mainView === "channel" && ch.id === activeChannelId;
            const hasDraft = !isActive && draftChannelIds.has(ch.id);
            return (
              <button
                key={ch.id}
                type="button"
                className={`nav-item ${isActive ? "active" : ""} ${isMuted ? "muted" : ""}`}
                onClick={() => {
                  setMainView("channel");
                  setActiveChannelId(ch.id);
                  setOpenThreadId(null);
                }}
              >
                {ch.kind === "private" ? <Lock size={14} /> : <Hash size={14} />}
                <span className="nav-label">{ch.name}</span>
                {hasDraft && (
                  <span className="draft-icon" title="Unsent draft" aria-label="Unsent draft">
                    <Pencil size={11} />
                  </span>
                )}
                {isMuted && <BellOff size={12} className="muted-icon" />}
                {liveJam && <Radio size={13} color="#22c55e" />}
                {unread > 0 && <span className={`unread-pill ${isMuted ? "muted" : ""}`}>{unread}</span>}
              </button>
            );
          })}

          {dmChannels.length > 0 && (
            <>
              <div className="section-header" style={{ marginTop: 10 }}>
                <span>Direct Messages</span>
              </div>
              {dmChannels.map((ch) => {
                const unread = unreadByChannel[ch.id] ?? 0;
                const isMuted = mutedSet.has(ch.id);
                const isActive = mainView === "channel" && ch.id === activeChannelId;
                const hasDraft = !isActive && draftChannelIds.has(ch.id);
                const peerIds = getDmPeerIds(ch, me?.id);
                const singlePeer = peerIds.length === 1 ? actorsById[peerIds[0]] : undefined;
                const dmDotClass = singlePeer
                  ? onlineActorIds.has(singlePeer.id)
                    ? "online"
                    : singlePeer.kind === "agent"
                      ? "agent"
                      : "offline"
                  : peerIds.some((id) => onlineActorIds.has(id))
                    ? "online"
                    : "offline";
                const dmDotTitle =
                  dmDotClass === "online" ? "Online" : dmDotClass === "agent" ? "AI Agent" : "Offline";
                return (
                  <button
                    key={ch.id}
                    type="button"
                    className={`nav-item ${isActive ? "active" : ""} ${isMuted ? "muted" : ""}`}
                    onClick={() => {
                      setMainView("channel");
                      setActiveChannelId(ch.id);
                      setOpenThreadId(null);
                    }}
                  >
                    <span className="dm-icon-wrap" title={dmDotTitle}>
                      <MessageCircle size={14} />
                      <span className={`presence-dot sm ${dmDotClass}`} />
                    </span>
                    <span className="nav-label">{ch.name}</span>
                    {hasDraft && (
                      <span className="draft-icon" title="Unsent draft" aria-label="Unsent draft">
                        <Pencil size={11} />
                      </span>
                    )}
                    {isMuted && <BellOff size={12} className="muted-icon" />}
                    {unread > 0 && <span className={`unread-pill ${isMuted ? "muted" : ""}`}>{unread}</span>}
                  </button>
                );
              })}
            </>
          )}

          <div className="section-header" style={{ marginTop: 10 }}>
            <span>AI Agents ({agents.length})</span>
            {me?.kind === "human" && (
              <button type="button" className="icon-btn" title="Spawn AI Agent" onClick={() => setShowSpawnAgent(true)}>
                <Plus size={14} />
              </button>
            )}
          </div>
          {agents.length === 0 ? (
            <div style={{ padding: "4px 8px", fontSize: 12, color: "var(--text-muted)" }}>
              No agents yet — click + to spawn one.
            </div>
          ) : (
            agents.map((a) => {
              const isOnline = onlineActorIds.has(a.id);
              const statusLine = formatActorStatus(a);
              return (
                <button
                  key={a.id}
                  type="button"
                  className={`actor-row actor-btn ${a.status === "revoked" ? "revoked" : ""}`}
                  title={statusLine ? `${a.display_name} · ${statusLine}` : "Click to DM agent"}
                  onClick={() => void openDirectMessage(a)}
                >
                  <span className="avatar-wrap">
                    <div className="avatar agent">
                      <Bot size={13} />
                    </div>
                    <span
                      className={`presence-dot ${isOnline ? "online" : "agent"}`}
                      title={isOnline ? "Online" : "AI Agent"}
                    />
                  </span>
                  <span className="actor-meta">
                    <span className="actor-top">
                      <span className="nav-label">{a.display_name}</span>
                      <span className="badge badge-agent">@{a.handle}</span>
                    </span>
                    {statusLine && <span className="actor-status-line">{statusLine}</span>}
                  </span>
                </button>
              );
            })
          )}

          <div className="section-header" style={{ marginTop: 10 }}>
            <span>People ({humans.length})</span>
            {authProbe?.visiofficeOrgs && authProbe.accountsConsoleUrl && (
              <a
                href={authProbe.accountsConsoleUrl}
                target="_blank"
                rel="noreferrer"
                className="icon-btn"
                title="Manage people & invites on accounts.visioffice.app"
              >
                <ExternalLink size={12} />
              </a>
            )}
          </div>
          {humans.map((h) => {
            const isOnline = onlineActorIds.has(h.id) || (h.id === me?.id && wsStatus === "connected");
            const statusLine = formatActorStatus(h);
            return (
              <button
                key={h.id}
                type="button"
                className={`actor-row actor-btn ${h.status === "revoked" ? "revoked" : ""}`}
                title={
                  statusLine
                    ? `${h.display_name} (${isOnline ? "Online" : "Offline"}) · ${statusLine}`
                    : h.id === me?.id
                      ? `You (${isOnline ? "Online" : "Offline"})`
                      : `Click to DM ${h.display_name} (${isOnline ? "Online" : "Offline"})`
                }
                onClick={() => void openDirectMessage(h)}
              >
                <span className="avatar-wrap">
                  <div className="avatar">{h.display_name.slice(0, 1).toUpperCase()}</div>
                  <span
                    className={`presence-dot ${isOnline ? "online" : "offline"}`}
                    title={isOnline ? "Online" : "Offline"}
                  />
                </span>
                <span className="actor-meta">
                  <span className="actor-top">
                    <span className="nav-label">{h.display_name}</span>
                    <span style={{ fontSize: 11, color: "var(--text-muted)", flexShrink: 0 }}>@{h.handle}</span>
                  </span>
                  {statusLine && <span className="actor-status-line">{statusLine}</span>}
                </span>
              </button>
            );
          })}
        </div>

        <div className="sidebar-footer">
          <div style={{ display: "flex", alignItems: "center", gap: 8, minWidth: 0 }}>
            <span className="avatar-wrap">
              <div className={`avatar ${me?.kind === "agent" ? "agent" : ""}`}>
                {(me?.display_name ?? "?").slice(0, 1).toUpperCase()}
              </div>
              <span
                className={`presence-dot ${
                  wsStatus === "connected" || (me && onlineActorIds.has(me.id))
                    ? "online"
                    : wsStatus === "connecting"
                      ? "connecting"
                      : "offline"
                }`}
                title={
                  wsStatus === "connected"
                    ? "Online"
                    : wsStatus === "connecting"
                      ? "Connecting..."
                      : "Offline"
                }
              />
            </span>
            <div style={{ minWidth: 0 }}>
              <div style={{ fontSize: 12.5, fontWeight: 600, overflow: "hidden", textOverflow: "ellipsis" }}>
                {me?.display_name ?? "..."}
              </div>
              <div
                style={{
                  fontSize: 11,
                  color: "var(--text-muted)",
                  whiteSpace: "nowrap",
                  overflow: "hidden",
                  textOverflow: "ellipsis",
                }}
                title={formatActorStatus(me) || `@${me?.handle ?? ""} · Use /status <text> to set status`}
              >
                {formatActorStatus(me) || `@${me?.handle ?? ""}`}
              </div>
            </div>
          </div>
          <div style={{ display: "flex", alignItems: "center", gap: 4 }}>
            <button
              type="button"
              className="icon-btn"
              title="Keyboard Shortcuts (? or ⌘/)"
              onClick={() => setShowShortcuts(true)}
            >
              <HelpCircle size={15} />
            </button>
            <button type="button" className="icon-btn" title="Sign Out" onClick={() => void handleSignOut()}>
              <LogOut size={15} />
            </button>
          </div>
        </div>
      </aside>
      )}

      {/* Main Stage: Global Threads / Activity / Later View OR Active Channel */}
      {mainView === "threads" ? (
        <ThreadsView
          threads={threadsList}
          loading={threadsLoading}
          actorsById={actorsById}
          sidebarCollapsed={sidebarCollapsed}
          onShowSidebar={() => setSidebarCollapsed(false)}
          onRefresh={() => void refreshThreads()}
          onOpenChannel={(cid) => {
            setMainView("channel");
            setActiveChannelId(cid);
            setOpenThreadId(null);
          }}
          onOpenThread={(cid, rootId) => {
            setMainView("channel");
            setActiveChannelId(cid);
            setJoinedJam(null);
            setDetailsTab(null);
            setOpenThreadId(rootId);
          }}
          onReplyInThread={async (cid, rootId, body, alsoSend) => {
            if (!api) return;
            await api.postMessage(cid, body, {
              thread_root_id: rootId,
              also_send_to_channel: alsoSend,
            });
            await refreshThreads();
          }}
          onMentionClick={(handle) => {
            const target = actors.find((a) => a.handle.toLowerCase() === handle);
            if (target && target.id !== me?.id) {
              setMainView("channel");
              void openDirectMessage(target);
            }
          }}
          onChannelClick={(chName) => {
            const target = channels.find((c) => c.name.toLowerCase() === chName);
            if (target) {
              setMainView("channel");
              setActiveChannelId(target.id);
              setOpenThreadId(null);
            }
          }}
        />
      ) : mainView === "activity" ? (
        <ActivityView
          items={activityItems}
          loading={activityLoading}
          actorsById={actorsById}
          currentHandle={me?.handle}
          knownHandles={knownHandles}
          knownChannels={knownChannels}
          sidebarCollapsed={sidebarCollapsed}
          onShowSidebar={() => setSidebarCollapsed(false)}
          onRefresh={() => void refreshActivity()}
          onJumpToItem={(item) => {
            setMainView("channel");
            setActiveChannelId(item.channel_id);
            setJoinedJam(null);
            if (item.message.thread_root_id) {
              setOpenThreadId(item.message.thread_root_id);
            } else {
              setOpenThreadId(null);
            }
          }}
          onMentionClick={(handle) => {
            const target = actors.find((a) => a.handle.toLowerCase() === handle);
            if (target && target.id !== me?.id) {
              setMainView("channel");
              void openDirectMessage(target);
            }
          }}
          onChannelClick={(chName) => {
            const target = channels.find((c) => c.name.toLowerCase() === chName);
            if (target) {
              setMainView("channel");
              setActiveChannelId(target.id);
              setOpenThreadId(null);
            }
          }}
        />
      ) : mainView === "later" ? (
        <LaterView
          bookmarks={bookmarks}
          loading={bookmarksLoading}
          actorsById={actorsById}
          currentHandle={me?.handle}
          knownHandles={knownHandles}
          knownChannels={knownChannels}
          sidebarCollapsed={sidebarCollapsed}
          onShowSidebar={() => setSidebarCollapsed(false)}
          onRefresh={() => void refreshBookmarks()}
          onJumpToBookmark={(bm) => {
            setMainView("channel");
            setActiveChannelId(bm.channel_id);
            setJoinedJam(null);
            if (bm.message.thread_root_id) {
              setOpenThreadId(bm.message.thread_root_id);
            } else {
              setOpenThreadId(null);
            }
          }}
          onRemoveBookmark={(msgId) => void toggleBookmark(msgId)}
          onMentionClick={(handle) => {
            const target = actors.find((a) => a.handle.toLowerCase() === handle);
            if (target && target.id !== me?.id) {
              setMainView("channel");
              void openDirectMessage(target);
            }
          }}
          onChannelClick={(chName) => {
            const target = channels.find((c) => c.name.toLowerCase() === chName);
            if (target) {
              setMainView("channel");
              setActiveChannelId(target.id);
              setOpenThreadId(null);
            }
          }}
        />
      ) : (
      <main className="main-stage" onDragOver={(e) => e.preventDefault()} onDrop={handleDrop}>
        <header className="channel-header">
          <div className="channel-title-wrap">
            {sidebarCollapsed && (
              <button
                type="button"
                className="icon-btn"
                title="Show Sidebar (⌘⇧D)"
                onClick={() => setSidebarCollapsed(false)}
              >
                <PanelLeft size={16} />
              </button>
            )}
            {activeChannel?.kind === "dm" || activeChannel?.kind === "group_dm" ? (
              <MessageCircle size={16} />
            ) : activeChannel?.kind === "private" ? (
              <Lock size={16} />
            ) : (
              <Hash size={16} />
            )}
            <span className="channel-name">{activeChannel?.name ?? "Select a channel"}</span>
            {activeChannel?.topic && <span className="channel-topic">— {activeChannel.topic}</span>}
          </div>

          {activeChannel && (
            <div className="header-actions">
              <button
                type="button"
                className="icon-btn"
                title={
                  mutedSet.has(activeChannel.id)
                    ? "Channel muted (click to unmute)"
                    : notifsEnabled
                      ? "Desktop notifications on (click to pause)"
                      : "Enable desktop notifications"
                }
                onClick={() => {
                  if (mutedSet.has(activeChannel.id)) {
                    toggleChannelMute(activeChannel.id, false);
                    setSlashNotice({ kind: "info", text: `Unmuted #${activeChannel.name}.` });
                  } else {
                    void toggleDesktopNotifications();
                  }
                }}
              >
                {mutedSet.has(activeChannel.id) || !notifsEnabled ? (
                  <BellOff size={15} />
                ) : (
                  <Bell size={15} color="#86efac" />
                )}
              </button>
              {activePins.length > 0 && (
                <button
                  type="button"
                  className={`btn btn-sm ${detailsTab === "pins" && !joinedJam && !openThreadRoot ? "btn-active" : ""}`}
                  title="Pinned messages"
                  onClick={() => toggleDetailsDrawer("pins")}
                >
                  <Pin size={13} /> {activePins.length}
                </button>
              )}
              {(activeChannel.kind === "public" || activeChannel.kind === "private") && (
                <button type="button" className="btn btn-sm" onClick={() => setShowAddMember(true)}>
                  <UserPlus size={14} /> Add Member
                </button>
              )}
              <button
                type="button"
                className={`btn btn-sm ${activeJamInChannel ? "btn-green" : ""}`}
                onClick={() => void handleStartOrJoinJam()}
              >
                <Radio size={14} /> {activeJamInChannel ? "Join Live Jam" : "Start Jam"}
              </button>
              <button
                type="button"
                className={`icon-btn ${detailsTab && !joinedJam && !openThreadRoot ? "active" : ""}`}
                title="Channel details (Pins, Members, Files)"
                onClick={() => toggleDetailsDrawer(detailsTab ?? "pins")}
              >
                <Info size={16} />
              </button>
            </div>
          )}
        </header>

        {activeJamInChannel && !joinedJam && (
          <div className="jam-banner">
            <span style={{ display: "flex", alignItems: "center", gap: 8 }}>
              <Radio size={15} color="#22c55e" />
              <strong>{activeJamInChannel.title}</strong> is live with AI transcription enabled.
            </span>
            <button type="button" className="btn btn-green btn-sm" onClick={() => void handleStartOrJoinJam()}>
              Join Jam
            </button>
          </div>
        )}

        <div className="messages-scroll" ref={messagesScrollRef} onScroll={handleMessagesScroll}>
          {activeChannelId && activeMessages.length > 0 && hasMoreByChannel[activeChannelId] && (
            <div className="load-older-bar">
              <button
                type="button"
                className="btn btn-sm"
                disabled={loadingOlder}
                onClick={() => void loadOlderMessages(activeChannelId)}
              >
                {loadingOlder ? "Loading older messages..." : "Load older messages"}
              </button>
            </div>
          )}
          {activeMessages.length === 0 ? (
            <div className="empty-state">
              <h3>Welcome to {activeChannel?.kind === "dm" ? activeChannel.name : `#${activeChannel?.name ?? "awen"}`}</h3>
              <p>
                Post a message (Markdown &amp; fenced code supported), drag/paste files, start a LiveKit Jam, or spawn an
                AI agent via <code>awen mcp</code>.
              </p>
            </div>
          ) : (
            activeMessages.map((msg) => {
              const author = actorsById[msg.author_id];
              const isAgent = author?.kind === "agent";
              const msgReactions = reactionsByMsg[msg.id] ?? [];
              const grouped = new Map<string, { count: number; mine: boolean }>();
              for (const r of msgReactions) {
                const cur = grouped.get(r.emoji) ?? { count: 0, mine: false };
                cur.count += 1;
                if (r.actor_id === me?.id) cur.mine = true;
                grouped.set(r.emoji, cur);
              }

              const isUnreadDivider = activeChannelId && unreadDividerByChannel[activeChannelId] === msg.id;
              const isEmojiOpen = emojiTarget?.kind === "message" && emojiTarget.messageId === msg.id;
              const isPinned = pinnedMessageIds.has(msg.id);
              const isBookmarked = bookmarkedIds.has(msg.id);

              return (
                <div key={msg.id}>
                  {isUnreadDivider && (
                    <div className="unread-divider">
                      <span>New messages</span>
                    </div>
                  )}
                  <div
                    data-msg-id={msg.id}
                    className={`message-card ${isAgent ? "from-agent" : ""} ${isPinned ? "is-pinned" : ""} ${highlightedMsgId === msg.id ? "msg-highlight" : ""}`}
                  >
                    <div className={`avatar lg ${isAgent ? "agent" : ""}`}>
                      {isAgent ? <Bot size={16} /> : (author?.display_name ?? "?").slice(0, 1).toUpperCase()}
                    </div>
                    <div className="message-content">
                      {isPinned && (
                        <button
                          type="button"
                          className="pinned-indicator"
                          title="View all pinned messages"
                          onClick={() => toggleDetailsDrawer("pins")}
                        >
                          <Pin size={11} />
                          <span>Pinned</span>
                        </button>
                      )}
                      {msg.thread_root_id && msg.also_send_to_channel && (
                        <button
                          type="button"
                          className="broadcast-banner"
                          onClick={() => {
                            setJoinedJam(null);
                            setDetailsTab(null);
                            setOpenThreadId(msg.thread_root_id!);
                            void jumpToMessage(
                              { channelId: msg.channel_id, messageId: msg.thread_root_id! },
                              { keepThread: true },
                            );
                          }}
                        >
                          <MessageSquare size={12} />
                          <span>
                            replied to a thread:{" "}
                            <strong>
                              {(activeMessages.find((m) => m.id === msg.thread_root_id)?.body ?? "View thread").slice(
                                0,
                                68,
                              )}
                            </strong>
                          </span>
                        </button>
                      )}
                      <div className="message-meta">
                        <span className="message-author">{author?.display_name ?? msg.author_id}</span>
                        {isAgent && (
                          <span className="badge badge-agent">
                            <Bot size={10} /> Agent
                          </span>
                        )}
                        <span className="message-time">{formatTime(msg.created_at)}</span>
                        {msg.edited_at ? <span className="message-time">(edited)</span> : null}
                      </div>

                      {editingMsgId === msg.id ? (
                        <div style={{ display: "flex", gap: 6, marginTop: 4 }}>
                          <input
                            className="input"
                            autoFocus
                            value={editingDraft}
                            onChange={(e) => setEditingDraft(e.target.value)}
                            onKeyDown={(e) => {
                              if (e.key === "Enter") void saveEdit(msg.id);
                              if (e.key === "Escape") setEditingMsgId(null);
                            }}
                          />
                          <button type="button" className="btn btn-primary btn-sm" onClick={() => void saveEdit(msg.id)}>
                            Save
                          </button>
                          <button type="button" className="btn btn-sm" onClick={() => setEditingMsgId(null)}>
                            Cancel
                          </button>
                        </div>
                      ) : (
                        msg.body && (
                          <MarkdownBody
                            text={msg.body}
                            currentHandle={me?.handle}
                            knownHandles={knownHandles}
                            knownChannels={knownChannels}
                            onMentionClick={(handle) => {
                              const target = actors.find((a) => a.handle.toLowerCase() === handle);
                              if (target && target.id !== me?.id) void openDirectMessage(target);
                            }}
                            onChannelClick={(chName) => {
                              const target = channels.find((c) => c.name.toLowerCase() === chName);
                              if (target) {
                                setActiveChannelId(target.id);
                                setOpenThreadId(null);
                              }
                            }}
                          />
                        )
                      )}

                      {msg.attachments && msg.attachments.length > 0 && (
                        <div className="attachments-grid">
                          {msg.attachments.map((att) =>
                            att.mime_type.startsWith("image/") && att.download_url ? (
                              <a
                                key={att.id}
                                href={att.download_url}
                                target="_blank"
                                rel="noreferrer"
                                className="attachment-image-link"
                                title={att.filename}
                              >
                                <img src={att.download_url} alt={att.filename} loading="lazy" />
                              </a>
                            ) : (
                              <a
                                key={att.id}
                                href={att.download_url || "#"}
                                target="_blank"
                                rel="noreferrer"
                                className="attachment-file-card"
                              >
                                <FileText size={15} color="#7c6cff" />
                                <span>{att.filename}</span>
                                <span style={{ color: "var(--text-muted)", fontSize: 11 }}>
                                  {formatBytes(att.byte_size)}
                                </span>
                              </a>
                            ),
                          )}
                        </div>
                      )}

                      {grouped.size > 0 && (
                        <div className="message-footer">
                          {Array.from(grouped.entries()).map(([emoji, info]) => (
                            <button
                              key={emoji}
                              type="button"
                              className={`reaction-pill ${info.mine ? "mine" : ""}`}
                              onClick={() => void toggleReaction(msg.id, emoji)}
                            >
                              <span>{emoji}</span>
                              <span>{info.count}</span>
                            </button>
                          ))}
                        </div>
                      )}
                      {msg.reply_count > 0 && !msg.thread_root_id && (
                        <button
                          type="button"
                          className="thread-bar"
                          onClick={() => {
                            setJoinedJam(null);
                            setDetailsTab(null);
                            setOpenThreadId(msg.id);
                          }}
                        >
                          <span className="thread-bar-avatars">
                            {(msg.thread_participant_ids && msg.thread_participant_ids.length > 0
                              ? msg.thread_participant_ids
                              : [msg.author_id]
                            ).map((pid) => {
                              const p = actorsById[pid];
                              const pAgent = p?.kind === "agent";
                              return (
                                <span
                                  key={pid}
                                  className={`thread-mini-av ${pAgent ? "agent" : ""}`}
                                  title={p?.display_name ?? pid}
                                >
                                  {pAgent ? <Bot size={10} /> : (p?.display_name ?? "?").slice(0, 1).toUpperCase()}
                                </span>
                              );
                            })}
                          </span>
                          <span className="thread-bar-count">
                            {msg.reply_count} {msg.reply_count === 1 ? "reply" : "replies"}
                          </span>
                          {msg.last_reply_at ? (
                            <span className="thread-bar-time">Last reply {formatRelativeTime(msg.last_reply_at)}</span>
                          ) : null}
                          <span className="thread-bar-cta">View thread →</span>
                        </button>
                      )}
                    </div>

                    <div className={`msg-hover-bar ${isEmojiOpen ? "pinned" : ""}`}>
                      {QUICK_REACTIONS.map((emoji) => (
                        <button
                          key={emoji}
                          type="button"
                          className="icon-btn"
                          title={`React ${emoji}`}
                          onClick={() => void toggleReaction(msg.id, emoji)}
                        >
                          <span style={{ fontSize: 13 }}>{emoji}</span>
                        </button>
                      ))}
                      <button
                        type="button"
                        className="icon-btn"
                        title="More reactions"
                        onClick={() =>
                          setEmojiTarget((cur) =>
                            cur?.kind === "message" && cur.messageId === msg.id
                              ? null
                              : { kind: "message", messageId: msg.id },
                          )
                        }
                      >
                        <SmilePlus size={14} />
                      </button>
                      <button
                        type="button"
                        className="icon-btn"
                        title="Reply in Thread"
                        onClick={() => {
                          setJoinedJam(null);
                          setDetailsTab(null);
                          setOpenThreadId(msg.id);
                        }}
                      >
                        <MessageSquare size={14} />
                      </button>
                      <button
                        type="button"
                        className={`icon-btn ${isPinned ? "pin-active" : ""}`}
                        title={isPinned ? "Unpin Message" : "Pin Message"}
                        onClick={() => void togglePinMessage(msg.id)}
                      >
                        <Pin size={14} />
                      </button>
                      <button
                        type="button"
                        className={`icon-btn ${isBookmarked ? "bookmarked" : ""}`}
                        title={isBookmarked ? "Remove from Later" : "Save for later"}
                        aria-pressed={isBookmarked}
                        onClick={() => void toggleBookmark(msg.id)}
                      >
                        <Bookmark size={14} fill={isBookmarked ? "currentColor" : "none"} />
                      </button>
                      {msg.author_id === me?.id && (
                        <>
                          <button
                            type="button"
                            className="icon-btn"
                            title="Edit Message"
                            onClick={() => {
                              setEditingMsgId(msg.id);
                              setEditingDraft(msg.body);
                            }}
                          >
                            <Pencil size={13} />
                          </button>
                          <button
                            type="button"
                            className="icon-btn"
                            title="Delete Message"
                            onClick={() => void api?.deleteMessage(msg.id)}
                          >
                            <Trash2 size={14} />
                          </button>
                        </>
                      )}
                      {isEmojiOpen && (
                        <EmojiPicker
                          align="right"
                          onSelect={(emoji) => void toggleReaction(msg.id, emoji)}
                          onClose={() => setEmojiTarget(null)}
                        />
                      )}
                    </div>
                  </div>
                </div>
              );
            })
          )}
          <div ref={messagesEndRef} />
        </div>

        <div className="composer-wrap">
          {slashNotice && (
            <div className={`slash-notice ${slashNotice.kind}`}>
              <div className="slash-notice-head">
                <span>
                  {slashNotice.kind === "help"
                    ? "Slash commands"
                    : slashNotice.kind === "who"
                      ? `People & Agents (${actors.filter((a) => a.status === "active").length})`
                      : slashNotice.kind === "error"
                        ? "Command error"
                        : "Awen"}
                </span>
                <button
                  type="button"
                  className="icon-btn"
                  style={{ width: 20, height: 20 }}
                  onClick={() => setSlashNotice(null)}
                >
                  <X size={12} />
                </button>
              </div>
              {slashNotice.kind === "help" ? (
                <div className="slash-help-grid">
                  {SLASH_COMMANDS.map((cmd) => (
                    <button
                      key={cmd.name}
                      type="button"
                      className="slash-help-row"
                      onClick={() => {
                        setSlashNotice(null);
                        applySlashSelection(cmd, false);
                      }}
                    >
                      <code className="slash-usage">{cmd.usage}</code>
                      <span className="slash-desc">{cmd.description}</span>
                    </button>
                  ))}
                </div>
              ) : slashNotice.kind === "who" ? (
                <div className="slash-help-grid">
                  {actors
                    .filter((a) => a.status === "active")
                    .map((a) => {
                      const isOnline = onlineActorIds.has(a.id) || (a.id === me?.id && wsStatus === "connected");
                      const dotClass = isOnline ? "online" : a.kind === "agent" ? "agent" : "offline";
                      const statusLine = formatActorStatus(a);
                      return (
                        <button
                          key={a.id}
                          type="button"
                          className="slash-help-row"
                          onClick={() => {
                            setSlashNotice(null);
                            if (a.id !== me?.id) void openDirectMessage(a);
                          }}
                        >
                          <span style={{ display: "inline-flex", alignItems: "center", gap: 7, minWidth: 0 }}>
                            <span className="avatar-wrap">
                              <span
                                className={`avatar ${a.kind === "agent" ? "agent" : ""}`}
                                style={{ width: 20, height: 20, fontSize: 10 }}
                              >
                                {a.kind === "agent" ? <Bot size={11} /> : a.display_name.slice(0, 1).toUpperCase()}
                              </span>
                              <span className={`presence-dot sm ${dotClass}`} />
                            </span>
                            <span style={{ fontWeight: 600, fontSize: 12.5 }}>{a.display_name}</span>
                            {statusLine && <span className="who-status-pill">{statusLine}</span>}
                          </span>
                          <span className="slash-desc">
                            @{a.handle} ·{" "}
                            {isOnline ? "Online" : a.kind === "agent" ? "AI Agent" : "Offline"}
                            {a.id === me?.id ? " · You" : ""}
                          </span>
                        </button>
                      );
                    })}
                </div>
              ) : (
                <div className="slash-notice-body">{slashNotice.text}</div>
              )}
            </div>
          )}

          {slashSuggestions.length > 0 && (
            <div className="slash-popover" role="listbox" aria-label="Slash commands">
              <div className="slash-popover-head">
                <span>Slash commands</span>
                <span className="slash-popover-hint">↑↓ navigate · Tab complete · Enter run</span>
              </div>
              {slashSuggestions.map((cmd, idx) => (
                <button
                  key={cmd.name}
                  type="button"
                  role="option"
                  aria-selected={idx === slashIndex}
                  className={`slash-item ${idx === slashIndex ? "active" : ""}`}
                  onMouseEnter={() => setSlashIndex(idx)}
                  onMouseDown={(e) => {
                    e.preventDefault();
                    applySlashSelection(cmd, true);
                  }}
                >
                  <code className="slash-usage">{cmd.usage}</code>
                  <span className="slash-desc">{cmd.description}</span>
                </button>
              ))}
            </div>
          )}

          {tokenMatch && tokenSuggestions.length > 0 && (
            <div className="slash-popover" role="listbox" aria-label={tokenMatch.trigger === "@" ? "Mentions" : "Channels"}>
              <div className="slash-popover-head">
                <span>{tokenMatch.trigger === "@" ? "Mention person or agent" : "Link channel"}</span>
                <span className="slash-popover-hint">↑↓ navigate · Tab/Enter insert</span>
              </div>
              {tokenSuggestions.map((item, idx) => (
                <button
                  key={item.id}
                  type="button"
                  role="option"
                  aria-selected={idx === tokenIndex}
                  className={`slash-item ${idx === tokenIndex ? "active" : ""}`}
                  onMouseEnter={() => setTokenIndex(idx)}
                  onMouseDown={(e) => {
                    e.preventDefault();
                    applyTokenSelection(item);
                  }}
                >
                  <span style={{ display: "inline-flex", alignItems: "center", gap: 8 }}>
                    {item.kind === "actor" ? (
                      <span className={`avatar ${item.isAgent ? "agent" : ""}`} style={{ width: 20, height: 20, fontSize: 10 }}>
                        {item.isAgent ? <Bot size={11} /> : item.label.slice(0, 1).toUpperCase()}
                      </span>
                    ) : item.isPrivate ? (
                      <Lock size={13} color="var(--text-secondary)" />
                    ) : (
                      <Hash size={13} color="var(--text-secondary)" />
                    )}
                    <span style={{ fontWeight: 600, fontSize: 13 }}>{item.label}</span>
                  </span>
                  <span className="slash-desc">{item.sub}</span>
                </button>
              ))}
            </div>
          )}

          {emojiTarget?.kind === "composer" && (
            <div className="composer-emoji-anchor">
              <EmojiPicker
                align="left"
                onSelect={(emoji) => insertEmojiAtCaret(emoji)}
                onClose={() => setEmojiTarget(null)}
              />
            </div>
          )}

          <div className="typing-bar">
            {uploadError ? (
              <span style={{ color: "#fca5a5" }}>{uploadError}</span>
            ) : uploading ? (
              <span>Uploading file...</span>
            ) : typingNames.length > 0 ? (
              `${typingNames.join(", ")} is typing...`
            ) : (
              ""
            )}
          </div>
          {pendingAttachments.length > 0 && (
            <div className="pending-attachments">
              {pendingAttachments.map((att) => (
                <span key={att.id} className="pending-chip">
                  <FileText size={12} />
                  <span>{att.filename}</span>
                  <button
                    type="button"
                    className="icon-btn"
                    style={{ width: 16, height: 16 }}
                    onClick={() =>
                      setPendingAttachmentsByChannel((prev) => {
                        const cur = prev[activeChannelId] ?? [];
                        const next = cur.filter((x) => x.id !== att.id);
                        if (next.length === 0) {
                          const copy = { ...prev };
                          delete copy[activeChannelId];
                          return copy;
                        }
                        return { ...prev, [activeChannelId]: next };
                      })
                    }
                  >
                    <X size={11} />
                  </button>
                </span>
              ))}
            </div>
          )}
          <div className="composer-box">
            <input
              ref={fileInputRef}
              type="file"
              multiple
              style={{ display: "none" }}
              onChange={(e) => {
                if (e.target.files) void handleFilesSelected(e.target.files);
                e.target.value = "";
              }}
            />
            <button
              type="button"
              className="icon-btn"
              title="Attach file or drag/paste image"
              disabled={!activeChannel || uploading}
              onClick={() => fileInputRef.current?.click()}
            >
              <Paperclip size={15} />
            </button>
            <button
              type="button"
              className="icon-btn"
              title="Insert emoji"
              disabled={!activeChannel}
              onClick={() =>
                setEmojiTarget((cur) => (cur?.kind === "composer" ? null : { kind: "composer" }))
              }
            >
              <Smile size={15} />
            </button>
            <textarea
              ref={composerInputRef}
              className="composer-input"
              rows={1}
              placeholder={
                activeChannel
                  ? `Message ${activeChannel.kind === "dm" ? activeChannel.name : `#${activeChannel.name}`} (/ commands, @ mention, # channel)`
                  : "Select a channel"
              }
              value={draft}
              onChange={(e) => {
                setDraft(e.target.value);
                setComposerCaret(e.target.selectionStart ?? e.target.value.length);
                setSlashDismissed(false);
                setTokenDismissed(false);
              }}
              onClick={(e) => setComposerCaret(e.currentTarget.selectionStart ?? draft.length)}
              onKeyUp={(e) => setComposerCaret(e.currentTarget.selectionStart ?? draft.length)}
              onKeyDown={onComposerKeyDown}
              onPaste={handlePaste}
              disabled={!activeChannel}
            />
            <button
              type="button"
              className="btn btn-primary btn-sm"
              disabled={!activeChannel || sending || uploading || (!draft.trim() && pendingAttachments.length === 0)}
              onClick={() => void sendMessage()}
            >
              <Send size={14} />
            </button>
          </div>
        </div>
      </main>
      )}

      {/* Right Context Drawer: LiveKit Jam OR Thread */}
      {joinedJam && api && me ? (
        <JamPanel
          api={api}
          me={me}
          jamSession={joinedJam}
          transcripts={jamTranscripts}
          onLeave={() => setJoinedJam(null)}
          onEnded={() => {
            setActiveJamByChannel((prev) => ({ ...prev, [joinedJam.jam.channel_id]: null }));
            setJoinedJam(null);
          }}
        />
      ) : openThreadRoot && api ? (
        <ThreadPanel
          api={api}
          root={openThreadRoot}
          channel={activeChannel ?? undefined}
          replies={threadReplies}
          actorsById={actorsById}
          reactionsByMsg={reactionsByMsg}
          meId={me?.id}
          draft={getDraftText(drafts, threadDraftKey(openThreadRoot.id))}
          onDraftChange={(rootId, text) => setDraftForKey(threadDraftKey(rootId), text)}
          onClearDraft={(rootId) => clearDraftForKey(threadDraftKey(rootId))}
          pendingAttachments={pendingAttachmentsByThread[openThreadRoot.id] ?? []}
          onPendingAttachmentsChange={updateThreadPendingAttachments}
          onMentionClick={(handle) => {
            const target = actors.find((a) => a.handle.toLowerCase() === handle);
            if (target && target.id !== me?.id) void openDirectMessage(target);
          }}
          onChannelClick={(chName) => {
            const target = channels.find((c) => c.name.toLowerCase() === chName);
            if (target) {
              setActiveChannelId(target.id);
              setOpenThreadId(null);
            }
          }}
          onToggleReaction={toggleReaction}
          onEditMessage={async (msgId, body) => {
            const updated = await api.editMessage(msgId, body);
            setMessagesByChannel((prev) => ({
              ...prev,
              [updated.channel_id]: (prev[updated.channel_id] ?? []).map((m) => (m.id === updated.id ? updated : m)),
            }));
            setThreadReplies((prev) => prev.map((r) => (r.id === updated.id ? updated : r)));
          }}
          onDeleteMessage={async (msgId) => {
            await api.deleteMessage(msgId);
          }}
          onSendReply={async (body, opts) => {
            const reply = await api.postMessage(openThreadRoot.channel_id, body, {
              thread_root_id: openThreadRoot.id,
              also_send_to_channel: opts.also_send_to_channel,
              attachment_ids: opts.attachment_ids,
            });
            setThreadReplies((prev) => (prev.some((r) => r.id === reply.id) ? prev : [...prev, reply]));
          }}
          onClose={() => setOpenThreadId(null)}
        />
      ) : detailsTab && activeChannel && api && mainView === "channel" ? (
        <ChannelDetailsDrawer
          api={api}
          channel={activeChannel}
          activeTab={detailsTab}
          onTabChange={setDetailsTab}
          pins={activePins}
          actorsById={actorsById}
          meId={me?.id}
          membersRefreshTick={membersRefreshTick}
          filesRefreshTick={filesRefreshTick}
          onUnpin={async (msgId) => {
            await api.unpinMessage(activeChannel.id, msgId);
            setPinsByChannel((prev) => ({
              ...prev,
              [activeChannel.id]: (prev[activeChannel.id] ?? []).filter((p) => p.message_id !== msgId),
            }));
          }}
          onOpenAddMember={() => setShowAddMember(true)}
          onOpenDirectMessage={(actor) => void openDirectMessage(actor)}
          onJumpToMessage={(messageId) => void jumpToMessage({ channelId: activeChannel.id, messageId })}
          onMentionClick={(handle) => {
            const target = actors.find((a) => a.handle.toLowerCase() === handle);
            if (target && target.id !== me?.id) void openDirectMessage(target);
          }}
          onChannelClick={(chName) => {
            const target = channels.find((c) => c.name.toLowerCase() === chName);
            if (target) {
              setActiveChannelId(target.id);
              setOpenThreadId(null);
            }
          }}
          onClose={() => setDetailsTab(null)}
        />
      ) : null}

      {/* Modals */}
      {showNewChannel && api && workspace && (
        <CreateChannelModal
          api={api}
          workspaceId={workspace.id}
          onCreated={(ch) => {
            setChannels((prev) => (prev.some((c) => c.id === ch.id) ? prev : [...prev, ch]));
            setActiveChannelId(ch.id);
          }}
          onClose={() => setShowNewChannel(false)}
        />
      )}

      {showSpawnAgent && api && workspace && (
        <SpawnAgentModal
          api={api}
          workspaceId={workspace.id}
          serverUrl={session.serverUrl}
          onSpawned={(actor) => setActors((prev) => [...prev, actor])}
          onClose={() => setShowSpawnAgent(false)}
        />
      )}

      {showAddMember && api && activeChannel && (
        <AddMemberModal
          api={api}
          channel={activeChannel}
          actors={actors}
          onClose={() => {
            setShowAddMember(false);
            setMembersRefreshTick((n) => n + 1);
          }}
        />
      )}

      {quickSwitcherMode && workspace && (
        <QuickSwitcherModal
          mode={quickSwitcherMode}
          channels={channels}
          actors={actors}
          meId={me?.id}
          activeChannelId={activeChannelId}
          unreadByChannel={unreadByChannel}
          draftChannelIds={draftChannelIds}
          onSelectChannel={(cid) => {
            setMainView("channel");
            setActiveChannelId(cid);
            setOpenThreadId(null);
          }}
          onStartDm={(actor) => void openDirectMessage(actor)}
          onSearchMessages={(q) => {
            setSearchInitialQuery(q);
            setShowSearch(true);
          }}
          onClose={() => setQuickSwitcherMode(null)}
        />
      )}

      {showShortcuts && <ShortcutsModal onClose={() => setShowShortcuts(false)} />}

      {showSearch && api && workspace && (
        <SearchModal
          api={api}
          workspaceId={workspace.id}
          channelsById={channelsById}
          initialQuery={searchInitialQuery}
          onSelectHit={(hit) => void jumpToMessage(hit)}
          onClose={() => {
            setShowSearch(false);
            setSearchInitialQuery("");
          }}
        />
      )}
    </div>
  );
}
