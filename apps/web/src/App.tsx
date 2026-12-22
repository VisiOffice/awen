import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type CSSProperties,
  type ClipboardEvent,
  type DragEvent,
  type KeyboardEvent,
  type MouseEvent as ReactMouseEvent,
} from "react";
import {
  Activity,
  ArrowDown,
  AtSign,
  Bell,
  BellOff,
  Bookmark,
  Bot,
  Check,
  CheckCircle2,
  ChevronDown,
  ChevronRight,
  ExternalLink,
  FileText,
  Hash,
  HelpCircle,
  Info,
  Lock,
  LogOut,
  Menu,
  MessageCircle,
  MessageSquare,
  Moon,
  PanelLeft,
  Paperclip,
  Pencil,
  Pin,
  Plus,
  Radio,
  Search,
  Send,
  Settings,
  Shield,
  Slash,
  Smile,
  SmilePlus,
  Star,
  Trash2,
  UserPlus,
  Users,
  X,
} from "lucide-react";
import { ActivityView } from "./components/ActivityView";
import { AdminModal } from "./components/AdminModal";
import { ActorAvatar, avatarColorForName, formatInitials } from "./components/Avatar";
import { setAvatarApi } from "./lib/avatars";
import { AgentDraftCard } from "./components/AgentDraftCard";
import { AgentProfileCard } from "./components/AgentProfileCard";
import { AgentSettingsModal } from "./components/AgentSettingsModal";
import {
  AcceptedSuggestionBanner,
  AgentSuggestionCard,
  type AcceptedSuggestionNotice,
} from "./components/AgentSuggestionCard";
import { AuthScreen } from "./components/AuthScreen";
import { AwenLogo } from "./components/AwenLogo";
import { ChannelDetailsDrawer, type ChannelDetailsTab } from "./components/ChannelDetailsDrawer";
import { CustomEmojiModal } from "./components/CustomEmojiModal";
import { EmojiPicker } from "./components/EmojiPicker";
import { ForwardMessageModal } from "./components/ForwardMessageModal";
import {
  FormattingToolbar,
  loadFmtBarVisible,
  prependQuoteReply,
  saveFmtBarVisible,
} from "./components/FormattingToolbar";
import { ImageLightbox, type LightboxImage } from "./components/ImageLightbox";
import { JamPanel } from "./components/JamPanel";
import { LaterView } from "./components/LaterView";
import { MarkdownBody, renderEmojiGlyph } from "./components/MarkdownBody";
import { MessageActionPill } from "./components/MessageActionPill";
import { MessageTimestamp, formatDateDivider, isSameLocalDay } from "./components/MessageTimestamp";
import {
  AddMemberModal,
  CreateChannelModal,
  SearchModal,
  SpawnAgentModal,
  type SearchHitSelection,
} from "./components/Modals";
import { NewDmModal } from "./components/NewDmModal";
import { NotificationMenu, formatDndUntil } from "./components/NotificationMenu";
import { QuickSwitcherModal, type QuickSwitcherMode } from "./components/QuickSwitcherModal";
import { ScheduledPopover } from "./components/ScheduledPopover";
import { ShortcutsModal } from "./components/ShortcutsModal";
import { ThreadPanel } from "./components/ThreadPanel";
import { ExternalThreadBadge } from "./components/ExternalThreadBadge";
import { ThreadsView } from "./components/ThreadsView";
import { UnfurlCards } from "./components/UnfurlCards";
import { AwenApi, AwenApiError, MAX_AVATAR_BYTES, SIGNED_OUT_EVENT } from "./lib/api";
import {
  agentStatusKey,
  formatAgentStatusVerb,
  formatSingleAgentStatus,
  getAgentRoleSummary,
} from "./lib/agents";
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
  AgentDraft,
  AgentProfile,
  AgentStatus,
  AgentStatusState,
  AgentSuggestion,
  Attachment,
  AuthSessionResponse,
  AwenEvent,
  BookmarkItem,
  Channel,
  ChannelNotifLevel,
  ChannelPin,
  CustomEmoji,
  Jam,
  JamJoinResponse,
  JamTranscript,
  LinkUnfurl,
  Message,
  Reaction,
  Reminder,
  ScheduledMessage,
  SessionConfig,
  ThreadSummary,
  Workspace,
  WsServerFrame,
} from "./lib/types";
import { UNKNOWN_ACTOR_NAME } from "./lib/types";
import { AwenSocket, type WsStatus } from "./lib/ws";
import {
  SLASH_COMMANDS,
  STANDARD_EMOJI_SHORTCODES,
  findComposerToken,
  formatScheduleTime,
  matchSlashAutocomplete,
  parseRemindArgs,
  parseSlashCommand,
  type SlashCommandDef,
} from "./lib/slash";

const SESSION_KEY = "awen_web_session_v1";
const NOTIFS_KEY = "awen_desktop_notifs_v1";
const SIDEBAR_WIDTH_KEY = "awen_sidebar_width_v1";
const DENSITY_KEY = "awen_density_v1";
const ONBOARDING_DISMISSED_PREFIX = "awen_onboarding_dismissed_v1:";

type UiDensity = "compact" | "comfortable" | "spacious";

function loadSidebarWidth(): number {
  try {
    const raw = Number(localStorage.getItem(SIDEBAR_WIDTH_KEY));
    if (Number.isFinite(raw) && raw >= 220 && raw <= 360) return Math.round(raw);
  } catch {
    // ignore storage errors
  }
  return 268;
}

function loadUiDensity(): UiDensity {
  try {
    const raw = localStorage.getItem(DENSITY_KEY);
    if (raw === "compact" || raw === "comfortable" || raw === "spacious") return raw;
  } catch {
    // ignore storage errors
  }
  return "comfortable";
}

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

/** After this long without input, a person shows as away (same as the desktop app). */
const AWAY_AFTER_MS = 10 * 60 * 1000;

type PresenceState = "online" | "away" | "offline";

function presenceOf(id: string, online: Set<string>, away: Set<string>): PresenceState {
  if (!online.has(id)) return "offline";
  return away.has(id) ? "away" : "online";
}

const PRESENCE_LABEL: Record<PresenceState, string> = { online: "Online", away: "Away", offline: "Offline" };

function getDmPeerIds(ch: Channel, meId?: string): string[] {
  if (!ch.dm_key || !ch.dm_key.startsWith("dm:")) return [];
  const all = ch.dm_key.slice(3).split(",").filter(Boolean);
  const peers = all.filter((id) => id !== meId);
  return peers.length > 0 ? peers : all;
}

function getDmParticipantCount(ch: Channel): number {
  if (ch.dm_key && ch.dm_key.startsWith("dm:")) {
    const count = ch.dm_key.slice(3).split(",").filter(Boolean).length;
    if (count > 0) return count;
  }
  if (ch.kind === "group_dm") {
    const nameCount = ch.name
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean).length;
    return nameCount > 0 ? nameCount + 1 : 3;
  }
  return 2;
}

function parseDndDurationMinutes(raw: string): number | "off" | null {
  const token = raw.trim().toLowerCase();
  if (!token) return null;
  if (token === "off" || token === "clear" || token === "0" || token === "resume") {
    return "off";
  }
  const match = /^(\d+)\s*(m|min|mins|minute|minutes|h|hr|hrs|hour|hours)?$/.exec(token);
  if (!match) return null;
  const amount = Number.parseInt(match[1], 10);
  if (!Number.isFinite(amount) || amount <= 0) return "off";
  const unit = match[2] ?? "m";
  if (unit.startsWith("h")) {
    return Math.min(amount * 60, 7 * 24 * 60);
  }
  return Math.min(amount, 7 * 24 * 60);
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

function parseUrlPath(): { orgSlug: string; channelName: string; messageId: string; threadId: string } {
  const parts = window.location.pathname.split("/").filter(Boolean);
  const params = new URLSearchParams(window.location.search);
  const messageId = params.get("msg")?.trim() ?? "";
  const threadId = params.get("thread")?.trim() ?? "";
  if (parts.length === 0) return { orgSlug: "", channelName: "", messageId, threadId };
  const orgSlug = decodeURIComponent(parts[0]);
  const channelName = parts[1] === "c" && parts[2] ? decodeURIComponent(parts[2]) : "";
  return { orgSlug, channelName, messageId, threadId };
}

async function copyTextToClipboard(text: string): Promise<boolean> {
  try {
    if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
      await navigator.clipboard.writeText(text);
      return true;
    }
  } catch {
    // fallback below
  }
  try {
    const ta = document.createElement("textarea");
    ta.value = text;
    ta.style.position = "fixed";
    ta.style.opacity = "0";
    document.body.appendChild(ta);
    ta.select();
    const ok = document.execCommand("copy");
    document.body.removeChild(ta);
    return ok;
  } catch {
    return false;
  }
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
  const [signedOut, setSignedOut] = useState(false);
  const [me, setMe] = useState<Actor | null>(null);
  const [workspaces, setWorkspaces] = useState<Workspace[]>([]);
  const [activeWorkspaceId, setActiveWorkspaceId] = useState<string>("");
  const [actors, setActors] = useState<Actor[]>([]);
  const [customEmoji, setCustomEmoji] = useState<CustomEmoji[]>([]);
  const [onlineActorIds, setOnlineActorIds] = useState<Set<string>>(() => new Set());
  const [awayActorIds, setAwayActorIds] = useState<Set<string>>(() => new Set());
  const [pausedAgentIds, setPausedAgentIds] = useState<Set<string>>(() => new Set());
  const [agentProfilesById, setAgentProfilesById] = useState<Record<string, AgentProfile>>({});
  const [draftsByChannel, setDraftsByChannel] = useState<Record<string, AgentDraft[]>>({});
  const [suggestionsByChannel, setSuggestionsByChannel] = useState<Record<string, AgentSuggestion[]>>({});
  const [acceptedSuggestionsByChannel, setAcceptedSuggestionsByChannel] = useState<
    Record<string, AcceptedSuggestionNotice[]>
  >({});
  const seenAcceptedSuggestionIdsRef = useRef<Set<string>>(new Set());
  const [agentStatusesByChannel, setAgentStatusesByChannel] = useState<
    Record<string, Record<string, AgentStatus>>
  >({});
  const [channels, setChannels] = useState<Channel[]>([]);
  const [activeChannelId, setActiveChannelId] = useState<string>("");
  const [messagesByChannel, setMessagesByChannel] = useState<Record<string, Message[]>>({});
  const [hasMoreByChannel, setHasMoreByChannel] = useState<Record<string, boolean>>({});
  const [loadingOlder, setLoadingOlder] = useState(false);
  const [highlightedMsgId, setHighlightedMsgId] = useState<string | null>(null);
  const [reactionsByMsg, setReactionsByMsg] = useState<Record<string, Reaction[]>>({});
  const [unreadByChannel, setUnreadByChannel] = useState<Record<string, number>>({});
  const [typingByChannel, setTypingByChannel] = useState<
    Record<string, Record<string, { ts: number; label?: string }>>
  >({});
  const [typingByThread, setTypingByThread] = useState<
    Record<string, Record<string, { ts: number; label?: string }>>
  >({});
  const [activeJamByChannel, setActiveJamByChannel] = useState<Record<string, Jam | null>>({});

  // Right drawer & global Threads view state
  const [openThreadId, setOpenThreadId] = useState<string | null>(null);
  const [threadReplies, setThreadReplies] = useState<Message[]>([]);
  const [detailsTab, setDetailsTab] = useState<ChannelDetailsTab | null>(null);
  const [pinsByChannel, setPinsByChannel] = useState<Record<string, ChannelPin[]>>({});
  const [membersRefreshTick, setMembersRefreshTick] = useState(0);
  const [autonomyVersion, setAutonomyVersion] = useState(0);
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
  const [showNewDm, setShowNewDm] = useState(false);
  const [showSpawnAgent, setShowSpawnAgent] = useState(false);
  const [inspectingAgentId, setInspectingAgentId] = useState<string | null>(null);
  const [settingsAgentId, setSettingsAgentId] = useState<string | null>(null);
  const [showAddMember, setShowAddMember] = useState(false);
  const [showCustomEmoji, setShowCustomEmoji] = useState(false);
  const [showAdminModal, setShowAdminModal] = useState(false);
  const [showSearch, setShowSearch] = useState(false);
  const [searchInitialQuery, setSearchInitialQuery] = useState("");
  const [quickSwitcherMode, setQuickSwitcherMode] = useState<QuickSwitcherMode | null>(null);
  const [showShortcuts, setShowShortcuts] = useState(false);
  const [showFmtBar, setShowFmtBar] = useState<boolean>(() => loadFmtBarVisible());
  const [sidebarCollapsed, setSidebarCollapsed] = useState(false);
  const [mobileSidebarOpen, setMobileSidebarOpen] = useState(false);
  const [showWsMenu, setShowWsMenu] = useState(false);
  const wsMenuRef = useRef<HTMLDivElement | null>(null);
  const composerInputRef = useRef<HTMLTextAreaElement | null>(null);
  const [slashIndex, setSlashIndex] = useState(0);
  const [slashDismissed, setSlashDismissed] = useState(false);
  const [composerCaret, setComposerCaret] = useState(0);
  const [tokenIndex, setTokenIndex] = useState(0);
  const [tokenDismissed, setTokenDismissed] = useState(false);
  const [slashNotice, setSlashNotice] = useState<{
    kind: "info" | "error" | "help" | "who" | "reminders";
    text: string;
  } | null>(null);
  const [reminders, setReminders] = useState<Reminder[]>([]);
  const [scheduledMessages, setScheduledMessages] = useState<ScheduledMessage[]>([]);
  const [showScheduledPopover, setShowScheduledPopover] = useState(false);
  const [reminderToasts, setReminderToasts] = useState<Reminder[]>([]);
  const [emojiTarget, setEmojiTarget] = useState<
    { kind: "composer" } | { kind: "message"; messageId: string } | null
  >(null);
  const [openMoreMsgId, setOpenMoreMsgId] = useState<string | null>(null);
  const [notifPrefsByChannel, setNotifPrefsByChannel] = useState<Record<string, ChannelNotifLevel>>({});
  const [starredChannelIds, setStarredChannelIds] = useState<Set<string>>(new Set());
  const [dndUntil, setDndUntil] = useState<number>(0);
  const [nowSec, setNowSec] = useState<number>(() => Math.floor(Date.now() / 1000));
  const [showNotifMenu, setShowNotifMenu] = useState(false);
  const [notifsEnabled, setNotifsEnabled] = useState<boolean>(() => {
    if (typeof Notification === "undefined") return false;
    return Notification.permission === "granted" && localStorage.getItem(NOTIFS_KEY) !== "off";
  });
  const [unreadDividerByChannel, setUnreadDividerByChannel] = useState<Record<string, string>>({});
  const [bootError, setBootError] = useState("");
  const [lightboxState, setLightboxState] = useState<{ images: LightboxImage[]; index: number } | null>(null);
  const [forwardingMessage, setForwardingMessage] = useState<Message | null>(null);
  const [copyToast, setCopyToast] = useState<{
    id: number;
    message: string;
    action?: { label: string; onClick: () => void };
  } | null>(null);
  const [collapsedSections, setCollapsedSections] = useState<Record<string, boolean>>({});
  const [showJumpLatest, setShowJumpLatest] = useState(false);
  const [sidebarWidth, setSidebarWidth] = useState<number>(() => loadSidebarWidth());
  const [isResizingSidebar, setIsResizingSidebar] = useState(false);
  const [density, setDensity] = useState<UiDensity>(() => loadUiDensity());
  const [statusPopoverOpen, setStatusPopoverOpen] = useState(false);
  const [statusDraft, setStatusDraft] = useState("");
  const [statusSaving, setStatusSaving] = useState(false);
  const statusPopoverRef = useRef<HTMLDivElement | null>(null);
  const avatarInputRef = useRef<HTMLInputElement | null>(null);
  const [avatarBusy, setAvatarBusy] = useState<"upload" | "remove" | null>(null);
  const [avatarError, setAvatarError] = useState<string | null>(null);
  const [editingTopic, setEditingTopic] = useState(false);
  const [topicDraft, setTopicDraft] = useState("");
  const [topicSaving, setTopicSaving] = useState(false);
  const [onboardingDismissed, setOnboardingDismissed] = useState(false);
  const toggleSidebarSection = useCallback((key: string) => {
    setCollapsedSections((prev) => ({ ...prev, [key]: !prev[key] }));
  }, []);
  const copyToastTimerRef = useRef<number | null>(null);

  useEffect(() => {
    if (!activeWorkspaceId) return;
    try {
      setOnboardingDismissed(localStorage.getItem(`${ONBOARDING_DISMISSED_PREFIX}${activeWorkspaceId}`) === "1");
    } catch {
      setOnboardingDismissed(false);
    }
  }, [activeWorkspaceId]);

  useEffect(() => {
    setEditingTopic(false);
  }, [activeChannelId]);

  useEffect(() => {
    if (!statusPopoverOpen) return;
    const onPointerDown = (e: globalThis.MouseEvent) => {
      if (statusPopoverRef.current && !statusPopoverRef.current.contains(e.target as Node)) {
        setStatusPopoverOpen(false);
      }
    };
    const onKey = (e: globalThis.KeyboardEvent) => {
      if (e.key === "Escape") setStatusPopoverOpen(false);
    };
    window.addEventListener("mousedown", onPointerDown);
    window.addEventListener("keydown", onKey);
    return () => {
      window.removeEventListener("mousedown", onPointerDown);
      window.removeEventListener("keydown", onKey);
    };
  }, [statusPopoverOpen]);

  const startSidebarResize = useCallback((e: ReactMouseEvent<HTMLDivElement>) => {
    e.preventDefault();
    const startX = e.clientX;
    const startWidth = sidebarWidth;
    let latestWidth = startWidth;
    setIsResizingSidebar(true);
    const onMove = (ev: globalThis.MouseEvent) => {
      latestWidth = Math.max(220, Math.min(360, Math.round(startWidth + (ev.clientX - startX))));
      setSidebarWidth(latestWidth);
    };
    const onUp = () => {
      setIsResizingSidebar(false);
      try {
        localStorage.setItem(SIDEBAR_WIDTH_KEY, String(latestWidth));
      } catch {
        // ignore
      }
      window.removeEventListener("mousemove", onMove);
      window.removeEventListener("mouseup", onUp);
    };
    window.addEventListener("mousemove", onMove);
    window.addEventListener("mouseup", onUp);
  }, [sidebarWidth]);

  const updateDensity = useCallback((next: UiDensity) => {
    setDensity(next);
    try {
      localStorage.setItem(DENSITY_KEY, next);
    } catch {
      // ignore
    }
  }, []);

  const dismissOnboarding = useCallback(() => {
    setOnboardingDismissed(true);
    if (!activeWorkspaceId) return;
    try {
      localStorage.setItem(`${ONBOARDING_DISMISSED_PREFIX}${activeWorkspaceId}`, "1");
    } catch {
      // ignore
    }
  }, [activeWorkspaceId]);

  async function saveQuickStatus(raw: string) {
    if (!api || !workspace || statusSaving) return;
    const { statusText, statusEmoji } = parseStatusArgs(raw);
    setStatusSaving(true);
    try {
      const updated = await api.updateMyStatus(statusText, statusEmoji, workspace.id);
      setMe((prev) =>
        prev
          ? { ...prev, status_text: updated.status_text ?? "", status_emoji: updated.status_emoji ?? "" }
          : prev,
      );
      setActors((prev) =>
        prev.map((a) =>
          a.id === updated.id
            ? { ...a, status_text: updated.status_text ?? "", status_emoji: updated.status_emoji ?? "" }
            : a,
        ),
      );
      setStatusPopoverOpen(false);
    } finally {
      setStatusSaving(false);
    }
  }

  function applyMyAvatar(updated: Actor) {
    const avatarUrl = updated.avatar_url ?? "";
    setMe((prev) => (prev && prev.id === updated.id ? { ...prev, avatar_url: avatarUrl } : prev));
    setActors((prev) => prev.map((a) => (a.id === updated.id ? { ...a, avatar_url: avatarUrl } : a)));
  }

  function avatarErrorMessage(err: unknown): string {
    if (err instanceof AwenApiError) {
      if (err.status === 413) return "That image is larger than 2 MB. Try a smaller one.";
      if (err.status === 400) return "That file isn't a supported image. Use PNG, JPEG, WebP or GIF.";
      if (err.status === 503) return "Profile pictures aren't set up on this server yet.";
      if (err.status === 502) return "Couldn't save your picture. Try again in a moment.";
      return err.message || "Couldn't update your picture.";
    }
    return "Couldn't reach the server. Check your connection and try again.";
  }

  async function uploadMyAvatar(file: File) {
    if (!api || !workspace || avatarBusy) return;
    setAvatarError(null);
    if (!/^image\/(png|jpeg|webp|gif)$/.test(file.type)) {
      setAvatarError("Use a PNG, JPEG, WebP or GIF image.");
      return;
    }
    if (file.size > MAX_AVATAR_BYTES) {
      setAvatarError("That image is larger than 2 MB. Try a smaller one.");
      return;
    }
    setAvatarBusy("upload");
    try {
      applyMyAvatar(await api.setMyAvatar(workspace.id, file));
    } catch (err) {
      setAvatarError(avatarErrorMessage(err));
    } finally {
      setAvatarBusy(null);
    }
  }

  async function removeMyAvatarPhoto() {
    if (!api || !workspace || avatarBusy) return;
    setAvatarError(null);
    setAvatarBusy("remove");
    try {
      applyMyAvatar(await api.removeMyAvatar(workspace.id));
    } catch (err) {
      setAvatarError(avatarErrorMessage(err));
    } finally {
      setAvatarBusy(null);
    }
  }

  async function saveInlineTopic() {
    if (!api || !activeChannel || topicSaving) return;
    setTopicSaving(true);
    try {
      const updated = await api.updateChannel(activeChannel.id, { topic: topicDraft.trim() });
      setChannels((prev) => prev.map((c) => (c.id === updated.id ? updated : c)));
      setEditingTopic(false);
    } finally {
      setTopicSaving(false);
    }
  }

  const socketRef = useRef<AwenSocket | null>(null);
  const lastTypingSentRef = useRef<number>(0);
  const lastThreadTypingSentRef = useRef<{ rootId: string; ts: number }>({ rootId: "", ts: 0 });
  const messagesEndRef = useRef<HTMLDivElement | null>(null);
  const messagesScrollRef = useRef<HTMLDivElement | null>(null);
  const loadingOlderRef = useRef(false);
  const pendingScrollRestoreRef = useRef<{
    channelId: string;
    prevScrollHeight: number;
    prevScrollTop: number;
  } | null>(null);
  const pendingJumpRef = useRef<{ channelId: string; messageId: string; seq?: number } | null>(null);
  const pendingThreadJumpRef = useRef<{ threadId: string; messageId: string } | null>(null);
  const jumpToMessageRef = useRef<
    ((target: SearchHitSelection, opts?: { keepThread?: boolean }) => Promise<void>) | null
  >(null);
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

  // Profile pictures load through the same api (they need its auth).
  useEffect(() => {
    setAvatarApi(api);
  }, [api]);

  const workspace = useMemo(
    () => workspaces.find((w) => w.id === activeWorkspaceId) ?? workspaces[0] ?? null,
    [workspaces, activeWorkspaceId],
  );

  const isWorkspaceAdmin = Boolean(
    me &&
      me.kind === "human" &&
      (workspace?.role === "owner" || workspace?.role === "admin" || !workspace?.role),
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
  const customEmojiMap = useMemo(() => {
    const m: Record<string, CustomEmoji> = {};
    for (const ce of customEmoji) m[ce.shortcode.toLowerCase()] = ce;
    return m;
  }, [customEmoji]);
  const mutedSet = useMemo(() => {
    const set = new Set<string>();
    for (const [cid, lvl] of Object.entries(notifPrefsByChannel)) {
      if (lvl === "muted") set.add(cid);
    }
    return set;
  }, [notifPrefsByChannel]);
  const isDndActive = dndUntil > nowSec;
  const bookmarkedIds = useMemo(() => new Set(bookmarks.map((b) => b.message_id)), [bookmarks]);

  const actorsByIdRef = useRef<Record<string, Actor>>({});
  actorsByIdRef.current = actorsById;
  const channelsByIdRef = useRef<Record<string, Channel>>({});
  channelsByIdRef.current = channelsById;
  const notifPrefsByChannelRef = useRef<Record<string, ChannelNotifLevel>>({});
  notifPrefsByChannelRef.current = notifPrefsByChannel;
  const dndUntilRef = useRef<number>(0);
  dndUntilRef.current = dndUntil;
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

  const channelLightboxImages = useMemo<LightboxImage[]>(() => {
    const seen = new Set<string>();
    const out: LightboxImage[] = [];
    const collectFromMessage = (m: Message) => {
      for (const att of m.attachments ?? []) {
        if (!att.mime_type.startsWith("image/") || !att.download_url || seen.has(att.id)) continue;
        seen.add(att.id);
        out.push({
          id: att.id,
          url: att.download_url,
          filename: att.filename,
          byte_size: att.byte_size,
          width: att.width,
          height: att.height,
          uploaderName: actorsById[att.uploader_id]?.display_name,
        });
      }
    };
    for (const m of activeMessages) collectFromMessage(m);
    for (const r of threadReplies) collectFromMessage(r);
    for (const p of activePins) collectFromMessage(p.message);
    return out;
  }, [activeMessages, threadReplies, activePins, actorsById]);

  const openImageLightbox = useCallback(
    (clicked: Attachment, extraList?: Attachment[]) => {
      if (!clicked.download_url) return;
      const toLightbox = (att: Attachment): LightboxImage => ({
        id: att.id,
        url: att.download_url ?? "",
        filename: att.filename,
        byte_size: att.byte_size,
        width: att.width,
        height: att.height,
        uploaderName: actorsById[att.uploader_id]?.display_name,
      });
      const seen = new Set<string>();
      const merged: LightboxImage[] = [];
      const source =
        extraList && extraList.length > 0
          ? extraList.filter((a) => a.mime_type.startsWith("image/") && Boolean(a.download_url)).map(toLightbox)
          : channelLightboxImages;
      for (const img of source) {
        if (!img.url || seen.has(img.id)) continue;
        seen.add(img.id);
        merged.push(img);
      }
      if (!seen.has(clicked.id)) {
        merged.push(toLightbox(clicked));
      }
      const idx = Math.max(0, merged.findIndex((i) => i.id === clicked.id));
      setLightboxState({ images: merged, index: idx });
    },
    [channelLightboxImages, actorsById],
  );

  const dismissUnfurls = useCallback(
    async (msgId: string, channelId: string) => {
      if (!api) return;
      setMessagesByChannel((prev) => ({
        ...prev,
        [channelId]: (prev[channelId] ?? []).map((m) => (m.id === msgId ? { ...m, unfurls: [] } : m)),
      }));
      setThreadReplies((prev) => prev.map((r) => (r.id === msgId ? { ...r, unfurls: [] } : r)));
      setPinsByChannel((prev) => {
        const list = prev[channelId];
        if (!list || !list.some((p) => p.message_id === msgId)) return prev;
        return {
          ...prev,
          [channelId]: list.map((p) =>
            p.message_id === msgId ? { ...p, message: { ...p.message, unfurls: [] } } : p,
          ),
        };
      });
      try {
        await api.dismissUnfurls(msgId);
      } catch {
        // ignore
      }
    },
    [api],
  );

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
    setShowNotifMenu(false);
    setOpenMoreMsgId(null);
    setShowJumpLatest(false);
    setEmojiTarget((cur) => (cur?.kind === "composer" ? null : cur));
    setDrafts((prev) => pruneBlankDrafts(prev));
    const restored = activeChannelId ? getDraftText(draftsRef.current, channelDraftKey(activeChannelId)) : "";
    setComposerCaret(restored.length);
  }, [activeChannelId]);

  // Keep current unix seconds fresh so DND badges automatically clear on expiry
  useEffect(() => {
    const timer = window.setInterval(() => {
      setNowSec(Math.floor(Date.now() / 1000));
    }, 30_000);
    return () => window.clearInterval(timer);
  }, []);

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
    if (!workspace || !activeChannel) return;
    const desired = `/${encodeURIComponent(workspace.slug)}/c/${encodeURIComponent(activeChannel.name)}`;
    if (window.location.pathname !== desired) {
      window.history.replaceState(null, "", `${desired}${window.location.search}`);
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

  async function updateChannelNotifLevel(channelId: string, level: ChannelNotifLevel): Promise<boolean> {
    if (!api) return false;
    const prevLevel = notifPrefsByChannel[channelId] ?? "all";
    setNotifPrefsByChannel((prev) => ({ ...prev, [channelId]: level }));
    try {
      const saved = await api.setChannelNotificationLevel(channelId, level);
      setNotifPrefsByChannel((prev) => ({ ...prev, [channelId]: saved.level }));
      return true;
    } catch (err) {
      setNotifPrefsByChannel((prev) => ({ ...prev, [channelId]: prevLevel }));
      setSlashNotice({
        kind: "error",
        text: err instanceof Error ? err.message : "Failed to update channel notification preference.",
      });
      return false;
    }
  }

  async function updateMyDnd(payload: { dnd_until?: number; minutes?: number }): Promise<number | null> {
    if (!api) return null;
    try {
      const updated = await api.setDnd(payload, workspace?.id);
      const nextUntil = updated.dnd_until ?? 0;
      setNowSec(Math.floor(Date.now() / 1000));
      setDndUntil(nextUntil);
      setMe((prev) => (prev ? { ...prev, dnd_until: nextUntil } : updated));
      setActors((prev) =>
        prev.map((a) => (a.id === updated.id ? { ...a, dnd_until: nextUntil } : a)),
      );
      return nextUntil;
    } catch (err) {
      setSlashNotice({
        kind: "error",
        text: err instanceof Error ? err.message : "Failed to update Do Not Disturb.",
      });
      return null;
    }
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
    setCustomEmoji([]);
    setChannels([]);
    setActiveChannelId("");
    setMessagesByChannel({});
    setHasMoreByChannel({});
    setLoadingOlder(false);
    loadingOlderRef.current = false;
    setHighlightedMsgId(null);
    pendingJumpRef.current = null;
    pendingThreadJumpRef.current = null;
    pendingScrollRestoreRef.current = null;
    setForwardingMessage(null);
    setCopyToast(null);
    setReactionsByMsg({});
    setDraftsByChannel({});
    setSuggestionsByChannel({});
    setAcceptedSuggestionsByChannel({});
    seenAcceptedSuggestionIdsRef.current.clear();
    setAgentStatusesByChannel({});
    setPinsByChannel({});
    setPendingAttachmentsByChannel({});
    setPendingAttachmentsByThread({});
    setJoinedJam(null);
    setOpenThreadId(null);
    setDetailsTab(null);
    setMainView("channel");
    setActivityItems([]);
    setBookmarks([]);
    setStarredChannelIds(new Set());
    setNotifPrefsByChannel({});
    setDndUntil(0);
    setShowNotifMenu(false);
    setMobileSidebarOpen(false);
  }, [session, api]);

  const openMobileMenu = useCallback(() => {
    setShowNotifMenu(false);
    setShowScheduledPopover(false);
    setMobileSidebarOpen(true);
  }, []);

  // Close mobile slide-over sidebar automatically if viewport widens past 860px
  useEffect(() => {
    if (typeof window === "undefined" || typeof window.matchMedia !== "function") return;
    const mq = window.matchMedia("(min-width: 861px)");
    const onChange = (e: MediaQueryListEvent) => {
      if (e.matches) setMobileSidebarOpen(false);
    };
    mq.addEventListener("change", onChange);
    return () => mq.removeEventListener("change", onChange);
  }, []);

  // Global Slack-compatible keyboard shortcuts
  const hotkeyHandlerRef = useRef<(e: globalThis.KeyboardEvent) => void>(() => {});
  useEffect(() => {
    const onKey = (e: globalThis.KeyboardEvent) => hotkeyHandlerRef.current(e);
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);

  // Prune expired typing indicators and live agent statuses every 2s
  useEffect(() => {
    const timer = window.setInterval(() => {
      const cutoff = Date.now() - 5000;
      setTypingByChannel((prev) => {
        let changed = false;
        const next: Record<string, Record<string, { ts: number; label?: string }>> = {};
        for (const [cid, map] of Object.entries(prev)) {
          const kept: Record<string, { ts: number; label?: string }> = {};
          for (const [aid, entry] of Object.entries(map)) {
            if (entry.ts > cutoff) kept[aid] = entry;
            else changed = true;
          }
          if (Object.keys(kept).length > 0) next[cid] = kept;
        }
        return changed ? next : prev;
      });
      setTypingByThread((prev) => {
        let changed = false;
        const next: Record<string, Record<string, { ts: number; label?: string }>> = {};
        for (const [rootId, map] of Object.entries(prev)) {
          const kept: Record<string, { ts: number; label?: string }> = {};
          for (const [aid, entry] of Object.entries(map)) {
            if (entry.ts > cutoff) kept[aid] = entry;
            else changed = true;
          }
          if (Object.keys(kept).length > 0) next[rootId] = kept;
        }
        return changed ? next : prev;
      });
      const nowUnix = Math.floor(Date.now() / 1000);
      setAgentStatusesByChannel((prev) => {
        let changed = false;
        const next: Record<string, Record<string, AgentStatus>> = {};
        for (const [cid, map] of Object.entries(prev)) {
          const kept: Record<string, AgentStatus> = {};
          for (const [key, st] of Object.entries(map)) {
            const exp = st.expires_at && st.expires_at > 0 ? st.expires_at : st.updated_at + 65;
            if (st.state !== "idle" && exp > nowUnix) {
              kept[key] = st;
            } else {
              changed = true;
            }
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
        const [
          actorRes,
          channelRes,
          bookmarkRes,
          presenceRes,
          notifRes,
          emojiRes,
          reminderRes,
          scheduledRes,
          starsRes,
        ] = await Promise.all([
            api!.listActors(wsId),
            api!.listChannels(wsId),
            api!.listBookmarks(wsId).catch(() => ({ bookmarks: [] })),
            api!.getPresence(wsId).catch(() => ({ online_actor_ids: [] as string[], paused_agent_ids: [] as string[] })),
            api!
              .getNotificationPrefs(wsId)
              .catch(() => ({ dnd_until: identity.actor.dnd_until ?? 0, channels: [] })),
            api!.listEmoji(wsId).catch(() => ({ emoji: [] as CustomEmoji[] })),
            api!.listReminders(wsId).catch(() => ({ reminders: [] as Reminder[] })),
            api!.listScheduledMessages(wsId).catch(() => ({ scheduled_messages: [] as ScheduledMessage[] })),
            api!.listStars(wsId).catch(() => ({ channel_ids: [] as string[] })),
          ]);
        if (cancelled) return;
        const actorList = actorRes.actors ?? [];
        setActors(actorList);
        setCustomEmoji(emojiRes.emoji ?? []);
        setOnlineActorIds(new Set(presenceRes.online_actor_ids ?? []));
        setPausedAgentIds(new Set(presenceRes.paused_agent_ids ?? []));
        setAgentProfilesById({});
        setDraftsByChannel({});
        setSuggestionsByChannel({});
        setAcceptedSuggestionsByChannel({});
        seenAcceptedSuggestionIdsRef.current.clear();
        setAgentStatusesByChannel({});

        // Hydrate agent profiles in background for role lines, autonomy pills, and settings
        const activeAgents = actorList.filter((a) => a.kind === "agent" && a.status === "active");
        if (activeAgents.length > 0) {
          void Promise.all(
            activeAgents.map((ag) => api!.getAgentProfile(ag.id).catch(() => null)),
          ).then((profiles) => {
            if (cancelled) return;
            const nextMap: Record<string, AgentProfile> = {};
            const pausedFromProfiles: string[] = [];
            for (const prof of profiles) {
              if (!prof) continue;
              nextMap[prof.actor_id] = prof;
              if (!prof.enabled) pausedFromProfiles.push(prof.actor_id);
            }
            if (Object.keys(nextMap).length > 0) {
              setAgentProfilesById((prev) => ({ ...prev, ...nextMap }));
            }
            if (pausedFromProfiles.length > 0) {
              setPausedAgentIds((prev) => {
                const next = new Set(prev);
                for (const id of pausedFromProfiles) next.add(id);
                return next;
              });
            }
          });
        }
        const chs = channelRes.channels ?? [];
        setChannels(chs);
        setBookmarks(bookmarkRes.bookmarks ?? []);
        setStarredChannelIds(new Set(starsRes.channel_ids ?? []));
        setReminders(reminderRes.reminders ?? []);
        setScheduledMessages(scheduledRes.scheduled_messages ?? []);
        setNowSec(Math.floor(Date.now() / 1000));
        setDndUntil(notifRes.dnd_until ?? identity.actor.dnd_until ?? 0);
        const prefsMap: Record<string, ChannelNotifLevel> = {};
        for (const p of notifRes.channels ?? []) {
          prefsMap[p.channel_id] = p.level;
        }
        setNotifPrefsByChannel(prefsMap);

        // Hydrate server-computed unread counts!
        const unreads: Record<string, number> = {};
        for (const ch of chs) {
          if (ch.unread_count && ch.unread_count > 0) {
            unreads[ch.id] = ch.unread_count;
          }
        }
        setUnreadByChannel(unreads);

        if (chs.length > 0) {
          const { channelName, messageId: urlMsgId, threadId: urlThreadId } = parseUrlPath();
          const byUrl = channelName
            ? chs.find((c) => c.name === channelName) ??
              chs.find((c) => c.name.toLowerCase() === channelName.toLowerCase())
            : undefined;
          if (urlMsgId || urlThreadId) {
            const targetChannelId = byUrl?.id ?? chs[0].id;
            const cleanUrl = new URL(window.location.href);
            cleanUrl.searchParams.delete("msg");
            cleanUrl.searchParams.delete("thread");
            const qs = cleanUrl.searchParams.toString();
            window.history.replaceState(null, "", `${cleanUrl.pathname}${qs ? `?${qs}` : ""}${cleanUrl.hash}`);

            if (urlThreadId) {
              setJoinedJam(null);
              setDetailsTab(null);
              setOpenThreadId(urlThreadId);
              if (urlMsgId && urlMsgId !== urlThreadId) {
                pendingThreadJumpRef.current = { threadId: urlThreadId, messageId: urlMsgId };
              }
              void jumpToMessageRef.current?.(
                { channelId: targetChannelId, messageId: urlThreadId },
                { keepThread: true },
              );
            } else if (urlMsgId) {
              void jumpToMessageRef.current?.({ channelId: targetChannelId, messageId: urlMsgId });
            }
          } else {
            setActiveChannelId((prev) =>
              prev && chs.some((c) => c.id === prev) ? prev : (byUrl?.id ?? chs[0].id),
            );
          }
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
        const draftsPromise = api!
          .listChannelDrafts(activeChannelId)
          .catch(() => ({ drafts: [] as AgentDraft[] }));
        const suggestionsPromise = api!
          .listChannelSuggestions(activeChannelId)
          .catch(() => ({ suggestions: [] as AgentSuggestion[] }));
        const statusesPromise = api!
          .listChannelAgentStatuses(activeChannelId)
          .catch(() => ({ statuses: [] as AgentStatus[] }));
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

        const [jamRes, pinRes, draftsRes, suggestionsRes, statusesRes] = await Promise.all([
          jamPromise,
          pinPromise,
          draftsPromise,
          suggestionsPromise,
          statusesPromise,
        ]);
        if (cancelled) return;

        if (pendingJump && msgs.some((m) => m.id === pendingJump.messageId)) {
          pendingJumpRef.current = pendingJump;
        }
        setMessagesByChannel((prev) => ({ ...prev, [activeChannelId]: msgs }));
        setPinsByChannel((prev) => ({ ...prev, [activeChannelId]: pinRes.pins ?? [] }));
        setDraftsByChannel((prev) => ({
          ...prev,
          [activeChannelId]: (draftsRes.drafts ?? []).filter(
            (d) => d.state === "pending" || d.state === "sending" || d.state === "failed",
          ),
        }));
        setSuggestionsByChannel((prev) => ({
          ...prev,
          [activeChannelId]: (suggestionsRes.suggestions ?? []).filter((s) => s.state === "pending"),
        }));
        setAgentStatusesByChannel((prev) => {
          const map: Record<string, AgentStatus> = {};
          for (const st of statusesRes.statuses ?? []) {
            if (st.state !== "idle") {
              map[agentStatusKey(st)] = st;
            }
          }
          return { ...prev, [activeChannelId]: map };
        });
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

  const recordAcceptedSuggestion = useCallback(
    (sug: AgentSuggestion, fallbackSummary?: string) => {
      const summary = sug.summary || fallbackSummary || "";
      if (!sug.id || !sug.channel_id || !summary) return;
      if (seenAcceptedSuggestionIdsRef.current.has(sug.id)) return;
      if (seenAcceptedSuggestionIdsRef.current.size > 500) {
        seenAcceptedSuggestionIdsRef.current.clear();
      }
      seenAcceptedSuggestionIdsRef.current.add(sug.id);
      const notice: AcceptedSuggestionNotice = {
        id: sug.id,
        channel_id: sug.channel_id,
        thread_root_id: sug.thread_root_id || undefined,
        agent_actor_id: sug.agent_actor_id,
        summary,
        accepted_at: sug.resolved_at || Math.floor(Date.now() / 1000),
      };
      setAcceptedSuggestionsByChannel((prev) => {
        const list = prev[sug.channel_id] ?? [];
        if (list.some((n) => n.id === sug.id)) return prev;
        return { ...prev, [sug.channel_id]: [...list, notice] };
      });
    },
    [],
  );

  const clearAcceptedSuggestionsMatching = useCallback(
    (channelId: string, agentActorId: string, threadRootId?: string) => {
      if (!channelId || !agentActorId) return;
      const targetRoot = threadRootId ?? "";
      setAcceptedSuggestionsByChannel((prev) => {
        const list = prev[channelId];
        if (!list || list.length === 0) return prev;
        const filtered = list.filter(
          (n) => !(n.agent_actor_id === agentActorId && (n.thread_root_id ?? "") === targetRoot),
        );
        if (filtered.length === list.length) return prev;
        return { ...prev, [channelId]: filtered };
      });
    },
    [],
  );

  // Fetch the people again when someone we don't know posts or comes online, for
  // example because the event that added them was missed.
  const actorsRefreshingRef = useRef(false);
  const workspaceId = workspace?.id;
  const refreshUnknownActor = useCallback(
    (actorId?: string) => {
      if (!actorId || actorsByIdRef.current[actorId]) return;
      if (!api || !workspaceId || actorsRefreshingRef.current) return;
      actorsRefreshingRef.current = true;
      void api
        .listActors(workspaceId)
        .then((res) => setActors(res.actors ?? []))
        .catch(() => {})
        .finally(() => {
          actorsRefreshingRef.current = false;
        });
    },
    [api, workspaceId],
  );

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
            setChannels((prev) => {
              if (prev.some((c) => c.id === ch.id)) {
                return prev.map((c) =>
                  c.id === ch.id ? { ...c, name: ch.name, topic: ch.topic, archived_at: 0 } : c,
                );
              }
              socketRef.current?.subscribe([ch.id]);
              return [...prev, { ...ch, archived_at: 0 }];
            });
          }
          break;
        }

        case "workspace.updated": {
          const ws = payload as Workspace;
          setWorkspaces((prev) =>
            prev.map((w) => (w.id === ws.id ? { ...w, name: ws.name } : w)),
          );
          break;
        }

        case "message.created": {
          const msg = payload as Message;
          refreshUnknownActor(msg.author_id);
          if (msg.channel_id && msg.author_id) {
            clearAcceptedSuggestionsMatching(msg.channel_id, msg.author_id, msg.thread_root_id);
            if (msg.thread_root_id) {
              const rootId = msg.thread_root_id;
              setTypingByThread((prev) => {
                const cur = prev[rootId];
                if (!cur || !(msg.author_id in cur)) return prev;
                const nextScope = { ...cur };
                delete nextScope[msg.author_id];
                const next = { ...prev };
                if (Object.keys(nextScope).length === 0) delete next[rootId];
                else next[rootId] = nextScope;
                return next;
              });
            } else {
              const chId = msg.channel_id;
              setTypingByChannel((prev) => {
                const cur = prev[chId];
                if (!cur || !(msg.author_id in cur)) return prev;
                const nextScope = { ...cur };
                delete nextScope[msg.author_id];
                const next = { ...prev };
                if (Object.keys(nextScope).length === 0) delete next[chId];
                else next[chId] = nextScope;
                return next;
              });
            }
          }
          if (msg.client_nonce && msg.client_nonce.startsWith("sched:")) {
            const schedId = msg.client_nonce.slice("sched:".length);
            setScheduledMessages((prev) => prev.filter((sm) => sm.id !== schedId));
          }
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

            // Desktop notification respecting DND and per-channel notification level
            const nowUnix = Math.floor(Date.now() / 1000);
            const chNotifLevel: ChannelNotifLevel = notifPrefsByChannelRef.current[msg.channel_id] ?? "all";
            if (
              msg.author_id !== meRef.current?.id &&
              notifsEnabledRef.current &&
              typeof Notification !== "undefined" &&
              Notification.permission === "granted" &&
              dndUntilRef.current <= nowUnix &&
              chNotifLevel !== "muted"
            ) {
              const ch = channelsByIdRef.current[msg.channel_id];
              const author = actorsByIdRef.current[msg.author_id];
              const myHandle = meRef.current?.handle?.toLowerCase() ?? "";
              const bodyLower = (msg.body ?? "").toLowerCase();
              const isMention =
                (myHandle && bodyLower.includes(`@${myHandle}`)) ||
                bodyLower.includes("@here") ||
                bodyLower.includes("@channel");
              const isOneOnOneDm = ch?.kind === "dm";
              const isDm = isOneOnOneDm || ch?.kind === "group_dm";
              const levelAllows = chNotifLevel === "all" || isMention || isOneOnOneDm;
              const shouldNotify =
                levelAllows &&
                (document.hidden || msg.channel_id !== activeChannelRef.current || isMention);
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

        case "message.unfurls_updated": {
          const upd = payload as { message_id: string; channel_id: string; unfurls?: LinkUnfurl[] };
          if (!upd?.message_id || !upd?.channel_id) break;
          const nextUnfurls = upd.unfurls ?? [];
          setMessagesByChannel((prev) => ({
            ...prev,
            [upd.channel_id]: (prev[upd.channel_id] ?? []).map((m) =>
              m.id === upd.message_id ? { ...m, unfurls: nextUnfurls } : m,
            ),
          }));
          setThreadReplies((prev) =>
            prev.map((r) => (r.id === upd.message_id ? { ...r, unfurls: nextUnfurls } : r)),
          );
          setPinsByChannel((prev) => {
            const list = prev[upd.channel_id];
            if (!list || !list.some((p) => p.message_id === upd.message_id)) return prev;
            return {
              ...prev,
              [upd.channel_id]: list.map((p) =>
                p.message_id === upd.message_id ? { ...p, message: { ...p.message, unfurls: nextUnfurls } } : p,
              ),
            };
          });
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

        case "actor.updated": {
          const actor = payload as Actor;
          if (!actor?.id) break;
          const avatarUrl = actor.avatar_url ?? "";
          setActors((prev) =>
            prev.some((a) => a.id === actor.id)
              ? prev.map((a) => (a.id === actor.id ? { ...a, ...actor, avatar_url: avatarUrl } : a))
              : [...prev, actor],
          );
          setMe((prev) =>
            prev && prev.id === actor.id
              ? { ...prev, display_name: actor.display_name, avatar_url: avatarUrl }
              : prev,
          );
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

        case "actor.dnd_updated": {
          const p = payload as { actor_id?: string; dnd_until?: number };
          if (!p?.actor_id) break;
          const nextUntil = p.dnd_until ?? 0;
          setNowSec(Math.floor(Date.now() / 1000));
          setActors((prev) =>
            prev.map((a) => (a.id === p.actor_id ? { ...a, dnd_until: nextUntil } : a)),
          );
          if (p.actor_id === meRef.current?.id) {
            setDndUntil(nextUntil);
            setMe((prev) =>
              prev && prev.id === p.actor_id ? { ...prev, dnd_until: nextUntil } : prev,
            );
          }
          break;
        }

        case "workspace.emoji_added": {
          const ce = payload as CustomEmoji;
          if (!ce?.shortcode) break;
          setCustomEmoji((prev) => {
            const next = prev.filter((x) => x.shortcode !== ce.shortcode);
            next.push(ce);
            next.sort((a, b) => a.shortcode.localeCompare(b.shortcode));
            return next;
          });
          break;
        }

        case "workspace.emoji_removed": {
          const rem = payload as { id?: string; shortcode?: string };
          if (!rem?.shortcode && !rem?.id) break;
          setCustomEmoji((prev) =>
            prev.filter((x) => (rem.shortcode ? x.shortcode !== rem.shortcode : x.id !== rem.id)),
          );
          break;
        }

        case "agent.profile_updated": {
          const prof = payload as AgentProfile;
          if (!prof?.actor_id) break;
          setAgentProfilesById((prev) => ({ ...prev, [prof.actor_id]: prof }));
          setPausedAgentIds((prev) => {
            const next = new Set(prev);
            if (prof.enabled) next.delete(prof.actor_id);
            else next.add(prof.actor_id);
            return next;
          });
          if (!prof.enabled) {
            purgeAgentStatuses([prof.actor_id]);
          }
          if (!actorsByIdRef.current[prof.actor_id] && api && prof.workspace_id) {
            void api
              .listActors(prof.workspace_id)
              .then((res) => setActors(res.actors ?? []))
              .catch(() => {});
          }
          break;
        }

        case "agent.draft":
        case "agent.draft_updated": {
          const d = payload as AgentDraft;
          if (!d?.id || !d.channel_id) break;
          const visible = d.state === "pending" || d.state === "sending" || d.state === "failed";
          setDraftsByChannel((prev) => {
            const list = prev[d.channel_id] ?? [];
            if (!visible) {
              return { ...prev, [d.channel_id]: list.filter((x) => x.id !== d.id) };
            }
            const next = [...list.filter((x) => x.id !== d.id), d].sort((a, b) =>
              a.created_at !== b.created_at ? a.created_at - b.created_at : a.id.localeCompare(b.id),
            );
            return { ...prev, [d.channel_id]: next };
          });
          if (evt.type === "agent.draft") {
            clearAcceptedSuggestionsMatching(d.channel_id, d.agent_actor_id, d.thread_root_id);
          }
          break;
        }

        case "agent.draft_resolved": {
          const d = payload as AgentDraft;
          if (!d?.id || !d.channel_id) break;
          setDraftsByChannel((prev) => {
            const list = prev[d.channel_id];
            if (!list) return prev;
            return { ...prev, [d.channel_id]: list.filter((x) => x.id !== d.id) };
          });
          break;
        }

        case "agent.suggestion": {
          const sug = payload as AgentSuggestion;
          if (!sug?.id || !sug.channel_id || sug.state !== "pending") break;
          setSuggestionsByChannel((prev) => {
            const list = prev[sug.channel_id] ?? [];
            const next = [...list.filter((x) => x.id !== sug.id), sug].sort((a, b) =>
              a.created_at !== b.created_at ? a.created_at - b.created_at : a.id.localeCompare(b.id),
            );
            return { ...prev, [sug.channel_id]: next };
          });
          break;
        }

        case "agent.suggestion_resolved": {
          const sug = payload as AgentSuggestion;
          if (!sug?.id || !sug.channel_id) break;
          setSuggestionsByChannel((prev) => {
            const list = prev[sug.channel_id];
            if (!list) return prev;
            return { ...prev, [sug.channel_id]: list.filter((x) => x.id !== sug.id) };
          });
          if (sug.state === "accepted" && sug.summary) {
            recordAcceptedSuggestion(sug);
          }
          break;
        }

        case "reminder.triggered": {
          const rem = payload as Reminder;
          if (!rem?.id) break;
          if (meRef.current && rem.actor_id && rem.actor_id !== meRef.current.id) break;
          setReminders((prev) => prev.filter((r) => r.id !== rem.id));
          setReminderToasts((prev) => (prev.some((t) => t.id === rem.id) ? prev : [rem, ...prev]));
          if (
            notifsEnabledRef.current &&
            typeof Notification !== "undefined" &&
            Notification.permission === "granted"
          ) {
            const ch = rem.channel_id ? channelsByIdRef.current[rem.channel_id] : undefined;
            const title = ch ? `⏰ Reminder · #${ch.name}` : "⏰ Reminder";
            const n = new Notification(title, {
              body: rem.text.slice(0, 180),
              tag: `awen-reminder-${rem.id}`,
            });
            n.onclick = () => {
              window.focus();
              if (rem.channel_id) {
                setMainView("channel");
                setActiveChannelId(rem.channel_id);
                setOpenThreadId(null);
              }
              n.close();
            };
          }
          break;
        }
      }
    },
    [api, clearAcceptedSuggestionsMatching, recordAcceptedSuggestion, refreshUnknownActor],
  );

  // A cookie session can end under us: sign-out in another app (Accounts sends
  // back-channel logout), an admin removing the person, or expiry. Any 401 says so;
  // a dropped socket is checked against /api/auth/session (a browser cannot read
  // the status of a refused WebSocket upgrade).
  const lastSessionCheckRef = useRef(0);
  const accountsBase = (authProbe?.accountsConsoleUrl || "").replace(/\/+$/, "");
  const accountsSettingsUrl = authProbe?.accountsSettingsUrl || (accountsBase ? `${accountsBase}/settings` : "");
  const accountsAdminUrl = authProbe?.accountsAdminUrl || (accountsBase ? `${accountsBase}/admin` : "");
  useEffect(() => {
    if (session?.mode !== "cookie") return;
    const onSignedOut = () => {
      setSignedOut(true);
      setSession(null);
    };
    window.addEventListener(SIGNED_OUT_EVENT, onSignedOut);
    return () => window.removeEventListener(SIGNED_OUT_EVENT, onSignedOut);
  }, [session?.mode]);

  useEffect(() => {
    if (session?.mode !== "cookie" || wsStatus !== "disconnected") return;
    const now = Date.now();
    if (now - lastSessionCheckRef.current < 5000) return;
    lastSessionCheckRef.current = now;
    new AwenApi("", "")
      .getAuthSession()
      .then((res) => {
        if (!res.signedIn) {
          setSignedOut(true);
          setSession(null);
        }
      })
      .catch(() => {
        // Offline or server restarting: keep retrying the socket.
      });
  }, [session?.mode, wsStatus]);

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
                setAwayActorIds(new Set(res.away_actor_ids ?? []));
                setPausedAgentIds(new Set(res.paused_agent_ids ?? []));
              })
              .catch(() => {});
          } else if (frame.op === "event") {
            handleEvent(frame.event);
          } else if (frame.op === "ephemeral" && frame.type === "presence.updated") {
            const p = frame.payload as { actor_id?: string; online?: boolean; away?: boolean } | undefined;
            const actorId = p?.actor_id ?? frame.actor_id;
            const online = p?.online ?? frame.online;
            if (actorId && typeof online === "boolean") {
              if (online) refreshUnknownActor(actorId);
              const away = online && (p?.away ?? frame.away ?? false) === true;
              setAwayActorIds((prev) => {
                if (prev.has(actorId) === away) return prev;
                const next = new Set(prev);
                if (away) next.add(actorId);
                else next.delete(actorId);
                return next;
              });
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
          } else if (frame.op === "ephemeral" && frame.type === "agent.status") {
            const p = frame.payload as AgentStatus | undefined;
            const channelId = p?.channel_id ?? frame.channel_id;
            const actorId = p?.actor_id ?? frame.actor_id;
            const state = (p?.state ?? frame.state) as AgentStatusState | undefined;
            if (!channelId || !actorId || !state) return;
            const nowUnix = Math.floor(Date.now() / 1000);
            const st: AgentStatus = {
              actor_id: actorId,
              channel_id: channelId,
              thread_root_id: p?.thread_root_id ?? frame.thread_root_id ?? "",
              state,
              detail: p?.detail ?? frame.detail ?? "",
              updated_at: p?.updated_at ?? frame.ts ?? nowUnix,
              expires_at:
                state === "idle"
                  ? 0
                  : p?.expires_at && p.expires_at > 0
                    ? p.expires_at
                    : (p?.updated_at ?? frame.ts ?? nowUnix) + 60,
            };
            const key = agentStatusKey(st);
            setAgentStatusesByChannel((prev) => {
              const cur = prev[channelId] ?? {};
              if (state === "idle") {
                if (!(key in cur)) return prev;
                const nextCh = { ...cur };
                delete nextCh[key];
                return { ...prev, [channelId]: nextCh };
              }
              return { ...prev, [channelId]: { ...cur, [key]: st } };
            });
          } else if (frame.op === "ephemeral" && frame.type === "typing" && frame.channel_id) {
            if (frame.actor_id === meRef.current?.id) return;
            const cid = frame.channel_id;
            const rootId = frame.thread_root_id?.trim() || "";
            const label = frame.label?.trim() || undefined;
            const entry = { ts: Date.now(), label };
            if (rootId) {
              setTypingByThread((prev) => ({
                ...prev,
                [rootId]: { ...(prev[rootId] ?? {}), [frame.actor_id]: entry },
              }));
            } else {
              setTypingByChannel((prev) => ({
                ...prev,
                [cid]: { ...(prev[cid] ?? {}), [frame.actor_id]: entry },
              }));
            }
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
  }, [session, workspace?.id, handleEvent, refreshUnknownActor, api]);

  // Away status: after AWAY_AFTER_MS without input in this tab, tell the server; any
  // input or the tab coming back brings the person back.
  useEffect(() => {
    if (!session || !workspace) return;
    let lastInput = Date.now();
    const onActivity = () => {
      lastInput = Date.now();
      socketRef.current?.setAway(false);
    };
    const onVisibility = () => {
      if (document.visibilityState === "visible") onActivity();
    };
    const events = ["pointerdown", "pointermove", "keydown", "wheel", "touchstart", "focus"] as const;
    for (const ev of events) window.addEventListener(ev, onActivity, { passive: true });
    document.addEventListener("visibilitychange", onVisibility);
    const timer = window.setInterval(() => {
      if (Date.now() - lastInput >= AWAY_AFTER_MS) socketRef.current?.setAway(true);
    }, 15000);
    return () => {
      for (const ev of events) window.removeEventListener(ev, onActivity);
      document.removeEventListener("visibilitychange", onVisibility);
      window.clearInterval(timer);
    };
  }, [session, workspace?.id]);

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

  const showToast = useCallback(
    (message: string, action?: { label: string; onClick: () => void }) => {
      if (copyToastTimerRef.current !== null) {
        window.clearTimeout(copyToastTimerRef.current);
      }
      setCopyToast({ id: Date.now(), message, action });
      copyToastTimerRef.current = window.setTimeout(() => {
        setCopyToast(null);
        copyToastTimerRef.current = null;
      }, action ? 3800 : 2400);
    },
    [],
  );

  const copyMessageLink = useCallback(
    async (msg: Message, threadRootId?: string) => {
      if (!workspace) return;
      const ch = channelsById[msg.channel_id] ?? activeChannel;
      if (!ch) return;
      const base = `${window.location.origin}/${encodeURIComponent(workspace.slug)}/c/${encodeURIComponent(ch.name)}`;
      const params = new URLSearchParams();
      params.set("msg", msg.id);
      const effectiveThreadId = threadRootId || msg.thread_root_id || "";
      if (effectiveThreadId && effectiveThreadId !== msg.id) {
        params.set("thread", effectiveThreadId);
      }
      const url = `${base}?${params.toString()}`;
      const ok = await copyTextToClipboard(url);
      if (ok) {
        showToast("Link copied");
      }
    },
    [workspace, channelsById, activeChannel, showToast],
  );

  useEffect(() => {
    return () => {
      if (highlightTimerRef.current !== null) {
        window.clearTimeout(highlightTimerRef.current);
      }
      if (copyToastTimerRef.current !== null) {
        window.clearTimeout(copyToastTimerRef.current);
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

  useLayoutEffect(() => {
    const el = composerInputRef.current;
    if (!el) return;
    el.style.height = "auto";
    el.style.height = `${Math.min(Math.max(el.scrollHeight, 38), 180)}px`;
  }, [draft, activeChannelId]);

  const handleMessagesScroll = useCallback(() => {
    const el = messagesScrollRef.current;
    if (!el || !activeChannelId) return;
    const distFromBottom = el.scrollHeight - el.scrollTop - el.clientHeight;
    setShowJumpLatest(distFromBottom > 260);
    if (loadingOlderRef.current) return;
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
  jumpToMessageRef.current = jumpToMessage;

  // Trigger highlight & scroll for a deep-linked thread reply once ThreadPanel is mounted with replies
  useEffect(() => {
    const pending = pendingThreadJumpRef.current;
    if (!pending || !openThreadRoot || openThreadRoot.id !== pending.threadId) return;
    if (threadReplies.some((r) => r.id === pending.messageId)) {
      pendingThreadJumpRef.current = null;
      triggerMessageHighlight(pending.messageId);
    }
  }, [openThreadRoot, threadReplies, triggerMessageHighlight]);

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
    | { kind: "actor"; id: string; insert: string; label: string; sub: string; isAgent: boolean; avatarUrl?: string }
    | { kind: "channel"; id: string; insert: string; label: string; sub: string; isPrivate: boolean }
    | { kind: "emoji"; id: string; insert: string; label: string; sub: string; unicode?: string; imageUrl?: string };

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
        .map((a) => {
          const roleLine =
            a.kind === "agent" ? getAgentRoleSummary(agentProfilesById[a.id], 54) : "";
          return {
            kind: "actor",
            id: a.id,
            insert: `@${a.handle}`,
            label: a.display_name,
            sub: roleLine ? `@${a.handle} · ${roleLine}` : `@${a.handle}`,
            isAgent: a.kind === "agent",
            avatarUrl: a.avatar_url,
          };
        });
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
    if (tokenMatch.trigger === ":") {
      const customMatches = customEmoji
        .filter((ce) => ce.shortcode.toLowerCase().includes(q))
        .sort((a, b) => {
          const ap = a.shortcode.toLowerCase().startsWith(q) ? 0 : 1;
          const bp = b.shortcode.toLowerCase().startsWith(q) ? 0 : 1;
          if (ap !== bp) return ap - bp;
          return a.shortcode.localeCompare(b.shortcode);
        })
        .map<TokenSuggestion>((ce) => ({
          kind: "emoji",
          id: `custom:${ce.id}`,
          insert: `:${ce.shortcode}:`,
          label: `:${ce.shortcode}:`,
          sub: "Custom workspace emoji",
          imageUrl: ce.image_url,
        }));

      const stdMatches = STANDARD_EMOJI_SHORTCODES.filter(
        (item) =>
          item.shortcode.includes(q) ||
          (item.keywords ? item.keywords.toLowerCase().includes(q) : false),
      )
        .sort((a, b) => {
          const ap = a.shortcode.startsWith(q) ? 0 : 1;
          const bp = b.shortcode.startsWith(q) ? 0 : 1;
          if (ap !== bp) return ap - bp;
          return a.shortcode.localeCompare(b.shortcode);
        })
        .map<TokenSuggestion>((item) => ({
          kind: "emoji",
          id: `std:${item.shortcode}`,
          insert: item.emoji,
          label: `:${item.shortcode}:`,
          sub: item.keywords ?? "Emoji",
          unicode: item.emoji,
        }));

      return [...customMatches, ...stdMatches].slice(0, 10);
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
  }, [tokenMatch, actors, agentProfilesById, channels, customEmoji]);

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

      case "sync":
      case "jam": {
        clearDraftForKey(sourceDraftKey);
        setSlashNotice(null);
        const title = args || `${activeChannel.name} Sync`;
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
          setSlashNotice({ kind: "info", text: "You are not currently in a Sync." });
          return true;
        }
        setJoinedJam(null);
        setSlashNotice({ kind: "info", text: "Left the active Sync." });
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
        const ok = await updateChannelNotifLevel(activeChannel.id, "muted");
        if (ok) {
          clearDraftForKey(sourceDraftKey);
          setSlashNotice({ kind: "info", text: `Muted #${activeChannel.name}.` });
        }
        return true;
      }

      case "unmute": {
        const ok = await updateChannelNotifLevel(activeChannel.id, "all");
        if (ok) {
          clearDraftForKey(sourceDraftKey);
          setSlashNotice({ kind: "info", text: `Unmuted #${activeChannel.name}.` });
        }
        return true;
      }

      case "dnd": {
        const trimmed = args.trim();
        if (!trimmed) {
          clearDraftForKey(sourceDraftKey);
          const nowUnix = Math.floor(Date.now() / 1000);
          setSlashNotice({
            kind: "info",
            text:
              dndUntil > nowUnix
                ? `Do Not Disturb is active until ${formatDndUntil(dndUntil)}. Run /dnd off to resume notifications.`
                : "Do Not Disturb is off. Usage: /dnd [30m|1h|2h|off]",
          });
          return true;
        }
        const parsed = parseDndDurationMinutes(trimmed);
        if (parsed === null) {
          setSlashNotice({ kind: "error", text: "Usage: /dnd [30m|1h|2h|off]" });
          return true;
        }
        const nextUntil = await updateMyDnd(
          parsed === "off" ? { dnd_until: 0 } : { minutes: parsed },
        );
        if (nextUntil !== null) {
          clearDraftForKey(sourceDraftKey);
          setSlashNotice({
            kind: "info",
            text:
              nextUntil > 0
                ? `Do Not Disturb enabled until ${formatDndUntil(nextUntil)}.`
                : "Do Not Disturb turned off.",
          });
        }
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

      case "remind":
      case "reminder": {
        const parsedRemind = parseRemindArgs(args);
        if (parsedRemind.kind === "error") {
          setSlashNotice({ kind: "error", text: parsedRemind.message });
          return true;
        }
        if (parsedRemind.kind === "list") {
          const res = await api.listReminders(workspace.id);
          setReminders(res.reminders ?? []);
          clearDraftForKey(sourceDraftKey);
          setSlashNotice({ kind: "reminders", text: "Pending reminders" });
          return true;
        }
        const created = await api.createReminder(
          {
            channel_id: activeChannel.id,
            text: parsedRemind.text,
            remind_at: parsedRemind.remindAt,
          },
          workspace.id,
        );
        setReminders((prev) =>
          [...prev.filter((r) => r.id !== created.id), created].sort((a, b) => a.remind_at - b.remind_at),
        );
        clearDraftForKey(sourceDraftKey);
        setSlashNotice({
          kind: "info",
          text: `⏰ Reminder set for ${formatScheduleTime(created.remind_at)}: "${created.text}"`,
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
        if (!args.trim()) {
          clearDraftForKey(sourceDraftKey);
          setSlashNotice(null);
          setShowNewDm(true);
          return true;
        }
        const activeActors = actors.filter((a) => a.status === "active");
        const targetIds: string[] = [];
        const seenIds = new Set<string>();
        let rest = args.trim();
        let expectAnother = true;

        while (rest && expectAnother) {
          const tokMatch = /^([^,\s]+)(?:,\s*|\s+)?([\s\S]*)$/.exec(rest);
          if (!tokMatch) break;
          const rawToken = tokMatch[1];
          const remaining = (tokMatch[2] ?? "").trim();
          const cleaned = rawToken.replace(/^@/, "").trim();

          if (!cleaned) {
            setSlashNotice({ kind: "error", text: "Usage: /dm @handle [@handle2 ...] [message]" });
            return true;
          }
          const lower = cleaned.toLowerCase();
          const matchedActor =
            activeActors.find((a) => a.handle.toLowerCase() === lower) ??
            activeActors.find((a) => a.display_name.toLowerCase() === lower) ??
            activeActors.find((a) => a.handle.toLowerCase().startsWith(lower));

          if (!matchedActor) {
            setSlashNotice({ kind: "error", text: `No user or agent found matching @${cleaned}.` });
            return true;
          }
          if (matchedActor.id !== me?.id && !seenIds.has(matchedActor.id)) {
            seenIds.add(matchedActor.id);
            targetIds.push(matchedActor.id);
          } else if (matchedActor.id === me?.id) {
            seenIds.add(matchedActor.id);
          }

          rest = remaining;
          expectAnother = rest.startsWith("@");
        }

        if (targetIds.length === 0) {
          setSlashNotice({ kind: "error", text: "Pick another workspace member or AI agent to DM." });
          return true;
        }

        const dmBody = rest;
        const dm = await api.createOrGetDm(workspace.id, targetIds);
        clearDraftForKey(sourceDraftKey);
        setChannels((prev) => (prev.some((c) => c.id === dm.id) ? prev : [...prev, dm]));
        setMainView("channel");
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
    setMobileSidebarOpen(false);
    if (!api || !workspace || targetActor.id === me?.id) return;
    const dm = await api.createOrGetDm(workspace.id, [targetActor.id]);
    setChannels((prev) => (prev.some((c) => c.id === dm.id) ? prev : [...prev, dm]));
    setMainView("channel");
    setActiveChannelId(dm.id);
    setOpenThreadId(null);
  }

  function toggleFmtBar() {
    setShowFmtBar((prev) => {
      const next = !prev;
      saveFmtBarVisible(next);
      return next;
    });
  }

  function quoteReplyToComposer(msg: Message) {
    if (!activeChannelId) return;
    const fallback = msg.attachments?.[0]?.filename ? `[${msg.attachments[0].filename}]` : "";
    const nextDraft = prependQuoteReply(draft, msg.body, fallback);
    setDraft(nextDraft);
    setComposerCaret(nextDraft.length);
    setSlashDismissed(false);
    setTokenDismissed(false);
    window.requestAnimationFrame(() => {
      const el = composerInputRef.current;
      if (!el) return;
      el.focus();
      el.setSelectionRange(nextDraft.length, nextDraft.length);
    });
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
    const res = await api.startOrJoinJam(activeChannel.id, `${activeChannel.name} Sync`);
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

    // Esc -> Layered close (lightbox -> popovers -> modals -> thread -> mark active channel read)
    if (e.key === "Escape" && !mod && !e.altKey && !e.shiftKey) {
      if (lightboxState) {
        setLightboxState(null);
        return;
      }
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
      if (showNewDm) {
        setShowNewDm(false);
        return;
      }
      if (settingsAgentId) {
        setSettingsAgentId(null);
        return;
      }
      if (inspectingAgentId) {
        setInspectingAgentId(null);
        return;
      }
      if (showSpawnAgent) {
        setShowSpawnAgent(false);
        return;
      }
      if (showAdminModal) {
        setShowAdminModal(false);
        return;
      }
      if (showAddMember) {
        setShowAddMember(false);
        return;
      }
      if (forwardingMessage) {
        setForwardingMessage(null);
        return;
      }
      if (showWsMenu) {
        setShowWsMenu(false);
        return;
      }
      if (openMoreMsgId) {
        setOpenMoreMsgId(null);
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
      if (mobileSidebarOpen) {
        setMobileSidebarOpen(false);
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

  if (signedOut) {
    return <SignedOutScreen />;
  }

  if (probing) {
    return (
      <div className="auth-page">
        <div className="awen-loading-splash">
          <AwenLogo size={56} animated />
          <div className="awen-loading-label">Loading Awen…</div>
        </div>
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

  const starredChannels = channels.filter((c) => starredChannelIds.has(c.id));
  const roomChannels = channels.filter(
    (c) => (c.kind === "public" || c.kind === "private") && !starredChannelIds.has(c.id),
  );
  const allDmChannels = channels.filter((c) => c.kind === "dm" || c.kind === "group_dm");
  const dmChannels = allDmChannels.filter((c) => !starredChannelIds.has(c.id));
  const humans = actors.filter((a) => a.kind === "human");
  const agents = actors.filter((a) => a.kind === "agent");
  const typingNames = Object.entries(typingByChannel[activeChannelId] ?? {}).map(
    ([aid, entry]) => entry.label || actorsById[aid]?.display_name || UNKNOWN_ACTOR_NAME,
  );
  const activeThreadTypingNames = openThreadRoot
    ? Object.entries(typingByThread[openThreadRoot.id] ?? {}).map(
        ([aid, entry]) => entry.label || actorsById[aid]?.display_name || UNKNOWN_ACTOR_NAME,
      )
    : [];
  const activeChannelAllDrafts = draftsByChannel[activeChannelId] ?? [];
  const activeTimelineDrafts = activeChannelAllDrafts.filter(
    (d) => !d.thread_root_id || d.thread_root_id !== openThreadRoot?.id,
  );
  const activeThreadDrafts = openThreadRoot
    ? activeChannelAllDrafts.filter((d) => d.thread_root_id === openThreadRoot.id)
    : [];
  const activeChannelAllSuggestions = (suggestionsByChannel[activeChannelId] ?? []).filter(
    (s) => s.state === "pending",
  );
  const activeTimelineSuggestions = activeChannelAllSuggestions.filter(
    (s) => !s.thread_root_id || s.thread_root_id !== openThreadRoot?.id,
  );
  const activeThreadSuggestions = openThreadRoot
    ? activeChannelAllSuggestions.filter((s) => s.thread_root_id === openThreadRoot.id)
    : [];
  const activeChannelAcceptedSuggestions = acceptedSuggestionsByChannel[activeChannelId] ?? [];
  const activeTimelineAcceptedSuggestions = activeChannelAcceptedSuggestions.filter(
    (n) => !n.thread_root_id || n.thread_root_id !== openThreadRoot?.id,
  );
  const activeThreadAcceptedSuggestions = openThreadRoot
    ? activeChannelAcceptedSuggestions.filter((n) => n.thread_root_id === openThreadRoot.id)
    : [];
  const isAgentStatusVisible = (st: AgentStatus) => {
    if (st.state === "idle") return false;
    if (actorsById[st.actor_id]?.status === "revoked") return false;
    const prof = agentProfilesById[st.actor_id];
    const isPaused = prof ? !prof.enabled : pausedAgentIds.has(st.actor_id);
    return !isPaused;
  };
  const activeChannelStatusesAll = Object.values(agentStatusesByChannel[activeChannelId] ?? {}).filter(
    isAgentStatusVisible,
  );
  const activeChannelAgentStatuses = activeChannelStatusesAll.filter((st) => !st.thread_root_id);
  const activeThreadAgentStatuses = openThreadRoot
    ? activeChannelStatusesAll.filter((st) => st.thread_root_id === openThreadRoot.id)
    : [];
  const liveStatusByAgentId: Record<string, AgentStatus> = {};
  for (const chMap of Object.values(agentStatusesByChannel)) {
    for (const st of Object.values(chMap)) {
      if (isAgentStatusVisible(st)) {
        const existing = liveStatusByAgentId[st.actor_id];
        if (!existing || st.updated_at >= existing.updated_at) {
          liveStatusByAgentId[st.actor_id] = st;
        }
      }
    }
  }

  function purgeAgentStatuses(actorIds: Iterable<string>) {
    const idSet = new Set(actorIds);
    if (idSet.size === 0) return;
    setAgentStatusesByChannel((prev) => {
      let changed = false;
      const next: Record<string, Record<string, AgentStatus>> = {};
      for (const [cid, map] of Object.entries(prev)) {
        const kept: Record<string, AgentStatus> = {};
        for (const [key, st] of Object.entries(map)) {
          if (idSet.has(st.actor_id)) {
            changed = true;
          } else {
            kept[key] = st;
          }
        }
        next[cid] = kept;
      }
      return changed ? next : prev;
    });
  }

  function handleAgentProfileUpdated(profile: AgentProfile) {
    setAgentProfilesById((prev) => ({ ...prev, [profile.actor_id]: profile }));
    setPausedAgentIds((prev) => {
      const next = new Set(prev);
      if (profile.enabled) next.delete(profile.actor_id);
      else next.add(profile.actor_id);
      return next;
    });
    if (!profile.enabled) {
      purgeAgentStatuses([profile.actor_id]);
    }
  }

  function handleActorsRevoked(revokedIds: string[]) {
    const set = new Set(revokedIds);
    setActors((prev) => prev.map((a) => (set.has(a.id) ? { ...a, status: "revoked" } : a)));
    setPausedAgentIds((prev) => {
      let changed = false;
      const next = new Set(prev);
      for (const id of revokedIds) {
        if (next.delete(id)) changed = true;
      }
      return changed ? next : prev;
    });
    purgeAgentStatuses(revokedIds);
  }

  async function handleSendAgentDraft(draftId: string, editedBody?: string) {
    if (!api) return;
    const res = await api.sendDraft(draftId, editedBody);
    const chId = res.draft.channel_id;
    const staysVisible =
      res.draft.state === "pending" || res.draft.state === "sending" || res.draft.state === "failed";
    setDraftsByChannel((prev) => {
      const list = prev[chId] ?? [];
      if (staysVisible) {
        const next = [...list.filter((d) => d.id !== res.draft.id), res.draft].sort((a, b) =>
          a.created_at !== b.created_at ? a.created_at - b.created_at : a.id.localeCompare(b.id),
        );
        return { ...prev, [chId]: next };
      }
      return { ...prev, [chId]: list.filter((d) => d.id !== res.draft.id) };
    });
    const msg = res.message;
    if (msg) {
      if (msg.thread_root_id) {
        if (openThreadId === msg.thread_root_id) {
          setThreadReplies((prev) => (prev.some((r) => r.id === msg.id) ? prev : [...prev, msg]));
        }
      } else {
        setMessagesByChannel((prev) => {
          const list = prev[msg.channel_id] ?? [];
          if (list.some((m) => m.id === msg.id)) return prev;
          return { ...prev, [msg.channel_id]: [...list, msg] };
        });
      }
    }
  }

  async function handleDiscardAgentDraft(draftId: string) {
    if (!api) return;
    const discarded = await api.discardDraft(draftId);
    setDraftsByChannel((prev) => ({
      ...prev,
      [discarded.channel_id]: (prev[discarded.channel_id] ?? []).filter((d) => d.id !== discarded.id),
    }));
  }

  async function handleAcceptSuggestion(suggestion: AgentSuggestion) {
    if (!api) return;
    const res = await api.acceptSuggestion(suggestion.id);
    const resolved = res.suggestion ?? suggestion;
    setSuggestionsByChannel((prev) => ({
      ...prev,
      [resolved.channel_id]: (prev[resolved.channel_id] ?? []).filter((s) => s.id !== resolved.id),
    }));
    recordAcceptedSuggestion(resolved, suggestion.summary);
  }

  async function handleDismissSuggestion(suggestion: AgentSuggestion) {
    if (!api) return;
    const dismissed = await api.dismissSuggestion(suggestion.id);
    const chId = dismissed.channel_id || suggestion.channel_id;
    setSuggestionsByChannel((prev) => ({
      ...prev,
      [chId]: (prev[chId] ?? []).filter((s) => s.id !== suggestion.id),
    }));
  }

  function handleStaleSuggestion(suggestionId: string, channelId: string) {
    setSuggestionsByChannel((prev) => ({
      ...prev,
      [channelId]: (prev[channelId] ?? []).filter((s) => s.id !== suggestionId),
    }));
  }

  function handleDismissAcceptedSuggestion(suggestionId: string, channelId: string) {
    setAcceptedSuggestionsByChannel((prev) => ({
      ...prev,
      [channelId]: (prev[channelId] ?? []).filter((n) => n.id !== suggestionId),
    }));
  }

  function canManageAgent(agent: Actor | undefined): boolean {
    if (!agent || agent.kind !== "agent" || agent.status !== "active" || !me) return false;
    return isWorkspaceAdmin || agent.owner_actor_id === me.id;
  }

  const inspectingAgent = inspectingAgentId ? actorsById[inspectingAgentId] : undefined;
  const settingsAgent = settingsAgentId ? actorsById[settingsAgentId] : undefined;
  const hasDrawer = Boolean(joinedJam || openThreadRoot || (detailsTab && activeChannel && mainView === "channel"));

  async function toggleStarChannel(channelId: string) {
    if (!api) return;
    const wasStarred = starredChannelIds.has(channelId);
    setStarredChannelIds((prev) => {
      const next = new Set(prev);
      if (wasStarred) next.delete(channelId);
      else next.add(channelId);
      return next;
    });
    try {
      if (wasStarred) {
        await api.unstarChannel(channelId);
      } else {
        await api.starChannel(channelId);
      }
    } catch {
      setStarredChannelIds((prev) => {
        const next = new Set(prev);
        if (wasStarred) next.add(channelId);
        else next.delete(channelId);
        return next;
      });
    }
  }

  function renderSidebarChannel(ch: Channel) {
    const unread = unreadByChannel[ch.id] ?? 0;
    const liveJam = activeJamByChannel[ch.id];
    const isMuted = mutedSet.has(ch.id);
    const isActive = mainView === "channel" && ch.id === activeChannelId;
    const hasDraft = !isActive && draftChannelIds.has(ch.id);
    const isDm = ch.kind === "dm" || ch.kind === "group_dm";

    if (isDm) {
      const isGroupDm = ch.kind === "group_dm";
      const participantCount = getDmParticipantCount(ch);
      const peerIds = getDmPeerIds(ch, me?.id);
      const singlePeer = !isGroupDm && peerIds.length === 1 ? actorsById[peerIds[0]] : undefined;
      const dmDotClass = singlePeer
        ? onlineActorIds.has(singlePeer.id)
          ? presenceOf(singlePeer.id, onlineActorIds, awayActorIds)
          : singlePeer.kind === "agent"
            ? "agent"
            : "offline"
        : peerIds.some((id) => presenceOf(id, onlineActorIds, awayActorIds) === "online")
          ? "online"
          : peerIds.some((id) => onlineActorIds.has(id))
            ? "away"
            : "offline";
      const dmDotTitle = dmDotClass === "agent" ? "AI Agent" : PRESENCE_LABEL[dmDotClass];
      const isTyping = Object.keys(typingByChannel[ch.id] ?? {}).some((id) => id !== me?.id);
      return (
        <button
          key={ch.id}
          type="button"
          className={`nav-item ${isActive ? "active" : ""} ${isMuted ? "muted" : ""}`}
          onClick={() => {
            setMainView("channel");
            setActiveChannelId(ch.id);
            setOpenThreadId(null);
            setMobileSidebarOpen(false);
          }}
        >
          <span className="dm-icon-wrap" title={isTyping ? "Typing…" : isGroupDm ? `Group DM · ${dmDotTitle}` : dmDotTitle}>
            {isTyping ? (
              <span className="typing-dots sidebar-typing" aria-label="Typing">
                <span />
                <span />
                <span />
              </span>
            ) : isGroupDm ? (
              <Users size={14} />
            ) : (
              <ActorAvatar
                name={singlePeer?.display_name ?? ch.name}
                isAgent={singlePeer?.kind === "agent"}
                avatarUrl={singlePeer?.avatar_url}
                size="xs"
              />
            )}
            {!isTyping && <span className={`presence-dot sm ${dmDotClass}`} />}
          </span>
          <span className="nav-label">{ch.name}</span>
          {participantCount > 2 && (
            <span className="dm-count-badge" title={`${participantCount} participants`}>
              {participantCount}
            </span>
          )}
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
    }

    return (
      <button
        key={ch.id}
        type="button"
        className={`nav-item ${isActive ? "active" : ""} ${isMuted ? "muted" : ""}`}
        onClick={() => {
          setMainView("channel");
          setActiveChannelId(ch.id);
          setOpenThreadId(null);
          setMobileSidebarOpen(false);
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
  }

  return (
    <div
      className={`app-shell ${hasDrawer ? "with-drawer" : ""} ${sidebarCollapsed ? "sidebar-collapsed" : ""} ${isResizingSidebar ? "resizing-sidebar" : ""}`}
      data-density={density}
      style={{ "--sidebar-width": `${sidebarWidth}px` } as CSSProperties}
    >
      {mobileSidebarOpen && (
        <div
          className="mobile-sidebar-backdrop"
          aria-hidden="true"
          onClick={() => setMobileSidebarOpen(false)}
        />
      )}
      {/* Left Sidebar */}
      {(!sidebarCollapsed || mobileSidebarOpen) && (
      <aside className={`sidebar ${mobileSidebarOpen ? "mobile-open" : ""}`}>
        <div
          className="sidebar-resize-handle"
          role="separator"
          aria-orientation="vertical"
          aria-label="Resize sidebar"
          title="Drag to resize sidebar (double-click to reset)"
          onMouseDown={startSidebarResize}
          onDoubleClick={() => {
            setSidebarWidth(268);
            try {
              localStorage.setItem(SIDEBAR_WIDTH_KEY, "268");
            } catch {
              // ignore
            }
          }}
        />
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
          <button
            type="button"
            className="icon-btn mobile-sidebar-close"
            title="Close navigation"
            aria-label="Close navigation"
            onClick={() => setMobileSidebarOpen(false)}
          >
            <X size={16} />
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
                      setMobileSidebarOpen(false);
                      if (w.id !== workspace?.id) {
                        setActiveWorkspaceId(w.id);
                        setActiveChannelId("");
                        setOpenThreadId(null);
                        setDetailsTab(null);
                        setJoinedJam(null);
                        setMainView("channel");
                        setActivityItems([]);
                        setBookmarks([]);
                        setStarredChannelIds(new Set());
                        setCustomEmoji([]);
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
              <button
                type="button"
                role="menuitem"
                className="ws-menu-link ws-menu-action"
                onClick={() => {
                  setShowWsMenu(false);
                  setShowAdminModal(true);
                }}
              >
                <span style={{ display: "inline-flex", alignItems: "center", gap: 7 }}>
                  <Shield size={13} />
                  <span>Workspace &amp; Agent Admin</span>
                </span>
              </button>
              <button
                type="button"
                role="menuitem"
                className="ws-menu-link ws-menu-action"
                onClick={() => {
                  setShowWsMenu(false);
                  setMobileSidebarOpen(false);
                  setShowCustomEmoji(true);
                }}
              >
                <span style={{ display: "inline-flex", alignItems: "center", gap: 7 }}>
                  <SmilePlus size={13} />
                  <span>Custom Emoji</span>
                </span>
                {customEmoji.length > 0 && (
                  <span className="ws-menu-count">{customEmoji.length}</span>
                )}
              </button>
              <div className="ws-menu-divider" />
              <div className="ws-density-row">
                <span className="ws-density-label">Density</span>
                <div className="ws-density-seg" role="group" aria-label="Message density">
                  {(
                    [
                      ["compact", "Compact"],
                      ["comfortable", "Default"],
                      ["spacious", "Spacious"],
                    ] as const
                  ).map(([val, label]) => (
                    <button
                      key={val}
                      type="button"
                      className={`ws-density-opt ${density === val ? "active" : ""}`}
                      onClick={() => updateDensity(val)}
                    >
                      {label}
                    </button>
                  ))}
                </div>
              </div>
              <div className="ws-menu-divider" />
              <div className="ws-menu-status">
                <span className={`status-dot ${wsStatus}`} />
                <span>{wsStatus === "connected" ? "Connected · Live" : `Realtime: ${wsStatus}`}</span>
              </div>
              {accountsSettingsUrl && (
                <a
                  href={accountsSettingsUrl}
                  target="_blank"
                  rel="noreferrer"
                  className="ws-menu-link"
                  onClick={() => setShowWsMenu(false)}
                >
                  <span>Account</span>
                  <ExternalLink size={12} />
                </a>
              )}
              {authProbe?.visiofficeOrgs && accountsAdminUrl && (
                <a
                  href={accountsAdminUrl}
                  target="_blank"
                  rel="noreferrer"
                  className="ws-menu-link"
                  onClick={() => setShowWsMenu(false)}
                >
                  <span>Organisation &amp; people</span>
                  <ExternalLink size={12} />
                </a>
              )}
            </div>
          )}
        </div>

        <button
          type="button"
          className="sidebar-search-btn"
          onClick={() => {
            setMobileSidebarOpen(false);
            setQuickSwitcherMode("all");
          }}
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
              setMobileSidebarOpen(false);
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
              setMobileSidebarOpen(false);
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
              setMobileSidebarOpen(false);
            }}
            title="Saved messages for later"
          >
            <Bookmark size={14} />
            <span className="nav-label">Later</span>
            {bookmarks.length > 0 && <span className="nav-count-pill">{bookmarks.length}</span>}
          </button>

          {starredChannels.length > 0 && (
            <>
              <div className="section-header" style={{ marginTop: 8 }}>
                <span className="section-header-label">
                  <Star size={11} className="starred-section-icon" fill="currentColor" />
                  <span>Starred</span>
                </span>
              </div>
              {starredChannels.map((ch) => renderSidebarChannel(ch))}
            </>
          )}

          <div className="section-header" style={{ marginTop: starredChannels.length > 0 ? 10 : 8 }}>
            <button
              type="button"
              className="section-toggle-btn"
              aria-expanded={!collapsedSections.channels}
              onClick={() => toggleSidebarSection("channels")}
            >
              {collapsedSections.channels ? <ChevronRight size={12} /> : <ChevronDown size={12} />}
              <span>Channels</span>
            </button>
            <button
              type="button"
              className="icon-btn"
              title="New Channel"
              onClick={() => {
                setMobileSidebarOpen(false);
                setShowNewChannel(true);
              }}
            >
              <Plus size={14} />
            </button>
          </div>
          {!collapsedSections.channels && roomChannels.map((ch) => renderSidebarChannel(ch))}

          <div className="section-header" style={{ marginTop: 10 }}>
            <button
              type="button"
              className="section-toggle-btn"
              aria-expanded={!collapsedSections.dms}
              onClick={() => toggleSidebarSection("dms")}
            >
              {collapsedSections.dms ? <ChevronRight size={12} /> : <ChevronDown size={12} />}
              <span>Direct Messages</span>
            </button>
            <button
              type="button"
              className="icon-btn"
              title="New Direct Message or Group DM"
              onClick={() => {
                setMobileSidebarOpen(false);
                setShowNewDm(true);
              }}
            >
              <Plus size={14} />
            </button>
          </div>
          {!collapsedSections.dms && dmChannels.map((ch) => renderSidebarChannel(ch))}

          <div className="section-header" style={{ marginTop: 10 }}>
            <button
              type="button"
              className="section-toggle-btn"
              aria-expanded={!collapsedSections.agents}
              onClick={() => toggleSidebarSection("agents")}
            >
              {collapsedSections.agents ? <ChevronRight size={12} /> : <ChevronDown size={12} />}
              <span>AI Agents{agents.length > 0 ? ` (${agents.length})` : ""}</span>
            </button>
            {me?.kind === "human" && (
              <button
                type="button"
                className="icon-btn"
                title="Spawn AI Agent"
                onClick={() => {
                  setMobileSidebarOpen(false);
                  setShowSpawnAgent(true);
                }}
              >
                <Plus size={14} />
              </button>
            )}
          </div>
          {!collapsedSections.agents && agents.map((a) => {
              const isOnline = onlineActorIds.has(a.id);
              const profile = agentProfilesById[a.id];
              const isRevoked = a.status === "revoked";
              const isPaused =
                !isRevoked && (profile ? !profile.enabled : pausedAgentIds.has(a.id));
              const liveSt = !isPaused && !isRevoked ? liveStatusByAgentId[a.id] : undefined;
              const roleLine = getAgentRoleSummary(profile, 44);
              const statusLine = liveSt
                ? `${formatAgentStatusVerb(liveSt.state)}…`
                : isPaused
                  ? roleLine
                  : formatActorStatus(a) || roleLine;
              const manageable = canManageAgent(a);
              return (
                <div
                  key={a.id}
                  className={`actor-row sidebar-agent-row ${isRevoked ? "revoked" : ""}`}
                >
                  <button
                    type="button"
                    className="actor-btn sidebar-agent-main"
                    title={
                      statusLine
                        ? `${a.display_name} (@${a.handle}) · ${statusLine} — click to view profile`
                        : `${a.display_name} (@${a.handle}) — click to view profile`
                    }
                    onClick={() => {
                      setMobileSidebarOpen(false);
                      setInspectingAgentId(a.id);
                    }}
                  >
                    <span className="avatar-wrap">
                      <ActorAvatar name={a.display_name} isAgent avatarUrl={a.avatar_url} size="md" />
                      <span
                        className={`presence-dot ${
                          isRevoked
                            ? "offline"
                            : isPaused
                              ? "paused"
                              : liveSt
                                ? "working"
                                : isOnline
                                  ? "online"
                                  : "agent"
                        }`}
                        title={
                          isRevoked
                            ? "Revoked"
                            : isPaused
                              ? "Paused"
                              : liveSt
                                ? formatSingleAgentStatus(liveSt, actorsById)
                                : isOnline
                                  ? "Online"
                                  : "AI Agent"
                        }
                      />
                    </span>
                    <span className="actor-meta">
                      <span className="actor-top">
                        <span className="nav-label">{a.display_name}</span>
                        <span className="badge badge-agent">AI</span>
                        {isPaused && <span className="badge badge-paused">Paused</span>}
                        {liveSt && !isPaused && (
                          <span className="badge badge-working">
                            <Activity size={9} />
                          </span>
                        )}
                      </span>
                      {statusLine && <span className="actor-status-line">{statusLine}</span>}
                    </span>
                  </button>
                  {manageable && (
                    <button
                      type="button"
                      className="icon-btn sidebar-agent-action"
                      title={`Settings for ${a.display_name}`}
                      onClick={() => {
                        setMobileSidebarOpen(false);
                        setSettingsAgentId(a.id);
                      }}
                    >
                      <Settings size={13} />
                    </button>
                  )}
                </div>
              );
            })}

          <div className="section-header" style={{ marginTop: 10 }}>
            <button
              type="button"
              className="section-toggle-btn"
              aria-expanded={!collapsedSections.people}
              onClick={() => toggleSidebarSection("people")}
            >
              {collapsedSections.people ? <ChevronRight size={12} /> : <ChevronDown size={12} />}
              <span>People ({humans.length})</span>
            </button>
            {authProbe?.visiofficeOrgs && accountsAdminUrl && (
              <a
                href={accountsAdminUrl}
                target="_blank"
                rel="noreferrer"
                className="icon-btn"
                title="Manage people & invites on accounts.visioffice.app"
              >
                <ExternalLink size={12} />
              </a>
            )}
          </div>
          {!collapsedSections.people && humans.map((h) => {
            const isOnline = onlineActorIds.has(h.id) || (h.id === me?.id && wsStatus === "connected");
            const pres: PresenceState = !isOnline ? "offline" : awayActorIds.has(h.id) ? "away" : "online";
            const presLabel = PRESENCE_LABEL[pres];
            const statusLine = formatActorStatus(h);
            return (
              <button
                key={h.id}
                type="button"
                className={`actor-row actor-btn ${h.status === "revoked" ? "revoked" : ""}`}
                title={
                  statusLine
                    ? `${h.display_name} (${presLabel}) · ${statusLine}`
                    : h.id === me?.id
                      ? `You (${presLabel})`
                      : `Click to DM ${h.display_name} (${presLabel})`
                }
                onClick={() => void openDirectMessage(h)}
              >
                <span className="avatar-wrap">
                  <ActorAvatar name={h.display_name} avatarUrl={h.avatar_url} size="sm" />
                  <span className={`presence-dot ${pres}`} title={presLabel} />
                </span>
                <span className="actor-meta">
                  <span className="actor-top">
                    <span className="nav-label">{h.display_name}</span>
                    {(h.dnd_until ?? 0) > nowSec && (
                      <span
                        className="dnd-badge"
                        title={`Do Not Disturb until ${formatDndUntil(h.dnd_until!)}`}
                        aria-label="Do Not Disturb"
                      >
                        <Moon size={10} />
                      </span>
                    )}
                    <span style={{ fontSize: 11, color: "var(--text-muted)", flexShrink: 0 }}>@{h.handle}</span>
                  </span>
                  {statusLine && <span className="actor-status-line">{statusLine}</span>}
                </span>
              </button>
            );
          })}
        </div>

        <div className="sidebar-footer" ref={statusPopoverRef}>
          {statusPopoverOpen && (
            <div className="status-popover" role="dialog" aria-label="Your profile and status">
              {me && me.kind === "human" && (
                <div className="profile-photo-row">
                  <ActorAvatar name={me.display_name} avatarUrl={me.avatar_url} size="xl" />
                  <div className="profile-photo-meta">
                    <div className="profile-photo-actions">
                      <button
                        type="button"
                        className="btn btn-sm"
                        disabled={avatarBusy !== null}
                        onClick={() => avatarInputRef.current?.click()}
                      >
                        {avatarBusy === "upload" ? "Uploading..." : me.avatar_url ? "Change photo" : "Upload photo"}
                      </button>
                      {me.avatar_url && (
                        <button
                          type="button"
                          className="btn btn-sm"
                          disabled={avatarBusy !== null}
                          onClick={() => void removeMyAvatarPhoto()}
                        >
                          {avatarBusy === "remove" ? "Removing..." : "Remove photo"}
                        </button>
                      )}
                    </div>
                    {avatarError ? (
                      <span className="profile-photo-error" role="alert">
                        {avatarError}
                      </span>
                    ) : (
                      <span className="profile-photo-hint">PNG, JPEG, WebP or GIF, up to 2 MB</span>
                    )}
                  </div>
                  <input
                    ref={avatarInputRef}
                    type="file"
                    accept="image/png,image/jpeg,image/webp,image/gif"
                    hidden
                    onChange={(e) => {
                      const file = e.target.files?.[0];
                      e.target.value = "";
                      if (file) void uploadMyAvatar(file);
                    }}
                  />
                </div>
              )}
              <div className="status-popover-header">
                <span>Set a status</span>
                <button
                  type="button"
                  className="icon-btn"
                  style={{ width: 22, height: 22 }}
                  onClick={() => setStatusPopoverOpen(false)}
                  aria-label="Close status menu"
                >
                  <X size={13} />
                </button>
              </div>
              <form
                className="status-popover-form"
                onSubmit={(e) => {
                  e.preventDefault();
                  void saveQuickStatus(statusDraft);
                }}
              >
                <input
                  type="text"
                  className="status-popover-input"
                  placeholder="e.g. 🎧 Deep focus"
                  value={statusDraft}
                  onChange={(e) => setStatusDraft(e.target.value)}
                  maxLength={90}
                  autoFocus
                />
                <div className="status-popover-presets">
                  {[
                    "🗓️ In a meeting",
                    "🎧 Deep focus",
                    "🌴 Stepping away",
                    "🏠 Working remotely",
                  ].map((preset) => (
                    <button
                      key={preset}
                      type="button"
                      className="status-preset-btn"
                      disabled={statusSaving}
                      onClick={() => void saveQuickStatus(preset)}
                    >
                      {preset}
                    </button>
                  ))}
                </div>
                <div className="status-popover-actions">
                  {formatActorStatus(me) && (
                    <button
                      type="button"
                      className="btn btn-sm"
                      disabled={statusSaving}
                      onClick={() => void saveQuickStatus("clear")}
                    >
                      Clear
                    </button>
                  )}
                  <button type="submit" className="btn btn-primary btn-sm" disabled={statusSaving}>
                    {statusSaving ? "Saving..." : "Save"}
                  </button>
                </div>
              </form>
            </div>
          )}
          <div style={{ display: "flex", alignItems: "center", gap: 9, minWidth: 0 }}>
            <span className="avatar-wrap">
              <ActorAvatar
                name={me?.display_name ?? "?"}
                isAgent={me?.kind === "agent"}
                avatarUrl={me?.avatar_url}
                size="md"
                clickable={me?.kind === "human"}
                title={me?.kind === "human" ? "Change your photo or status" : undefined}
                onClick={() => {
                  if (me?.kind !== "human") return;
                  setStatusDraft(formatActorStatus(me));
                  setAvatarError(null);
                  setStatusPopoverOpen((v) => !v);
                }}
              />
              <span
                className={`presence-dot ${
                  wsStatus === "connected" || (me && onlineActorIds.has(me.id))
                    ? me && awayActorIds.has(me.id)
                      ? "away"
                      : "online"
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
              <div
                style={{
                  display: "flex",
                  alignItems: "center",
                  gap: 5,
                  fontSize: 13,
                  fontWeight: 600,
                  overflow: "hidden",
                }}
              >
                <span style={{ overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap" }}>
                  {me?.display_name ?? "..."}
                </span>
                {isDndActive && (
                  <span
                    className="dnd-badge"
                    title={`Do Not Disturb until ${formatDndUntil(dndUntil)}`}
                    aria-label="Do Not Disturb active"
                  >
                    <Moon size={10} />
                  </span>
                )}
              </div>
              <button
                type="button"
                className={`sidebar-status-btn ${formatActorStatus(me) ? "has-status" : ""}`}
                title={formatActorStatus(me) ? "Update your status" : "Set a custom status"}
                onClick={() => {
                  setStatusDraft(formatActorStatus(me));
                  setAvatarError(null);
                  setStatusPopoverOpen((v) => !v);
                }}
              >
                {formatActorStatus(me) || "Set a status"}
              </button>
            </div>
          </div>
          <div style={{ display: "flex", alignItems: "center", gap: 4 }}>
            <button
              type="button"
              className="icon-btn"
              title="Keyboard Shortcuts (? or ⌘/)"
              onClick={() => {
                setMobileSidebarOpen(false);
                setShowShortcuts(true);
              }}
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
          customEmojiMap={customEmojiMap}
          sidebarCollapsed={sidebarCollapsed}
          onShowSidebar={() => setSidebarCollapsed(false)}
          onOpenMobileMenu={openMobileMenu}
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
          onReplyInThread={async (cid, rootId, body, alsoSend, internal) => {
            if (!api) return;
            await api.postMessage(cid, body, {
              thread_root_id: rootId,
              also_send_to_channel: internal ? false : alsoSend,
              internal: Boolean(internal),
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
          customEmojiMap={customEmojiMap}
          sidebarCollapsed={sidebarCollapsed}
          onShowSidebar={() => setSidebarCollapsed(false)}
          onOpenMobileMenu={openMobileMenu}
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
          customEmojiMap={customEmojiMap}
          sidebarCollapsed={sidebarCollapsed}
          onShowSidebar={() => setSidebarCollapsed(false)}
          onOpenMobileMenu={openMobileMenu}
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
            <button
              type="button"
              className="icon-btn mobile-menu-btn"
              title="Open navigation"
              aria-label="Open navigation"
              onClick={openMobileMenu}
            >
              <Menu size={18} />
            </button>
            {sidebarCollapsed && (
              <button
                type="button"
                className="icon-btn desktop-sidebar-toggle"
                title="Show Sidebar (⌘⇧D)"
                onClick={() => setSidebarCollapsed(false)}
              >
                <PanelLeft size={16} />
              </button>
            )}
            <div className="channel-title-stack">
              <div className="channel-title-row">
                {activeChannel?.kind === "group_dm" ? (
                  <Users size={17} className="channel-title-icon" />
                ) : activeChannel?.kind === "dm" ? (
                  <MessageCircle size={17} className="channel-title-icon" />
                ) : activeChannel?.kind === "private" ? (
                  <Lock size={16} className="channel-title-icon" />
                ) : (
                  <Hash size={17} className="channel-title-icon" />
                )}
                <span className="channel-name">{activeChannel?.name ?? "Select a channel"}</span>
                {activeChannel && (
                  <button
                    type="button"
                    className={`star-btn ${starredChannelIds.has(activeChannel.id) ? "starred" : ""}`}
                    aria-pressed={starredChannelIds.has(activeChannel.id)}
                    title={
                      starredChannelIds.has(activeChannel.id)
                        ? activeChannel.kind === "dm" || activeChannel.kind === "group_dm"
                          ? "Unstar conversation"
                          : "Unstar channel"
                        : activeChannel.kind === "dm" || activeChannel.kind === "group_dm"
                          ? "Star conversation"
                          : "Star channel"
                    }
                    onClick={() => {
                      void toggleStarChannel(activeChannel.id);
                    }}
                  >
                    <Star size={14} fill={starredChannelIds.has(activeChannel.id) ? "currentColor" : "none"} />
                  </button>
                )}
              </div>
              {activeChannel?.topic && <div className="channel-topic">{activeChannel.topic}</div>}
            </div>
          </div>

          {activeChannel && (
            <div className="header-actions">
              {(() => {
                const isDmCh = activeChannel.kind === "dm" || activeChannel.kind === "group_dm";
                const memberList = isDmCh
                  ? [
                      ...(me ? [me] : []),
                      ...getDmPeerIds(activeChannel, me?.id)
                        .map((id) => actorsById[id])
                        .filter((a): a is Actor => Boolean(a)),
                    ]
                  : actors.filter((a) => a.status !== "revoked");
                const visibleStack = memberList.slice(0, 3);
                const count = isDmCh ? Math.max(getDmParticipantCount(activeChannel), memberList.length) : memberList.length;
                if (count === 0) return null;
                return (
                  <div className="header-member-group">
                    <button
                      type="button"
                      className={`header-member-stack ${detailsTab === "members" && !joinedJam && !openThreadRoot ? "active" : ""}`}
                      title={`View ${count} ${count === 1 ? "member" : "members"}`}
                      onClick={() => toggleDetailsDrawer("members")}
                    >
                      <span className="header-avatar-pile">
                        {visibleStack.map((m) => (
                          <span
                            key={m.id}
                            className={`header-pile-av ${m.kind === "agent" ? "agent" : ""}`}
                            style={m.kind === "agent" ? undefined : { background: avatarColorForName(m.display_name) }}
                            title={m.display_name}
                          >
                            {m.kind === "agent" ? <Bot size={10} /> : formatInitials(m.display_name)}
                          </span>
                        ))}
                      </span>
                      <span className="header-member-count">{count}</span>
                    </button>
                    {(activeChannel.kind === "public" || activeChannel.kind === "private") && (
                      <button
                        type="button"
                        className="icon-btn header-add-member-btn"
                        title="Add member to channel"
                        aria-label="Add member to channel"
                        onClick={() => setShowAddMember(true)}
                      >
                        <UserPlus size={14} />
                      </button>
                    )}
                  </div>
                );
              })()}
              <span className="header-divider" aria-hidden="true" />
              <div className="notif-menu-anchor">
                <button
                  type="button"
                  className={`icon-btn ${showNotifMenu ? "active" : ""}`}
                  aria-haspopup="dialog"
                  aria-expanded={showNotifMenu}
                  title={
                    isDndActive
                      ? `Do Not Disturb until ${formatDndUntil(dndUntil)} (click for notification settings)`
                      : (notifPrefsByChannel[activeChannel.id] ?? "all") === "muted"
                        ? "Channel muted (click for notification settings)"
                        : (notifPrefsByChannel[activeChannel.id] ?? "all") === "mentions"
                          ? "Mentions only (click for notification settings)"
                          : notifsEnabled
                            ? "All messages · Desktop notifications on"
                            : "Notification settings"
                  }
                  onClick={() => setShowNotifMenu((open) => !open)}
                >
                  {isDndActive ? (
                    <Moon size={15} className="dnd-icon" />
                  ) : (notifPrefsByChannel[activeChannel.id] ?? "all") === "muted" ? (
                    <BellOff size={15} />
                  ) : (notifPrefsByChannel[activeChannel.id] ?? "all") === "mentions" ? (
                    <Bell size={15} color="var(--accent)" />
                  ) : !notifsEnabled ? (
                    <BellOff size={15} />
                  ) : (
                    <Bell size={15} color="var(--green)" />
                  )}
                </button>
                {showNotifMenu && (
                  <NotificationMenu
                    channel={activeChannel}
                    level={notifPrefsByChannel[activeChannel.id] ?? "all"}
                    dndUntil={dndUntil}
                    nowSec={nowSec}
                    notifsEnabled={notifsEnabled}
                    notifPermission={
                      typeof Notification === "undefined" ? "unsupported" : Notification.permission
                    }
                    onSelectLevel={(nextLevel) => {
                      void updateChannelNotifLevel(activeChannel.id, nextLevel);
                    }}
                    onSetDnd={(payload) => {
                      void updateMyDnd(payload);
                    }}
                    onToggleBrowserNotifs={() => {
                      void toggleDesktopNotifications();
                    }}
                    onClose={() => setShowNotifMenu(false)}
                  />
                )}
              </div>
              {activePins.length > 0 && (
                <button
                  type="button"
                  className={`header-pill-btn ${detailsTab === "pins" && !joinedJam && !openThreadRoot ? "active" : ""}`}
                  title="Pinned messages"
                  onClick={() => toggleDetailsDrawer("pins")}
                >
                  <Pin size={13} /> <span>{activePins.length}</span>
                </button>
              )}
              <span className="header-tip-wrap">
              <button
                type="button"
                className={`header-sync-btn ${activeJamInChannel ? "live" : ""}`}
                aria-label={activeJamInChannel ? "Join the Sync in this channel" : "Start a Sync in this channel"}
                aria-describedby="sync-tooltip"
                onClick={() => void handleStartOrJoinJam()}
              >
                {activeJamInChannel ? (
                  <span className="sync-wave" aria-hidden="true">
                    <span />
                    <span />
                    <span />
                  </span>
                ) : (
                  <Radio size={14} />
                )}
                <span className="header-btn-label">{activeJamInChannel ? "Join Sync" : "Sync"}</span>
              </button>
              <span id="sync-tooltip" role="tooltip" className="header-tip">
                <strong>{activeJamInChannel ? "A Sync is live" : "Start a Sync"}</strong>
                {activeJamInChannel
                  ? "Join the live call in this channel. Voice, video and screen sharing."
                  : "A live call with this channel: voice, video and screen sharing. It doesn't refresh messages."}
              </span>
              </span>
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
              Join Sync
            </button>
          </div>
        )}

        <div className="messages-scroll-shell">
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
          {activeChannel && !hasMoreByChannel[activeChannel.id] && (
            <div className="channel-intro">
              <div
                className={`channel-intro-badge ${activeChannel.kind === "dm" ? "dm" : ""}`}
                style={
                  activeChannel.kind === "dm"
                    ? { background: avatarColorForName(activeChannel.name) }
                    : undefined
                }
              >
                {activeChannel.kind === "dm" ? (
                  <span>{formatInitials(activeChannel.name)}</span>
                ) : activeChannel.kind === "group_dm" ? (
                  <Users size={24} />
                ) : activeChannel.kind === "private" ? (
                  <Lock size={22} />
                ) : (
                  <Hash size={24} />
                )}
              </div>
              <h2 className="channel-intro-title">
                {activeChannel.kind === "dm" || activeChannel.kind === "group_dm"
                  ? activeChannel.name
                  : `Welcome to #${activeChannel.name}`}
              </h2>
              <p className="channel-intro-desc">
                {activeChannel.topic
                  ? activeChannel.topic
                  : activeChannel.kind === "dm"
                    ? `This is the beginning of your direct conversation with ${activeChannel.name}.`
                    : activeChannel.kind === "group_dm"
                      ? `This is the beginning of your group conversation.`
                      : `This is the beginning of the #${activeChannel.name} channel.`}
              </p>
              {(activeChannel.kind === "public" || activeChannel.kind === "private") && (
                <>
                  <div className="channel-intro-actions">
                    <button
                      type="button"
                      className="channel-intro-btn"
                      onClick={() => setShowAddMember(true)}
                    >
                      <UserPlus size={14} />
                      <span>Invite teammates</span>
                    </button>
                    <button
                      type="button"
                      className="channel-intro-btn"
                      onClick={() => {
                        setTopicDraft(activeChannel.topic ?? "");
                        setEditingTopic((v) => !v);
                      }}
                    >
                      <Pencil size={13} />
                      <span>{activeChannel.topic ? "Edit topic" : "Set channel topic"}</span>
                    </button>
                  </div>
                  {editingTopic && (
                    <form
                      className="channel-topic-form"
                      onSubmit={(e) => {
                        e.preventDefault();
                        void saveInlineTopic();
                      }}
                    >
                      <input
                        type="text"
                        className="channel-topic-input"
                        placeholder="What is this channel about?"
                        value={topicDraft}
                        onChange={(e) => setTopicDraft(e.target.value)}
                        maxLength={250}
                        autoFocus
                      />
                      <button type="submit" className="btn btn-primary btn-sm" disabled={topicSaving}>
                        {topicSaving ? "Saving..." : "Save"}
                      </button>
                      <button
                        type="button"
                        className="btn btn-sm"
                        onClick={() => setEditingTopic(false)}
                      >
                        Cancel
                      </button>
                    </form>
                  )}
                  {!onboardingDismissed && activeChannel.kind === "public" && activeMessages.length <= 10 && (() => {
                    const steps = [
                      {
                        id: "invite",
                        label: "Invite your team",
                        done: humans.length > 1,
                        onClick: () => setShowAddMember(true),
                      },
                      {
                        id: "channel",
                        label: "Create a channel",
                        done: channels.filter((c) => c.kind === "public" || c.kind === "private").length > 1,
                        onClick: () => setShowNewChannel(true),
                      },
                      {
                        id: "agent",
                        label: "Connect an AI agent",
                        done: agents.length > 0,
                        onClick: () => setShowSpawnAgent(true),
                      },
                      {
                        id: "sync",
                        label: "Start your first Sync",
                        done: Boolean(activeJamInChannel || joinedJam),
                        onClick: () => void handleStartOrJoinJam(),
                      },
                    ];
                    const doneCount = steps.filter((s) => s.done).length;
                    if (doneCount === steps.length) return null;
                    return (
                      <div className="onboarding-card">
                        <div className="onboarding-card-header">
                          <div className="onboarding-card-title">
                            <span>Get started with {workspace?.name ?? "your workspace"}</span>
                            <span className="onboarding-progress">
                              {doneCount}/{steps.length}
                            </span>
                          </div>
                          <button
                            type="button"
                            className="icon-btn"
                            style={{ width: 22, height: 22 }}
                            title="Dismiss checklist"
                            aria-label="Dismiss checklist"
                            onClick={dismissOnboarding}
                          >
                            <X size={13} />
                          </button>
                        </div>
                        <div className="onboarding-steps">
                          {steps.map((step) => (
                            <button
                              key={step.id}
                              type="button"
                              className={`onboarding-step ${step.done ? "done" : ""}`}
                              onClick={step.onClick}
                            >
                              <span className="onboarding-check" aria-hidden="true">
                                {step.done ? <Check size={11} /> : null}
                              </span>
                              <span>{step.label}</span>
                            </button>
                          ))}
                        </div>
                      </div>
                    );
                  })()}
                </>
              )}
            </div>
          )}
          {activeMessages.length > 0 &&
            activeMessages.map((msg, idx) => {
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

              const isUnreadDivider = Boolean(activeChannelId && unreadDividerByChannel[activeChannelId] === msg.id);
              const isEmojiOpen = emojiTarget?.kind === "message" && emojiTarget.messageId === msg.id;
              const isPinned = pinnedMessageIds.has(msg.id);
              const isBookmarked = bookmarkedIds.has(msg.id);
              const isBroadcast = Boolean(msg.thread_root_id && msg.also_send_to_channel);
              const prevMsg = idx > 0 ? activeMessages[idx - 1] : null;
              const showDateDivider = Boolean(
                msg.created_at > 0 && (!prevMsg || !isSameLocalDay(prevMsg.created_at, msg.created_at)),
              );
              const isGrouped = Boolean(
                prevMsg &&
                  !showDateDivider &&
                  prevMsg.author_id === msg.author_id &&
                  isSameLocalDay(prevMsg.created_at, msg.created_at) &&
                  msg.created_at - prevMsg.created_at >= 0 &&
                  msg.created_at - prevMsg.created_at <= 300 &&
                  !isUnreadDivider &&
                  !isPinned &&
                  !isBroadcast &&
                  !msg.approval &&
                  !msg.proactive &&
                  !prevMsg.proactive,
              );

              return (
                <div key={msg.id} className={`message-row ${isGrouped ? "is-grouped" : ""}`}>
                  {showDateDivider && (
                    <div className="date-divider">
                      <span>{formatDateDivider(msg.created_at, nowSec)}</span>
                    </div>
                  )}
                  {isUnreadDivider && (
                    <div className="unread-divider">
                      <span>New messages</span>
                    </div>
                  )}
                  <div
                    data-msg-id={msg.id}
                    className={`message-card ${isGrouped ? "is-grouped" : ""} ${isAgent ? "from-agent" : ""} ${isPinned ? "is-pinned" : ""} ${highlightedMsgId === msg.id ? "msg-highlight" : ""}`}
                  >
                    {isGrouped ? (
                      <div className="msg-gutter">
                        <MessageTimestamp
                          unixSec={msg.created_at}
                          variant="gutter"
                          onClick={() => void copyMessageLink(msg)}
                        />
                      </div>
                    ) : (
                      <ActorAvatar
                        name={author?.display_name ?? UNKNOWN_ACTOR_NAME}
                        isAgent={isAgent}
                        avatarUrl={author?.avatar_url}
                        size="lg"
                        clickable={isAgent}
                        title={isAgent ? `Inspect ${author?.display_name ?? UNKNOWN_ACTOR_NAME}` : undefined}
                        onClick={() => {
                          if (isAgent) setInspectingAgentId(msg.author_id);
                        }}
                      />
                    )}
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
                      {isBroadcast && (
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
                      {!isGrouped && (
                        <div className="message-meta">
                          {isAgent ? (
                            <button
                              type="button"
                              className="message-author author-link"
                              onClick={() => setInspectingAgentId(msg.author_id)}
                            >
                              {author?.display_name ?? UNKNOWN_ACTOR_NAME}
                            </button>
                          ) : (
                            <span className="message-author">{author?.display_name ?? UNKNOWN_ACTOR_NAME}</span>
                          )}
                          {isAgent && (
                            <button
                              type="button"
                              className="badge badge-agent badge-btn"
                              title="View agent profile"
                              onClick={() => setInspectingAgentId(msg.author_id)}
                            >
                              <Bot size={10} /> AI
                            </button>
                          )}
                          <MessageTimestamp
                            unixSec={msg.created_at}
                            variant="meta"
                            onClick={() => void copyMessageLink(msg)}
                          />
                          {msg.edited_at ? <span className="message-time">(edited)</span> : null}
                          {msg.proactive && (
                            <span
                              className="proactive-pill"
                              title="Posted proactively by this agent without being mentioned"
                            >
                              unprompted
                            </span>
                          )}
                          {msg.approval && (
                            <span className="approval-pill" title="Approved from an agent draft">
                              <CheckCircle2 size={10} />
                              <span>
                                Approved by{" "}
                                {actorsById[msg.approval.approved_by]?.display_name ?? msg.approval.approved_by}
                                {msg.approval.edited ? " (edited)" : ""}
                              </span>
                            </span>
                          )}
                          {msg.external_thread && <ExternalThreadBadge ext={msg.external_thread} />}
                        </div>
                      )}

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
                          <>
                            <MarkdownBody
                              text={msg.body}
                              currentHandle={me?.handle}
                              knownHandles={knownHandles}
                              knownChannels={knownChannels}
                              customEmojiMap={customEmojiMap}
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
                            {isGrouped && msg.edited_at ? (
                              <span className="message-time msg-edited-inline">(edited)</span>
                            ) : null}
                          </>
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
                                onClick={(e) => {
                                  if (!e.metaKey && !e.ctrlKey && !e.shiftKey) {
                                    e.preventDefault();
                                    openImageLightbox(att);
                                  }
                                }}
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

                      {msg.unfurls && msg.unfurls.length > 0 && (
                        <UnfurlCards
                          unfurls={msg.unfurls}
                          onDismiss={() => void dismissUnfurls(msg.id, msg.channel_id)}
                        />
                      )}

                      {grouped.size > 0 && (
                        <div className="message-footer">
                          {Array.from(grouped.entries()).map(([emoji, info]) => (
                            <button
                              key={emoji}
                              type="button"
                              className={`reaction-pill ${info.mine ? "mine" : ""}`}
                              title={emoji}
                              onClick={() => void toggleReaction(msg.id, emoji)}
                            >
                              <span className="reaction-emoji-glyph">
                                {renderEmojiGlyph(emoji, customEmojiMap)}
                              </span>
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
                                  style={pAgent ? undefined : { background: avatarColorForName(p?.display_name ?? pid) }}
                                  title={p?.display_name ?? pid}
                                >
                                  {pAgent ? <Bot size={10} /> : formatInitials(p?.display_name ?? pid)}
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

                    <MessageActionPill
                      isEmojiOpen={isEmojiOpen}
                      onToggleEmoji={() =>
                        setEmojiTarget((cur) =>
                          cur?.kind === "message" && cur.messageId === msg.id
                            ? null
                            : { kind: "message", messageId: msg.id },
                        )
                      }
                      onCloseEmoji={() => setEmojiTarget(null)}
                      onSelectEmoji={(emoji) => void toggleReaction(msg.id, emoji)}
                      customEmoji={customEmoji}
                      onOpenManageCustomEmoji={() => setShowCustomEmoji(true)}
                      isMoreOpen={openMoreMsgId === msg.id}
                      onToggleMore={() =>
                        setOpenMoreMsgId((cur) => (cur === msg.id ? null : msg.id))
                      }
                      onCloseMore={() => setOpenMoreMsgId(null)}
                      onReplyThread={() => {
                        setJoinedJam(null);
                        setDetailsTab(null);
                        setOpenThreadId(msg.id);
                      }}
                      isThreadActive={openThreadId === msg.id}
                      onForward={() => setForwardingMessage(msg)}
                      isForwardActive={forwardingMessage?.id === msg.id}
                      isBookmarked={isBookmarked}
                      onToggleBookmark={() => void toggleBookmark(msg.id)}
                      canEdit={msg.author_id === me?.id}
                      onEdit={() => {
                        setEditingMsgId(msg.id);
                        setEditingDraft(msg.body);
                      }}
                      isPinned={isPinned}
                      onTogglePin={() => void togglePinMessage(msg.id)}
                      onQuoteReply={() => quoteReplyToComposer(msg)}
                      onCopyLink={() => void copyMessageLink(msg)}
                      canDelete={msg.author_id === me?.id || isWorkspaceAdmin}
                      deleteLabel={msg.author_id === me?.id ? "Delete message" : "Moderate: Delete message"}
                      onDelete={() => void api?.deleteMessage(msg.id)}
                    />
                  </div>
                </div>
              );
            })}
          {activeTimelineDrafts.length > 0 && (
            <div className="drafts-stack">
              {activeTimelineDrafts.map((d) => (
                <AgentDraftCard
                  key={d.id}
                  draft={d}
                  agent={actorsById[d.agent_actor_id]}
                  canResolve={me?.kind !== "agent"}
                  showThreadLink={Boolean(d.thread_root_id)}
                  currentHandle={me?.handle}
                  knownHandles={knownHandles}
                  knownChannels={knownChannels}
                  customEmojiMap={customEmojiMap}
                  onSend={handleSendAgentDraft}
                  onDiscard={handleDiscardAgentDraft}
                  onInspectAgent={(actorId) => setInspectingAgentId(actorId)}
                  onOpenThread={(rootId) => {
                    setJoinedJam(null);
                    setDetailsTab(null);
                    setOpenThreadId(rootId);
                  }}
                  onMentionClick={(handle) => {
                    const target = actors.find((a) => a.handle.toLowerCase() === handle);
                    if (target?.kind === "agent") {
                      setInspectingAgentId(target.id);
                    } else if (target && target.id !== me?.id) {
                      void openDirectMessage(target);
                    }
                  }}
                  onChannelClick={(chName) => {
                    const target = channels.find((c) => c.name.toLowerCase() === chName);
                    if (target) {
                      setActiveChannelId(target.id);
                      setOpenThreadId(null);
                    }
                  }}
                />
              ))}
            </div>
          )}
          {(activeTimelineSuggestions.length > 0 || activeTimelineAcceptedSuggestions.length > 0) && (
            <div className="drafts-stack">
              {activeTimelineSuggestions.map((s) => (
                <AgentSuggestionCard
                  key={s.id}
                  suggestion={s}
                  agent={actorsById[s.agent_actor_id]}
                  canResolve={me?.kind !== "agent"}
                  showThreadLink={Boolean(s.thread_root_id)}
                  currentHandle={me?.handle}
                  knownHandles={knownHandles}
                  knownChannels={knownChannels}
                  customEmojiMap={customEmojiMap}
                  onAccept={handleAcceptSuggestion}
                  onDismiss={handleDismissSuggestion}
                  onStale={handleStaleSuggestion}
                  onInspectAgent={(actorId) => setInspectingAgentId(actorId)}
                  onOpenThread={(rootId) => {
                    setJoinedJam(null);
                    setDetailsTab(null);
                    setOpenThreadId(rootId);
                  }}
                  onMentionClick={(handle) => {
                    const target = actors.find((a) => a.handle.toLowerCase() === handle);
                    if (target?.kind === "agent") {
                      setInspectingAgentId(target.id);
                    } else if (target && target.id !== me?.id) {
                      void openDirectMessage(target);
                    }
                  }}
                  onChannelClick={(chName) => {
                    const target = channels.find((c) => c.name.toLowerCase() === chName);
                    if (target) {
                      setActiveChannelId(target.id);
                      setOpenThreadId(null);
                    }
                  }}
                />
              ))}
              {activeTimelineAcceptedSuggestions.map((n) => (
                <AcceptedSuggestionBanner
                  key={n.id}
                  notice={n}
                  agent={actorsById[n.agent_actor_id]}
                  onDismissNotice={handleDismissAcceptedSuggestion}
                  onInspectAgent={(actorId) => setInspectingAgentId(actorId)}
                />
              ))}
            </div>
          )}
          <div ref={messagesEndRef} />
        </div>
        {showJumpLatest && (
          <button
            type="button"
            className="jump-latest-btn"
            onClick={() => {
              messagesEndRef.current?.scrollIntoView({ behavior: "smooth" });
              setShowJumpLatest(false);
            }}
          >
            <ArrowDown size={13} />
            <span>Jump to latest</span>
          </button>
        )}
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
                      : slashNotice.kind === "reminders"
                        ? `Pending reminders (${reminders.length})`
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
                      const dotClass = isOnline
                        ? awayActorIds.has(a.id)
                          ? "away"
                          : "online"
                        : a.kind === "agent"
                          ? "agent"
                          : "offline";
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
                              <ActorAvatar
                                name={a.display_name}
                                isAgent={a.kind === "agent"}
                                avatarUrl={a.avatar_url}
                                size="xs"
                              />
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
              ) : slashNotice.kind === "reminders" ? (
                <div className="slash-help-grid">
                  {reminders.length === 0 ? (
                    <div className="slash-notice-body">
                      No pending reminders. Try <code>/remind in 10m check deploy</code> or{" "}
                      <code>/remind tomorrow 9am standup</code>.
                    </div>
                  ) : (
                    reminders.map((rem) => {
                      const ch = rem.channel_id ? channelsById[rem.channel_id] : undefined;
                      const chLabel = ch ? (ch.kind === "dm" || ch.kind === "group_dm" ? ch.name : `#${ch.name}`) : "";
                      return (
                        <div key={rem.id} className="slash-reminder-row">
                          <div className="slash-reminder-main">
                            <span className="slash-reminder-text">{rem.text}</span>
                            <span className="slash-desc">
                              {formatScheduleTime(rem.remind_at)}
                              {chLabel ? ` · ${chLabel}` : ""}
                            </span>
                          </div>
                          <button
                            type="button"
                            className="icon-btn"
                            style={{ width: 22, height: 22 }}
                            title="Cancel reminder"
                            onClick={() => {
                              if (!api || !workspace) return;
                              void api
                                .deleteReminder(rem.id, workspace.id)
                                .then(() => setReminders((prev) => prev.filter((r) => r.id !== rem.id)))
                                .catch(() => {});
                            }}
                          >
                            <Trash2 size={12} />
                          </button>
                        </div>
                      );
                    })
                  )}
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
            <div
              className="slash-popover"
              role="listbox"
              aria-label={
                tokenMatch.trigger === "@"
                  ? "Mentions"
                  : tokenMatch.trigger === ":"
                    ? "Emoji shortcodes"
                    : "Channels"
              }
            >
              <div className="slash-popover-head">
                <span>
                  {tokenMatch.trigger === "@"
                    ? "Mention person or agent"
                    : tokenMatch.trigger === ":"
                      ? "Emoji"
                      : "Link channel"}
                </span>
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
                      <ActorAvatar name={item.label} isAgent={item.isAgent} avatarUrl={item.avatarUrl} size="xs" />
                    ) : item.kind === "emoji" ? (
                      item.imageUrl ? (
                        <img src={item.imageUrl} alt={item.label} className="autocomplete-emoji-img" />
                      ) : (
                        <span className="autocomplete-emoji-glyph">{item.unicode}</span>
                      )
                    ) : item.isPrivate ? (
                      <Lock size={13} color="var(--text-secondary)" />
                    ) : (
                      <Hash size={13} color="var(--text-secondary)" />
                    )}
                    <span style={{ fontWeight: 600, fontSize: 13 }}>{item.label}</span>
                    {item.kind === "actor" && item.isAgent && (
                      <span className="badge badge-agent">AI</span>
                    )}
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
                customEmoji={customEmoji}
                onOpenManageCustom={() => setShowCustomEmoji(true)}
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
            ) : activeChannelAgentStatuses.length > 0 || typingNames.length > 0 ? (
              <span className="typing-bar-items">
                {activeChannelAgentStatuses.length > 0 && (
                  <span className="agent-status-inline">
                    <span className="agent-status-dot" />
                    <span>
                      {activeChannelAgentStatuses
                        .map((st) => formatSingleAgentStatus(st, actorsById))
                        .join(" · ")}
                    </span>
                  </span>
                )}
                {activeChannelAgentStatuses.length > 0 && typingNames.length > 0 && (
                  <span className="typing-bar-sep">·</span>
                )}
                {typingNames.length > 0 && (
                  <span className="typing-live">
                    <span className="typing-dots" aria-hidden="true">
                      <span />
                      <span />
                      <span />
                    </span>
                    <span>
                      {typingNames.join(", ")} {typingNames.length === 1 ? "is" : "are"} typing
                    </span>
                  </span>
                )}
              </span>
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
          <div className="composer-card">
            {showFmtBar && (
              <div className="composer-fmt-row">
                <FormattingToolbar
                  textareaRef={composerInputRef}
                  value={draft}
                  disabled={!activeChannel}
                  onChange={(next, nextCaret) => {
                    setDraft(next);
                    setComposerCaret(nextCaret ?? next.length);
                    setSlashDismissed(false);
                    setTokenDismissed(false);
                  }}
                />
              </div>
            )}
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
            <textarea
              ref={composerInputRef}
              className="composer-input"
              rows={2}
              placeholder={
                activeChannel
                  ? `Message ${activeChannel.kind === "dm" || activeChannel.kind === "group_dm" ? activeChannel.name : `#${activeChannel.name}`}`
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
            <div className="composer-footer">
              <div className="composer-tools">
                <button
                  type="button"
                  className="icon-btn composer-tool-btn"
                  title="Attach file or drag/paste image"
                  aria-label="Attach file"
                  disabled={!activeChannel || uploading}
                  onClick={() => fileInputRef.current?.click()}
                >
                  <Paperclip size={16} />
                </button>
                <button
                  type="button"
                  className={`icon-btn composer-tool-btn fmt-toggle-btn ${showFmtBar ? "active" : ""}`}
                  title={showFmtBar ? "Hide formatting toolbar" : "Show formatting toolbar"}
                  aria-label="Toggle formatting toolbar"
                  aria-pressed={showFmtBar}
                  disabled={!activeChannel}
                  onMouseDown={(e) => e.preventDefault()}
                  onClick={toggleFmtBar}
                >
                  Aa
                </button>
                <button
                  type="button"
                  className={`icon-btn composer-tool-btn ${emojiTarget?.kind === "composer" ? "active" : ""}`}
                  title="Insert emoji"
                  aria-label="Insert emoji"
                  disabled={!activeChannel}
                  onClick={() =>
                    setEmojiTarget((cur) => (cur?.kind === "composer" ? null : { kind: "composer" }))
                  }
                >
                  <Smile size={16} />
                </button>
                <button
                  type="button"
                  className="icon-btn composer-tool-btn"
                  title="Mention someone (@)"
                  aria-label="Mention someone"
                  disabled={!activeChannel}
                  onMouseDown={(e) => e.preventDefault()}
                  onClick={() => {
                    const needsSpace = draft.length > 0 && !/\s$/.test(draft);
                    const next = `${draft}${needsSpace ? " " : ""}@`;
                    setDraft(next);
                    setComposerCaret(next.length);
                    setTokenDismissed(false);
                    composerInputRef.current?.focus();
                  }}
                >
                  <AtSign size={15} />
                </button>
                <button
                  type="button"
                  className="icon-btn composer-tool-btn"
                  title="Slash commands (/)"
                  aria-label="Slash commands"
                  disabled={!activeChannel}
                  onMouseDown={(e) => e.preventDefault()}
                  onClick={() => {
                    const next = draft.startsWith("/") ? draft : "/";
                    setDraft(next);
                    setComposerCaret(next.length);
                    setSlashDismissed(false);
                    composerInputRef.current?.focus();
                  }}
                >
                  <Slash size={15} />
                </button>
              </div>
              <div className="composer-send-group">
                <ScheduledPopover
                  open={showScheduledPopover}
                  onToggle={() => {
                    setShowScheduledPopover((cur) => {
                      const next = !cur;
                      if (next && api && workspace) {
                        void Promise.all([
                          api.listReminders(workspace.id).catch(() => null),
                          api.listScheduledMessages(workspace.id).catch(() => null),
                        ]).then(([rRes, sRes]) => {
                          if (rRes) setReminders(rRes.reminders ?? []);
                          if (sRes) setScheduledMessages(sRes.scheduled_messages ?? []);
                        });
                      }
                      return next;
                    });
                  }}
                  onClose={() => setShowScheduledPopover(false)}
                  disabled={!activeChannel || sending || uploading}
                  hasDraft={Boolean(draft.trim())}
                  draftPreview={draft.trim()}
                  channelName={
                    activeChannel
                      ? activeChannel.kind === "dm" || activeChannel.kind === "group_dm"
                        ? activeChannel.name
                        : `#${activeChannel.name}`
                      : ""
                  }
                  scheduledMessages={scheduledMessages}
                  reminders={reminders}
                  channelsById={channelsById}
                  onScheduleMessage={async (sendAtUnix) => {
                    if (!api || !activeChannel) return;
                    const body = draft.trim();
                    if (!body) return;
                    const created = await api.scheduleMessage(activeChannel.id, {
                      body,
                      send_at: sendAtUnix,
                    });
                    setScheduledMessages((prev) =>
                      [...prev.filter((sm) => sm.id !== created.id), created].sort((a, b) => a.send_at - b.send_at),
                    );
                    clearDraftForKey(channelDraftKey(activeChannel.id));
                    setSlashNotice({
                      kind: "info",
                      text: `Scheduled message for ${formatScheduleTime(created.send_at)}.`,
                    });
                  }}
                  onCancelScheduled={async (id) => {
                    if (!api || !workspace) return;
                    await api.cancelScheduledMessage(id, workspace.id);
                    setScheduledMessages((prev) => prev.filter((sm) => sm.id !== id));
                  }}
                  onCancelReminder={async (id) => {
                    if (!api || !workspace) return;
                    await api.deleteReminder(id, workspace.id);
                    setReminders((prev) => prev.filter((r) => r.id !== id));
                  }}
                />
                <button
                  type="button"
                  className={`composer-send-btn ${draft.trim() || pendingAttachments.length > 0 ? "ready" : ""}`}
                  title="Send message (Enter)"
                  aria-label="Send message"
                  disabled={!activeChannel || sending || uploading || (!draft.trim() && pendingAttachments.length === 0)}
                  onClick={() => void sendMessage()}
                >
                  <Send size={15} />
                </button>
              </div>
            </div>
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
          pendingDrafts={activeThreadDrafts}
          pendingSuggestions={activeThreadSuggestions}
          acceptedSuggestions={activeThreadAcceptedSuggestions}
          agentStatuses={activeThreadAgentStatuses}
          typingNames={activeThreadTypingNames}
          onTyping={() => {
            const now = Date.now();
            const last = lastThreadTypingSentRef.current;
            if (last.rootId !== openThreadRoot.id || now - last.ts > 2500) {
              lastThreadTypingSentRef.current = { rootId: openThreadRoot.id, ts: now };
              socketRef.current?.sendTyping(openThreadRoot.channel_id, openThreadRoot.id);
            }
          }}
          meId={me?.id}
          meKind={me?.kind}
          currentHandle={me?.handle}
          knownHandles={knownHandles}
          knownChannels={knownChannels}
          canModerate={isWorkspaceAdmin}
          onSendDraft={handleSendAgentDraft}
          onDiscardDraft={handleDiscardAgentDraft}
          onAcceptSuggestion={handleAcceptSuggestion}
          onDismissSuggestion={handleDismissSuggestion}
          onStaleSuggestion={handleStaleSuggestion}
          onDismissAcceptedSuggestion={handleDismissAcceptedSuggestion}
          onInspectAgent={(actorId) => setInspectingAgentId(actorId)}
          draft={getDraftText(drafts, threadDraftKey(openThreadRoot.id))}
          onDraftChange={(rootId, text) => setDraftForKey(threadDraftKey(rootId), text)}
          onClearDraft={(rootId) => clearDraftForKey(threadDraftKey(rootId))}
          pendingAttachments={pendingAttachmentsByThread[openThreadRoot.id] ?? []}
          onPendingAttachmentsChange={updateThreadPendingAttachments}
          customEmoji={customEmoji}
          customEmojiMap={customEmojiMap}
          onOpenManageCustomEmoji={() => setShowCustomEmoji(true)}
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
          onDismissUnfurls={dismissUnfurls}
          onOpenImage={(att) => openImageLightbox(att)}
          highlightedMsgId={highlightedMsgId}
          onCopyLink={(msg, threadRootId) => void copyMessageLink(msg, threadRootId)}
          onForwardMessage={(msg) => setForwardingMessage(msg)}
          onSendReply={async (body, opts) => {
            const reply = await api.postMessage(openThreadRoot.channel_id, body, {
              thread_root_id: openThreadRoot.id,
              also_send_to_channel: opts.internal ? false : opts.also_send_to_channel,
              internal: opts.internal,
              attachment_ids: opts.attachment_ids,
            });
            setThreadReplies((prev) => (prev.some((r) => r.id === reply.id) ? prev : [...prev, reply]));
          }}
          showFmtBar={showFmtBar}
          onToggleFmtBar={toggleFmtBar}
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
          agentProfilesById={agentProfilesById}
          pausedAgentIds={pausedAgentIds}
          agentStatuses={activeChannelStatusesAll}
          customEmojiMap={customEmojiMap}
          meId={me?.id}
          isWorkspaceAdmin={isWorkspaceAdmin}
          membersRefreshTick={membersRefreshTick}
          filesRefreshTick={filesRefreshTick}
          autonomyVersion={autonomyVersion}
          onUnpin={async (msgId) => {
            await api.unpinMessage(activeChannel.id, msgId);
            setPinsByChannel((prev) => ({
              ...prev,
              [activeChannel.id]: (prev[activeChannel.id] ?? []).filter((p) => p.message_id !== msgId),
            }));
          }}
          onOpenAddMember={() => setShowAddMember(true)}
          onOpenDirectMessage={(actor) => void openDirectMessage(actor)}
          onInspectAgent={(actorId) => setInspectingAgentId(actorId)}
          onOpenAgentSettings={(actor) => setSettingsAgentId(actor.id)}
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
          onOpenImage={(att, list) => openImageLightbox(att, list)}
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

      {showNewDm && api && workspace && (
        <NewDmModal
          api={api}
          workspaceId={workspace.id}
          actors={actors}
          meId={me?.id}
          onlineActorIds={onlineActorIds}
          onCreated={(ch) => {
            setChannels((prev) => (prev.some((c) => c.id === ch.id) ? prev : [...prev, ch]));
            setMainView("channel");
            setActiveChannelId(ch.id);
            setOpenThreadId(null);
          }}
          onClose={() => setShowNewDm(false)}
        />
      )}

      {showAdminModal && api && workspace && (
        <AdminModal
          api={api}
          workspace={workspace}
          me={me}
          isAdmin={isWorkspaceAdmin}
          actors={actors}
          actorsById={actorsById}
          agentProfilesById={agentProfilesById}
          pausedAgentIds={pausedAgentIds}
          onOpenSpawnAgent={() => setShowSpawnAgent(true)}
          onOpenAgentSettings={(agent) => {
            setShowAdminModal(false);
            setSettingsAgentId(agent.id);
          }}
          onInspectAgent={(actorId) => {
            setShowAdminModal(false);
            setInspectingAgentId(actorId);
          }}
          onActorRevoked={handleActorsRevoked}
          onChannelUnarchived={(ch) => {
            setChannels((prev) => {
              if (prev.some((c) => c.id === ch.id)) {
                return prev.map((c) => (c.id === ch.id ? { ...ch, archived_at: 0 } : c));
              }
              return [...prev, { ...ch, archived_at: 0 }];
            });
            socketRef.current?.subscribe([ch.id]);
          }}
          onWorkspaceUpdated={(updated) => {
            setWorkspaces((prev) =>
              prev.map((w) => (w.id === updated.id ? { ...w, name: updated.name } : w)),
            );
          }}
          onClose={() => setShowAdminModal(false)}
        />
      )}

      {showSpawnAgent && api && workspace && (
        <SpawnAgentModal
          api={api}
          workspaceId={workspace.id}
          serverUrl={session.serverUrl}
          channels={channels}
          activeChannelId={activeChannelId}
          onSpawned={(actor, profile, addedChannelIds) => {
            setActors((prev) => (prev.some((a) => a.id === actor.id) ? prev : [...prev, actor]));
            if (profile) {
              handleAgentProfileUpdated(profile);
            }
            if (addedChannelIds && addedChannelIds.includes(activeChannelId)) {
              setMembersRefreshTick((n) => n + 1);
            }
          }}
          onClose={() => setShowSpawnAgent(false)}
        />
      )}

      {inspectingAgent && api && (
        <AgentProfileCard
          api={api}
          agent={inspectingAgent}
          cachedProfile={agentProfilesById[inspectingAgent.id]}
          actorsById={actorsById}
          isPaused={pausedAgentIds.has(inspectingAgent.id)}
          liveStatus={liveStatusByAgentId[inspectingAgent.id]}
          canManage={canManageAgent(inspectingAgent)}
          onProfileLoaded={handleAgentProfileUpdated}
          onOpenDirectMessage={(agent) => void openDirectMessage(agent)}
          onOpenSettings={(agent) => setSettingsAgentId(agent.id)}
          onClose={() => setInspectingAgentId(null)}
        />
      )}

      {settingsAgent && api && workspace && (
        <AgentSettingsModal
          api={api}
          workspaceId={workspace.id}
          agent={settingsAgent}
          cachedProfile={agentProfilesById[settingsAgent.id]}
          channels={channels}
          actorsById={actorsById}
          onProfileUpdated={handleAgentProfileUpdated}
          onChannelAutonomyChanged={() => setAutonomyVersion((v) => v + 1)}
          onAgentRevoked={handleActorsRevoked}
          onClose={() => setSettingsAgentId(null)}
          isWorkspaceAdmin={isWorkspaceAdmin}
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
          onOpenNewDm={() => setShowNewDm(true)}
          onSearchMessages={(q) => {
            setSearchInitialQuery(q);
            setShowSearch(true);
          }}
          onClose={() => setQuickSwitcherMode(null)}
        />
      )}

      {showShortcuts && <ShortcutsModal onClose={() => setShowShortcuts(false)} />}

      {lightboxState && (
        <ImageLightbox
          images={lightboxState.images}
          initialIndex={lightboxState.index}
          onClose={() => setLightboxState(null)}
        />
      )}

      {showCustomEmoji && api && workspace && (
        <CustomEmojiModal
          api={api}
          workspaceId={workspace.id}
          workspaceName={workspace.name}
          workspaceRole={workspace.role}
          me={me}
          actorsById={actorsById}
          customEmoji={customEmoji}
          onCreated={(ce) =>
            setCustomEmoji((prev) => {
              const next = prev.filter((x) => x.shortcode !== ce.shortcode);
              next.push(ce);
              next.sort((a, b) => a.shortcode.localeCompare(b.shortcode));
              return next;
            })
          }
          onDeleted={(sc) => setCustomEmoji((prev) => prev.filter((x) => x.shortcode !== sc))}
          onClose={() => setShowCustomEmoji(false)}
        />
      )}

      {forwardingMessage && api && (
        <ForwardMessageModal
          api={api}
          message={forwardingMessage}
          sourceChannel={channelsById[forwardingMessage.channel_id] ?? activeChannel ?? undefined}
          author={actorsById[forwardingMessage.author_id]}
          channels={channels}
          actors={actors}
          meId={me?.id}
          onForwarded={(targetChannel, posted) => {
            setMessagesByChannel((prev) => {
              const list = prev[targetChannel.id];
              if (!list || list.some((m) => m.id === posted.id)) return prev;
              return { ...prev, [targetChannel.id]: [...list, posted] };
            });
            const label =
              targetChannel.kind === "dm" || targetChannel.kind === "group_dm"
                ? targetChannel.name
                : `#${targetChannel.name}`;
            showToast(
              `Forwarded to ${label}`,
              targetChannel.id !== activeChannelId
                ? {
                    label: "View",
                    onClick: () => {
                      setCopyToast(null);
                      void jumpToMessage({
                        channelId: targetChannel.id,
                        messageId: posted.id,
                        seq: posted.seq,
                      });
                    },
                  }
                : undefined,
            );
          }}
          onClose={() => setForwardingMessage(null)}
        />
      )}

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

      {copyToast && (
        <div key={copyToast.id} className="copy-toast" role="status" aria-live="polite">
          <Check size={14} className="copy-toast-icon" />
          <span>{copyToast.message}</span>
          {copyToast.action && (
            <button
              type="button"
              className="copy-toast-action"
              onClick={copyToast.action.onClick}
            >
              {copyToast.action.label}
            </button>
          )}
        </div>
      )}

      {reminderToasts.length > 0 && (
        <div className="reminder-toast-stack" role="status" aria-live="polite">
          {reminderToasts.map((rem) => {
            const ch = rem.channel_id ? channelsById[rem.channel_id] : undefined;
            const chLabel = ch ? (ch.kind === "dm" || ch.kind === "group_dm" ? ch.name : `#${ch.name}`) : "";
            return (
              <div key={rem.id} className="reminder-toast">
                <div className="reminder-toast-icon">
                  <Bell size={16} />
                </div>
                <div className="reminder-toast-body">
                  <div className="reminder-toast-head">
                    <span className="reminder-toast-title">Reminder</span>
                    {chLabel && <span className="reminder-toast-channel">{chLabel}</span>}
                  </div>
                  <div className="reminder-toast-text">{rem.text}</div>
                  {ch && (
                    <button
                      type="button"
                      className="reminder-toast-link"
                      onClick={() => {
                        setMainView("channel");
                        setActiveChannelId(ch.id);
                        setOpenThreadId(null);
                        setReminderToasts((prev) => prev.filter((t) => t.id !== rem.id));
                      }}
                    >
                      Open {chLabel}
                    </button>
                  )}
                </div>
                <button
                  type="button"
                  className="icon-btn"
                  style={{ width: 22, height: 22 }}
                  title="Dismiss reminder"
                  onClick={() => setReminderToasts((prev) => prev.filter((t) => t.id !== rem.id))}
                >
                  <X size={13} />
                </button>
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
}

/** Shown when the session ends under us (sign-out elsewhere, back-channel logout, expiry). */
function SignedOutScreen() {
  const returnParam = encodeURIComponent(window.location.pathname || "/");
  return (
    <div className="auth-page">
      <div className="auth-card">
        <div className="brand-row">
          <AwenLogo size={34} />
          <h1 className="auth-title">You&apos;ve been signed out</h1>
        </div>
        <p className="auth-subtitle">
          Your session ended, maybe because you signed out in another app or tab. Sign in again to pick up where you left off.
        </p>
        <a className="btn btn-primary btn-full" href={`/auth/login?return=${returnParam}`} style={{ textDecoration: "none" }}>
          Sign in again
        </a>
      </div>
    </div>
  );
}
