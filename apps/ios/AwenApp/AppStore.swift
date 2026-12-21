import AuthenticationServices
import AwenKit
import Foundation
import Network
import Observation
import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum DetailDestination: Hashable {
    case channel
    case threads
    case activity
    case later
}

struct AcceptedSuggestionNotice: Identifiable, Hashable, Sendable {
    let id: String
    let channelId: String
    let threadRootId: String?
    let agentActorId: String
    let summary: String
    let acceptedAt: Int64
}

@Observable
@MainActor
final class AppStore {
    static let defaultServerURL = "https://chat.visioffice.app"

    var serverURLString: String = AppStore.defaultServerURL
    var isSignedIn = false
    var isBusy = false
    var errorMessage: String?
    var statusNotice: String?

    var me: Actor?
    var workspaces: [Workspace] = []
    var activeWorkspace: Workspace?
    var actors: [Actor] = []
    var channels: [Channel] = []
    var activeChannelId: String?
    var detailDestination: DetailDestination = .channel

    var messagesByChannel: [String: [Message]] = [:]
    var reactionsByMessage: [String: [Reaction]] = [:]
    var unreadByChannel: [String: Int] = [:]
    var activeJamByChannel: [String: Jam] = [:]
    /// The Jam this device is in. Setting it connects or hangs up the call, so the
    /// audio keeps running while you browse the app with the Jam sheet closed.
    var joinedJam: JamJoinResponse? {
        didSet {
            guard oldValue?.jam.id != joinedJam?.jam.id else { return }
            syncJamCall()
        }
    }
    /// The live audio/video connection, owned app-wide rather than by the sheet.
    let jamCall = LiveKitJamController()
    @ObservationIgnored private var jamCallTask: Task<Void, Never>?
    var jamTranscripts: [JamTranscript] = []
    var wsStatus: AwenSocketStatus = .disconnected
    var typingByChannel: [String: [String: String]] = [:]
    var typingByThread: [String: [String: String]] = [:]
    @ObservationIgnored private var typingExpiryTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastTypingSentAtByScope: [String: Date] = [:]

    // v0.2.0 / v0.3.0 parity state
    var onlineActorIDs: Set<String> = []
    var pausedAgentIDs: Set<String> = []
    var agentProfilesById: [String: AgentProfile] = [:]
    var draftsByChannel: [String: [AgentDraft]] = [:]
    var suggestionsByChannel: [String: [AgentSuggestion]] = [:]
    var acceptedSuggestionsByChannel: [String: [AcceptedSuggestionNotice]] = [:]
    var channelAutonomyByKey: [String: ChannelAutonomyResponse] = [:]
    var agentStatusesByKey: [String: AgentStatus] = [:]
    var threadRepliesByRoot: [String: [Message]] = [:]
    var inspectedAgent: Actor?
    var inspectedMember: Actor?
    @ObservationIgnored private var agentStatusExpiryTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var agentProfilePrefetchTask: Task<Void, Never>?
    @ObservationIgnored private var seenThreadReplyIds: Set<String> = []
    @ObservationIgnored private var seenAcceptedSuggestionIds: Set<String> = []
    @ObservationIgnored private var lastAPNsHexToken: String?
    @ObservationIgnored private var pendingPushRoute: (workspaceId: String?, channelId: String)?
    var starredChannelIDs: Set<String> = []
    var notifPrefsByChannel: [String: ChannelNotifLevel] = [:]
    var dndUntil: Int64 = 0
    var bookmarkedMessageIDs: Set<String> = []
    var bookmarks: [BookmarkItem] = []
    var activityItems: [ActivityItem] = []
    var threads: [ThreadSummary] = []
    var reminders: [Reminder] = []
    var scheduledMessages: [ScheduledMessage] = []
    var customEmoji: [CustomEmoji] = []
    var pinsByChannel: [String: [ChannelPin]] = [:]
    var channelPins: [ChannelPin] = []
    var channelMembers: [ChannelMemberInfo] = []
    var channelFiles: [Attachment] = []
    var hasMoreByChannel: [String: Bool] = [:]
    var hasMoreMessages = false
    var isLoadingOlderMessages = false
    var highlightedMessageID: String?
    var lightboxAttachment: Attachment?
    var forwardingMessage: Message?
    var editingMessage: Message?
    var openThreadRoot: Message?

    // Per-channel & per-thread drafts (#98)
    var composerDraftsByChannel: [String: String] = WorkspaceCacheStore.loadChannelDrafts()
    var threadDraftsByRoot: [String: String] = WorkspaceCacheStore.loadThreadDrafts()

    /// Computed draft bound to the active channel so switching channels preserves unsent text.
    var composerDraft: String {
        get {
            guard let cid = activeChannelId else { return "" }
            return composerDraftsByChannel[cid] ?? ""
        }
        set {
            guard let cid = activeChannelId else { return }
            if newValue.isEmpty {
                composerDraftsByChannel.removeValue(forKey: cid)
            } else {
                composerDraftsByChannel[cid] = newValue
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && !trimmed.hasPrefix("/") {
                    notifyTyping(channelId: cid)
                }
            }
            WorkspaceCacheStore.saveChannelDrafts(composerDraftsByChannel)
        }
    }

    func hasDraft(in channelId: String) -> Bool {
        guard let text = composerDraftsByChannel[channelId] else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func threadDraft(for rootId: String) -> String {
        threadDraftsByRoot[rootId] ?? ""
    }

    func setThreadDraft(_ text: String, for rootId: String) {
        if text.isEmpty {
            threadDraftsByRoot.removeValue(forKey: rootId)
        } else {
            threadDraftsByRoot[rootId] = text
        }
        WorkspaceCacheStore.saveThreadDrafts(threadDraftsByRoot)
    }

    // Unread divider message ID per channel (#98)
    var unreadDividerMessageIDByChannel: [String: String] = [:]

    // Offline cache, network reachability & outgoing send queue (#94)
    var isNetworkReachable = true
    var outgoingQueue: [QueuedOutgoingMessage] = WorkspaceCacheStore.loadOutgoingQueue()
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var isFlushingQueue = false

    // Navigation & sheet state
    var showQuickSwitcher = false
    var quickSwitcherDMsOnly = false
    var showSearch = false
    var showNewChannel = false
    var showShortcuts = false
    var showJamSheet = false
    var showChannelDetails = false
    var showGroupDMPicker = false
    var showStatusAndDND = false
    var showRemindersAndScheduled = false
    var sidebarVisibility: NavigationSplitViewVisibility = .automatic
    /// Which column a compact (iPhone) NavigationSplitView shows. Sidebar rows are
    /// plain Buttons rather than List(selection:), so the split view never pushes the
    /// detail column on its own; rows call `showDetail()` to do it.
    var compactColumn: NavigationSplitViewColumn = .sidebar

    // iPhone tab bar navigation (see PhoneTabView). Each tab keeps its own stack.
    var usesTabBar = false
    var phoneTab: PhoneTab = .home
    var homePath: [PhoneRoute] = []
    var dmsPath: [PhoneRoute] = []
    var activityPath: [PhoneRoute] = []

    /// Show the current `detailDestination` / `activeChannelId`: the detail column of
    /// the split view, or, on iPhone, a push onto the selected tab's stack.
    func showDetail() {
        compactColumn = .detail
        guard usesTabBar else { return }

        let route: PhoneRoute
        switch detailDestination {
        case .channel:
            guard let id = activeChannelId else { return }
            route = .channel(id)
        case .threads: route = .threads
        case .activity: route = .activity
        case .later: route = .later
        }

        if phoneTab == .search {
            // Search results open where that conversation lives.
            let isDM = channels.first(where: { $0.id == activeChannelId })?.isDM ?? false
            phoneTab = (detailDestination == .channel && isDM) ? .dms : .home
        }
        switch phoneTab {
        case .home: push(route, onto: &homePath)
        case .dms: push(route, onto: &dmsPath)
        case .activity: push(route, onto: &activityPath)
        case .search: break
        }
    }

    private func push(_ route: PhoneRoute, onto path: inout [PhoneRoute]) {
        if path.last != route { path.append(route) }
    }

    func resetPhoneNavigation() {
        homePath = []
        dmsPath = []
        activityPath = []
        phoneTab = .home
    }

    var unreadDMCount: Int {
        channels.filter(\.isDM).reduce(0) { $0 + (unreadByChannel[$1.id] ?? 0) }
    }

    private var client: AwenClient?
    private var socket: AwenSocket?
    private var storedSession: StoredSession?
    private var authAnchor = WebAuthAnchor()
    private var hasBooted = false

    var actorsById: [String: Actor] {
        Dictionary(uniqueKeysWithValues: actors.map { ($0.id, $0) })
    }

    var channelsById: [String: Channel] {
        Dictionary(uniqueKeysWithValues: channels.map { ($0.id, $0) })
    }

    var activeChannel: Channel? {
        guard let id = activeChannelId else { return nil }
        return channels.first { $0.id == id }
    }

    var activeMessages: [Message] {
        guard let id = activeChannelId else { return [] }
        return messagesByChannel[id] ?? []
    }

    var starredChannels: [Channel] {
        channels.filter { starredChannelIDs.contains($0.id) }
    }

    var nonStarredPublicPrivateChannels: [Channel] {
        channels.filter { !$0.isDM && !starredChannelIDs.contains($0.id) }
    }

    var nonStarredDMChannels: [Channel] {
        channels.filter { $0.isDM && !starredChannelIDs.contains($0.id) }
    }

    var dmChannels: [Channel] {
        let starred = channels.filter { $0.isDM && starredChannelIDs.contains($0.id) }
        let rest = channels.filter { $0.isDM && !starredChannelIDs.contains($0.id) }
        return starred + rest
    }

    var orderedChannels: [Channel] {
        starredChannels + nonStarredPublicPrivateChannels + nonStarredDMChannels
    }

    var unreadThreadsCount: Int {
        threads.filter(\.unread).count
    }

    var isDndActive: Bool {
        dndUntil > Int64(Date().timeIntervalSince1970)
    }

    func notificationLevel(for channelId: String) -> ChannelNotifLevel {
        notifPrefsByChannel[channelId] ?? .all
    }

    func isChannelStarred(_ channelId: String) -> Bool {
        starredChannelIDs.contains(channelId)
    }

    func isMessagePinned(_ messageId: String, in channelId: String) -> Bool {
        (pinsByChannel[channelId] ?? []).contains(where: { $0.messageId == messageId })
    }

    func isActorOnline(_ actorId: String) -> Bool {
        onlineActorIDs.contains(actorId)
    }

    func isAgentPaused(_ actorId: String) -> Bool {
        pausedAgentIDs.contains(actorId) || (agentProfilesById[actorId]?.enabled == false)
    }

    private func isAgentSuppressed(_ actorId: String) -> Bool {
        isAgentPaused(actorId) || actorsById[actorId]?.isRevoked == true
    }

    func canManageAgent(_ agent: Actor) -> Bool {
        guard agent.isAgent else { return false }
        if let meId = me?.id, agent.ownerActorId == meId {
            return true
        }
        let role = activeWorkspace?.role?.lowercased()
        return role == "owner" || role == "admin"
    }

    var canResolveDrafts: Bool {
        me.map { !$0.isAgent } ?? false
    }

    func pendingDrafts(in channelId: String, threadRootId: String? = nil, excludingThreadRootId: String? = nil) -> [AgentDraft] {
        let all = (draftsByChannel[channelId] ?? []).filter(\.isVisible)
        if let threadRootId {
            return all.filter { $0.normalizedThreadRootId == threadRootId }
        }
        if let excludingThreadRootId {
            return all.filter { $0.normalizedThreadRootId != excludingThreadRootId }
        }
        return all
    }

    func pendingSuggestions(in channelId: String, threadRootId: String? = nil, excludingThreadRootId: String? = nil) -> [AgentSuggestion] {
        let all = (suggestionsByChannel[channelId] ?? []).filter(\.isPending)
        if let threadRootId {
            return all.filter { $0.normalizedThreadRootId == threadRootId }
        }
        if let excludingThreadRootId {
            return all.filter { $0.normalizedThreadRootId != excludingThreadRootId }
        }
        return all
    }

    func acceptedSuggestions(in channelId: String, threadRootId: String? = nil, excludingThreadRootId: String? = nil) -> [AcceptedSuggestionNotice] {
        let all = acceptedSuggestionsByChannel[channelId] ?? []
        if let threadRootId {
            return all.filter { $0.threadRootId == threadRootId }
        }
        if let excludingThreadRootId {
            return all.filter { $0.threadRootId != excludingThreadRootId }
        }
        return all
    }

    func channelAutonomyKey(agentActorId: String, channelId: String) -> String {
        "\(agentActorId):\(channelId)"
    }

    func cachedChannelAutonomy(agentActorId: String, channelId: String) -> ChannelAutonomyResponse? {
        channelAutonomyByKey[channelAutonomyKey(agentActorId: agentActorId, channelId: channelId)]
    }

    func activeAgentStatuses(in channelId: String, threadRootId: String? = nil) -> [AgentStatus] {
        let now = Int64(Date().timeIntervalSince1970)
        return agentStatusesByKey.values
            .filter { st in
                st.channelId == channelId
                    && !st.isIdle
                    && !st.isExpired(nowUnix: now)
                    && !isAgentSuppressed(st.actorId)
                    && st.normalizedThreadRootId == threadRootId
            }
            .sorted {
                if $0.updatedAt != $1.updatedAt { return $0.updatedAt < $1.updatedAt }
                return $0.actorId < $1.actorId
            }
    }

    func isAgentWorking(_ actorId: String) -> Bool {
        guard !isAgentSuppressed(actorId) else { return false }
        let now = Int64(Date().timeIntervalSince1970)
        return agentStatusesByKey.values.contains { st in
            st.actorId == actorId && !st.isIdle && !st.isExpired(nowUnix: now)
        }
    }

    func inspectAgent(actorId: String) {
        if let actor = actorsById[actorId], actor.isAgent {
            inspectedAgent = actor
        }
    }

    func inspectActor(_ actor: Actor) {
        if actor.isAgent {
            inspectedAgent = actor
        } else {
            inspectedMember = actor
        }
    }

    func inspectActor(actorId: String) {
        if let actor = actorsById[actorId] {
            inspectActor(actor)
        }
    }

    func dmPeerActor(for channel: Channel) -> Actor? {
        guard channel.isDM, !channel.isGroupDM else { return nil }
        let peerIds = channel.dmPeerIds(excluding: me?.id)
        if let firstId = peerIds.first, let actor = actorsById[firstId] {
            return actor
        }
        return actors.first { $0.displayName == channel.name || $0.handle == channel.name }
    }

    func showNotice(_ message: String) {
        statusNotice = message
        Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if statusNotice == message {
                statusNotice = nil
            }
        }
    }

    // MARK: - Navigation Helpers

    func selectAdjacentChannel(delta: Int, unreadOnly: Bool = false) async {
        let list = orderedChannels
        guard !list.isEmpty else { return }
        let curIdx = list.firstIndex(where: { $0.id == activeChannelId }) ?? 0
        if unreadOnly {
            for step in 1 ... list.count {
                let idx = (curIdx + delta * step + list.count * 2) % list.count
                let candidate = list[idx]
                if (unreadByChannel[candidate.id] ?? 0) > 0 {
                    await selectChannel(candidate.id)
                    return
                }
            }
            return
        }
        let nextIdx = (curIdx + delta + list.count) % list.count
        await selectChannel(list[nextIdx].id)
    }

    func switchWorkspace(index: Int) async {
        guard index >= 0, index < workspaces.count else { return }
        let target = workspaces[index]
        guard target.id != activeWorkspace?.id else { return }
        await switchWorkspace(target)
    }

    func markActiveChannelRead() async {
        guard let cid = activeChannelId else { return }
        unreadByChannel.removeValue(forKey: cid)
        if let client, let lastSeq = messagesByChannel[cid]?.last?.seq, lastSeq > 0 {
            try? await client.markRead(channelId: cid, lastReadSeq: lastSeq)
        }
    }

    func markAllChannelsRead() async {
        let unreadIds = unreadByChannel.filter { $0.value > 0 }.map(\.key)
        unreadByChannel.removeAll()
        guard let client else { return }
        for cid in unreadIds {
            if let lastSeq = messagesByChannel[cid]?.last?.seq, lastSeq > 0 {
                try? await client.markRead(channelId: cid, lastReadSeq: lastSeq)
            }
        }
    }

    func toggleJamInActiveChannel() async {
        if joinedJam != nil || showJamSheet {
            joinedJam = nil
            showJamSheet = false
            return
        }
        await startOrJoinJam()
        if joinedJam != nil {
            showJamSheet = true
        }
    }

    func toggleSidebar() {
        sidebarVisibility = (sidebarVisibility == .detailOnly) ? .all : .detailOnly
    }

    // MARK: - Boot & Auth

    func bootIfNeeded() async {
        guard !hasBooted else { return }
        hasBooted = true
        startNetworkMonitor()
        if let saved = KeychainStore.load(), let url = URL(string: saved.serverURL) {
            self.storedSession = saved
            self.serverURLString = saved.serverURL
            self.client = AwenClient(baseURL: url, token: saved.deviceToken, workspaceId: saved.activeWorkspaceId)
            self.isSignedIn = true
            // Hydrate cached workspace & messages immediately for instant cold-start (#94)
            hydrateFromCache(workspaceId: saved.activeWorkspaceId)
            await loadWorkspace(workspaceId: saved.activeWorkspaceId)
        }
    }

    private func startNetworkMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "app.visioffice.awen.netmon", qos: .utility)
        monitor.pathUpdateHandler = { [weak self] path in
            let reachable = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasOffline = !self.isNetworkReachable
                self.isNetworkReachable = reachable
                if reachable && wasOffline && self.isSignedIn {
                    await self.flushOutgoingQueue()
                    if let wsId = self.activeWorkspace?.id, self.wsStatus == .disconnected {
                        await self.connectSocket(workspaceId: wsId, channelIds: self.channels.map(\.id))
                    }
                }
            }
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    private func hydrateFromCache(workspaceId: String?) {
        guard let snap = WorkspaceCacheStore.loadSnapshot(workspaceId: workspaceId) else { return }
        if activeWorkspace == nil || activeWorkspace?.id == snap.workspace.id {
            self.activeWorkspace = snap.workspace
            if !snap.workspaces.isEmpty { self.workspaces = snap.workspaces }
            if self.me == nil { self.me = snap.me }
            if self.actors.isEmpty { self.actors = snap.actors }
            if self.channels.isEmpty { self.channels = snap.channels }
            if self.starredChannelIDs.isEmpty { self.starredChannelIDs = Set(snap.starredChannelIDs) }
            if self.unreadByChannel.isEmpty { self.unreadByChannel = snap.unreadByChannel }
            if self.customEmoji.isEmpty { self.customEmoji = snap.customEmoji }
            if self.messagesByChannel.isEmpty {
                self.messagesByChannel = snap.messagesByChannel
                for (_, msgs) in snap.messagesByChannel {
                    for m in msgs {
                        if let rx = m.reactions { reactionsByMessage[m.id] = rx }
                    }
                }
            }
            if activeChannelId == nil,
               let first = snap.channels.first(where: { $0.name == "general" }) ?? snap.channels.first {
                activeChannelId = first.id
            }
        }
    }

    private func persistWorkspaceSnapshot() {
        guard let ws = activeWorkspace, isSignedIn else { return }
        WorkspaceCacheStore.saveSnapshot(
            workspace: ws,
            workspaces: workspaces,
            me: me,
            actors: actors,
            channels: channels,
            starredChannelIDs: starredChannelIDs,
            unreadByChannel: unreadByChannel,
            customEmoji: customEmoji,
            messagesByChannel: messagesByChannel
        )
    }

    func startOIDCSignIn() async {
        errorMessage = nil
        guard let baseURL = URL(string: serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let loginURL = AwenClient.nativeLoginURL(baseURL: baseURL) else {
            errorMessage = "Enter a valid server URL."
            return
        }

        isBusy = true
        defer { isBusy = false }

        do {
            let callbackURL: URL = try await withCheckedThrowingContinuation { cont in
                let session = ASWebAuthenticationSession(url: loginURL, callbackURLScheme: "awen") { url, err in
                    if let err {
                        cont.resume(throwing: err)
                    } else if let url {
                        cont.resume(returning: url)
                    } else {
                        cont.resume(throwing: AwenAPIError.invalidURL)
                    }
                }
                session.presentationContextProvider = authAnchor
                session.prefersEphemeralWebBrowserSession = false
                session.start()
            }
            await handleCallbackURL(callbackURL)
        } catch {
            if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                errorMessage = error.localizedDescription
            }
        }
    }

    func signInWithToken(token: String) async {
        errorMessage = nil
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty,
              let baseURL = URL(string: serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            errorMessage = "Server URL and token are required."
            return
        }
        isBusy = true
        defer { isBusy = false }

        let session = StoredSession(serverURL: baseURL.absoluteString, deviceToken: cleanToken)
        KeychainStore.save(session)
        self.storedSession = session
        self.client = AwenClient(baseURL: baseURL, token: cleanToken)
        self.isSignedIn = true
        await loadWorkspace(workspaceId: nil)
    }

    func handleCallbackURL(_ url: URL) async {
        guard url.scheme == "awen",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let code = comps.queryItems?.first(where: { $0.name == "code" })?.value,
              !code.isEmpty,
              let baseURL = URL(string: serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return
        }

        isBusy = true
        defer { isBusy = false }

        do {
            let tempClient = AwenClient(baseURL: baseURL, token: "")
            let deviceLabel: String
            let platformName: String
            #if os(iOS)
            deviceLabel = UIDevice.current.name
            platformName = "ios"
            #elseif os(macOS)
            deviceLabel = Host.current().localizedName ?? "Mac"
            platformName = "macos"
            #else
            deviceLabel = "Apple Device"
            platformName = "ios"
            #endif
            let exchanged = try await tempClient.exchangeNativeCode(
                code: code,
                platform: platformName,
                label: deviceLabel
            )
            let initialWs = exchanged.workspaces.first?.id
            let saved = StoredSession(
                serverURL: baseURL.absoluteString,
                deviceToken: exchanged.deviceToken,
                deviceTokenId: exchanged.deviceTokenId,
                activeWorkspaceId: initialWs
            )
            KeychainStore.save(saved)
            self.storedSession = saved
            self.workspaces = exchanged.workspaces
            self.client = AwenClient(baseURL: baseURL, token: exchanged.deviceToken, workspaceId: initialWs)
            self.isSignedIn = true
            await loadWorkspace(workspaceId: initialWs)
            requestPushNotifications()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func switchWorkspace(_ workspace: Workspace) async {
        guard let client else { return }
        client.workspaceId = workspace.id
        if let saved = storedSession {
            let updated = StoredSession(
                serverURL: saved.serverURL,
                deviceToken: saved.deviceToken,
                deviceTokenId: saved.deviceTokenId,
                activeWorkspaceId: workspace.id
            )
            KeychainStore.save(updated)
            storedSession = updated
        }
        joinedJam = nil
        activeChannelId = nil
        detailDestination = .channel
        resetPhoneNavigation()
        pinsByChannel = [:]
        channelPins = []
        channelMembers = []
        channelFiles = []
        agentProfilePrefetchTask?.cancel()
        agentProfilePrefetchTask = nil
        pausedAgentIDs = []
        agentProfilesById = [:]
        draftsByChannel = [:]
        suggestionsByChannel = [:]
        acceptedSuggestionsByChannel = [:]
        seenAcceptedSuggestionIds = []
        channelAutonomyByKey = [:]
        clearAllAgentStatuses()
        threadRepliesByRoot = [:]
        seenThreadReplyIds = []
        inspectedAgent = nil
        inspectedMember = nil
        unreadDividerMessageIDByChannel = [:]
        hydrateFromCache(workspaceId: workspace.id)
        await loadWorkspace(workspaceId: workspace.id)
    }

    func loadWorkspace(workspaceId: String?) async {
        guard let client else { return }
        do {
            let meRes = try await client.getMe(workspaceId: workspaceId)
            self.me = meRes.actor
            self.dndUntil = meRes.actor.dndUntil ?? 0
            self.activeWorkspace = meRes.workspace
            if let wsList = meRes.workspaces, !wsList.isEmpty {
                self.workspaces = wsList
            } else {
                self.workspaces = [meRes.workspace]
            }
            let wsId = meRes.workspace.id
            client.workspaceId = wsId

            async let actorsReq = client.listActors(workspaceId: wsId)
            async let channelsReq = client.listChannels(workspaceId: wsId)
            async let presenceReq = try? client.getPresence(workspaceId: wsId)
            async let starsReq = try? client.listStars(workspaceId: wsId)
            async let notifReq = try? client.getNotificationPrefs(workspaceId: wsId)
            async let bookmarksReq = try? client.listBookmarks(workspaceId: wsId)
            async let remindersReq = try? client.listReminders(workspaceId: wsId)
            async let scheduledReq = try? client.listScheduledMessages(workspaceId: wsId)
            async let emojiReq = try? client.listEmoji(workspaceId: wsId)
            async let threadsReq = try? client.listThreads(workspaceId: wsId)
            async let activityReq = try? client.listActivity(workspaceId: wsId)

            let (loadedActors, loadedChannels) = try await (actorsReq, channelsReq)
            self.actors = loadedActors
            self.channels = loadedChannels.sorted { $0.name < $1.name }

            let (presence, stars, notifs, loadedBookmarks, loadedReminders, loadedScheduled, loadedEmoji, loadedThreads, loadedActivity) = await (
                presenceReq,
                starsReq,
                notifReq,
                bookmarksReq,
                remindersReq,
                scheduledReq,
                emojiReq,
                threadsReq,
                activityReq
            )

            var online = Set(presence?.onlineActorIds ?? [])
            online.insert(meRes.actor.id)
            self.onlineActorIDs = online
            syncPausedAgents(Set(presence?.pausedAgentIds ?? []))

            agentProfilePrefetchTask?.cancel()
            agentProfilePrefetchTask = Task { [weak self] in
                await self?.prefetchAgentProfiles(for: loadedActors, workspaceId: wsId)
            }

            self.starredChannelIDs = Set(stars ?? [])

            if let notifs {
                self.dndUntil = notifs.dndUntil
                self.notifPrefsByChannel = Dictionary(uniqueKeysWithValues: notifs.channels.map { ($0.channelId, $0.level) })
            } else {
                self.notifPrefsByChannel = [:]
            }

            if let loadedBookmarks {
                self.bookmarks = loadedBookmarks
                self.bookmarkedMessageIDs = Set(loadedBookmarks.map(\.messageId))
            } else {
                self.bookmarks = []
                self.bookmarkedMessageIDs = []
            }

            self.reminders = (loadedReminders ?? []).sorted { $0.remindAt < $1.remindAt }
            self.scheduledMessages = (loadedScheduled ?? []).sorted { $0.sendAt < $1.sendAt }
            self.customEmoji = (loadedEmoji ?? []).sorted { $0.shortcode < $1.shortcode }
            self.threads = loadedThreads ?? []
            self.activityItems = loadedActivity ?? []

            var unread: [String: Int] = [:]
            for ch in loadedChannels {
                if let u = ch.unreadCount, u > 0 { unread[ch.id] = u }
            }
            self.unreadByChannel = unread
            syncAppBadgeCount()

            if let pending = pendingPushRoute,
               pending.workspaceId == nil || pending.workspaceId == wsId,
               loadedChannels.contains(where: { $0.id == pending.channelId }) {
                pendingPushRoute = nil
                await selectChannel(pending.channelId, navigate: true)
            } else if let first = loadedChannels.first(where: { $0.name == "general" }) ?? loadedChannels.first {
                await selectChannel(first.id, navigate: !usesTabBar)
            }

            await connectSocket(workspaceId: wsId, channelIds: loadedChannels.map(\.id))
            persistWorkspaceSnapshot()
            await flushOutgoingQueue()
            requestPushNotifications()
            if let token = lastAPNsHexToken {
                await registerAPNsToken(token)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Channel Selection, Scrollback & Jump-to-Message

    /// - Parameter navigate: false when the channel's screen is already on screen
    ///   (e.g. a tab re-selecting the channel it shows), so nothing is pushed.
    func selectChannel(_ channelId: String, navigate: Bool = true) async {
        detailDestination = .channel
        if activeChannelId != channelId {
            channelMembers = []
            channelFiles = []
        }
        let previousUnread = unreadByChannel[channelId] ?? 0
        activeChannelId = channelId
        if navigate { showDetail() }
        highlightedMessageID = nil
        unreadByChannel.removeValue(forKey: channelId)
        syncAppBadgeCount()
        channelPins = pinsByChannel[channelId] ?? []
        hasMoreMessages = hasMoreByChannel[channelId] ?? false

        guard let client else { return }
        do {
            async let msgsReq = client.listMessages(channelId: channelId, limit: 100)
            async let jamReq = client.getActiveJam(channelId: channelId)
            async let pinsReq = try? client.listChannelPins(channelId: channelId)
            async let draftsReq = try? client.listChannelDrafts(channelId: channelId)
            async let suggestionsReq = try? client.listChannelSuggestions(channelId: channelId)
            async let statusesReq = try? client.listChannelAgentStatuses(channelId: channelId)
            let (msgResp, jamRes, pins, drafts, suggestions, statuses) = try await (msgsReq, jamReq, pinsReq, draftsReq, suggestionsReq, statusesReq)
            messagesByChannel[channelId] = msgResp.messages
            if previousUnread > 0, !msgResp.messages.isEmpty {
                let firstUnreadIdx = max(0, msgResp.messages.count - previousUnread)
                unreadDividerMessageIDByChannel[channelId] = msgResp.messages[firstUnreadIdx].id
            } else if previousUnread == 0 {
                unreadDividerMessageIDByChannel.removeValue(forKey: channelId)
            }
            hasMoreByChannel[channelId] = msgResp.hasMore
            if activeChannelId == channelId {
                hasMoreMessages = msgResp.hasMore
            }
            for m in msgResp.messages {
                if let rx = m.reactions { reactionsByMessage[m.id] = rx }
            }
            activeJamByChannel[channelId] = jamRes.active ? jamRes.jam : nil
            if let pins {
                pinsByChannel[channelId] = pins
                if activeChannelId == channelId {
                    channelPins = pins
                }
            }
            if let drafts {
                draftsByChannel[channelId] = drafts.filter(\.isVisible).sorted {
                    if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                    return $0.id < $1.id
                }
            }
            if let suggestions {
                suggestionsByChannel[channelId] = suggestions.filter(\.isPending).sorted {
                    if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                    return $0.id < $1.id
                }
            }
            if let statuses {
                replaceChannelAgentStatuses(channelId: channelId, statuses: statuses)
            }
            if let lastSeq = msgResp.messages.last?.seq, lastSeq > 0 {
                try? await client.markRead(channelId: channelId, lastReadSeq: lastSeq)
            }
            persistWorkspaceSnapshot()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func loadOlderMessages() async {
        guard let client,
              let channelId = activeChannelId,
              !isLoadingOlderMessages,
              hasMoreMessages,
              let oldestSeq = messagesByChannel[channelId]?.first?.seq,
              oldestSeq > 1 else {
            return
        }

        isLoadingOlderMessages = true
        defer { isLoadingOlderMessages = false }

        do {
            let resp = try await client.listMessages(channelId: channelId, beforeSeq: oldestSeq, limit: 50)
            let existing = messagesByChannel[channelId] ?? []
            var seen = Set(existing.map(\.id))
            var merged: [Message] = []
            for m in resp.messages where seen.insert(m.id).inserted {
                merged.append(m)
                if let rx = m.reactions { reactionsByMessage[m.id] = rx }
            }
            merged.append(contentsOf: existing)
            merged.sort { $0.seq < $1.seq }
            messagesByChannel[channelId] = merged
            hasMoreByChannel[channelId] = resp.hasMore
            if activeChannelId == channelId {
                hasMoreMessages = resp.hasMore
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func jumpToMessage(channelId: String, seq: Int64?, messageId: String) async {
        detailDestination = .channel
        if activeChannelId != channelId {
            channelMembers = []
            channelFiles = []
        }
        activeChannelId = channelId
        showDetail()
        unreadByChannel.removeValue(forKey: channelId)
        guard let client else { return }

        do {
            let msgResp: MessageListResponse
            if let seq, seq > 0 {
                msgResp = try await client.listMessages(channelId: channelId, aroundSeq: seq, limit: 60)
            } else {
                msgResp = try await client.listMessages(channelId: channelId, limit: 100)
            }
            messagesByChannel[channelId] = msgResp.messages
            hasMoreByChannel[channelId] = msgResp.hasMore
            if activeChannelId == channelId {
                hasMoreMessages = msgResp.hasMore
            }
            for m in msgResp.messages {
                if let rx = m.reactions { reactionsByMessage[m.id] = rx }
            }
            if let pins = try? await client.listChannelPins(channelId: channelId) {
                pinsByChannel[channelId] = pins
                if activeChannelId == channelId {
                    channelPins = pins
                }
            }
            if let jamRes = try? await client.getActiveJam(channelId: channelId) {
                activeJamByChannel[channelId] = jamRes.active ? jamRes.jam : nil
            }
            highlightedMessageID = messageId
            Task {
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                if highlightedMessageID == messageId {
                    highlightedMessageID = nil
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Messaging, Quoting, Forwarding & Slash Commands

    func sendMessage(text: String, attachmentIds: [String] = []) async {
        guard let client, let channelId = activeChannelId else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachmentIds.isEmpty else { return }

        if trimmed.hasPrefix("/") && attachmentIds.isEmpty {
            if await handleSlashCommand(trimmed) { return }
        }

        unreadDividerMessageIDByChannel.removeValue(forKey: channelId)

        if !isNetworkReachable {
            enqueueOutgoing(channelId: channelId, threadRootId: nil, alsoSendToChannel: false, body: trimmed, attachmentIds: attachmentIds, failed: false, error: nil)
            return
        }

        do {
            let created = try await client.postMessage(channelId: channelId, body: trimmed, attachmentIds: attachmentIds)
            appendMessage(created)
            persistWorkspaceSnapshot()
        } catch {
            if error is URLError || !isNetworkReachable {
                enqueueOutgoing(channelId: channelId, threadRootId: nil, alsoSendToChannel: false, body: trimmed, attachmentIds: attachmentIds, failed: isNetworkReachable, error: error.localizedDescription)
            } else {
                errorMessage = error.localizedDescription
            }
        }
    }

    func queuedMessages(in channelId: String, threadRootId: String? = nil) -> [QueuedOutgoingMessage] {
        outgoingQueue.filter { $0.channelId == channelId && $0.threadRootId == threadRootId }
    }

    private func enqueueOutgoing(
        channelId: String,
        threadRootId: String?,
        alsoSendToChannel: Bool,
        internalNote: Bool = false,
        body: String,
        attachmentIds: [String],
        failed: Bool,
        error: String?
    ) {
        let wsId = activeWorkspace?.id ?? storedSession?.activeWorkspaceId ?? ""
        let item = QueuedOutgoingMessage(
            id: UUID().uuidString,
            workspaceId: wsId,
            channelId: channelId,
            threadRootId: threadRootId,
            alsoSendToChannel: internalNote ? false : alsoSendToChannel,
            internalNote: internalNote ? true : nil,
            body: body,
            attachmentIds: attachmentIds,
            createdAt: Int64(Date().timeIntervalSince1970),
            isFailed: failed,
            lastError: error
        )
        outgoingQueue.append(item)
        WorkspaceCacheStore.saveOutgoingQueue(outgoingQueue)
    }

    func flushOutgoingQueue() async {
        guard let client, isSignedIn, isNetworkReachable, !isFlushingQueue, !outgoingQueue.isEmpty else { return }
        isFlushingQueue = true
        defer { isFlushingQueue = false }

        let snapshot = outgoingQueue
        for item in snapshot where !item.isFailed {
            await deliverQueuedMessage(item, client: client)
        }
    }

    func retryQueuedMessage(_ id: String) async {
        guard let client, let idx = outgoingQueue.firstIndex(where: { $0.id == id }) else { return }
        outgoingQueue[idx].isFailed = false
        outgoingQueue[idx].lastError = nil
        let item = outgoingQueue[idx]
        WorkspaceCacheStore.saveOutgoingQueue(outgoingQueue)
        await deliverQueuedMessage(item, client: client)
    }

    func deleteQueuedMessage(_ id: String) {
        outgoingQueue.removeAll { $0.id == id }
        WorkspaceCacheStore.saveOutgoingQueue(outgoingQueue)
    }

    private func deliverQueuedMessage(_ item: QueuedOutgoingMessage, client: AwenClient) async {
        do {
            let isInternal = item.internalNote == true
            let created = try await client.postMessage(
                channelId: item.channelId,
                body: item.body,
                threadRootId: item.threadRootId ?? "",
                alsoSendToChannel: isInternal ? false : item.alsoSendToChannel,
                internalNote: isInternal,
                attachmentIds: item.attachmentIds
            )
            outgoingQueue.removeAll { $0.id == item.id }
            WorkspaceCacheStore.saveOutgoingQueue(outgoingQueue)
            if let rootId = item.threadRootId, !rootId.isEmpty {
                appendThreadReply(created, rootId: rootId)
                if item.alsoSendToChannel && !isInternal {
                    appendMessage(created)
                }
            } else {
                appendMessage(created)
            }
            persistWorkspaceSnapshot()
        } catch {
            if let idx = outgoingQueue.firstIndex(where: { $0.id == item.id }) {
                if error is URLError && !isNetworkReachable {
                    outgoingQueue[idx].isFailed = false
                    outgoingQueue[idx].lastError = nil
                } else {
                    outgoingQueue[idx].isFailed = true
                    outgoingQueue[idx].lastError = error.localizedDescription
                }
                WorkspaceCacheStore.saveOutgoingQueue(outgoingQueue)
            }
        }
    }

    private func handleSlashCommand(_ raw: String) async -> Bool {
        guard let command = SlashCommandParser.parse(raw),
              let client,
              let activeChannel,
              activeWorkspace != nil else {
            return false
        }

        switch command {
        case let .status(emoji, text):
            await updateStatus(text: text, emoji: emoji)
            return true
        case let .dnd(minutes):
            if let minutes {
                await setDnd(minutes: minutes)
            } else {
                await setDndUntil(0)
            }
            return true
        case let .remind(remindAt, text):
            await createReminder(channelId: activeChannel.id, text: text, remindAt: remindAt)
            return true
        case .remindList:
            await refreshRemindersAndScheduled()
            showRemindersAndScheduled = true
            return true
        case let .dm(handles):
            let matchedIds = handles.compactMap { handle -> String? in
                actors.first(where: { $0.handle.lowercased() == handle && !$0.isRevoked && $0.id != me?.id })?.id
            }
            if matchedIds.isEmpty {
                showNotice("No matching workspace member found for \(handles.map { "@\($0)" }.joined(separator: ", ")).")
            } else {
                await openDM(with: matchedIds)
            }
            return true
        case let .shrug(text):
            let body = text.isEmpty ? "¯\\_(ツ)_/¯" : "\(text) ¯\\_(ツ)_/¯"
            if let msg = try? await client.postMessage(channelId: activeChannel.id, body: body) {
                appendMessage(msg)
            }
            return true
        case let .me(action):
            if let msg = try? await client.postMessage(channelId: activeChannel.id, body: "*\(action)*") {
                appendMessage(msg)
            }
            return true
        case let .topic(nextTopic):
            if let updated = try? await client.updateChannel(channelId: activeChannel.id, topic: nextTopic) {
                channels = channels.map { $0.id == updated.id ? updated : $0 }
                showNotice(nextTopic.isEmpty ? "Cleared topic." : "Updated topic.")
            }
            return true
        case let .jam(title):
            await startOrJoinJam(title: title)
            if joinedJam != nil {
                showJamSheet = true
            }
            return true
        case .mute:
            await setChannelNotificationLevel(channelId: activeChannel.id, level: .muted)
            showNotice("Muted #\(activeChannel.name).")
            return true
        case .unmute:
            await setChannelNotificationLevel(channelId: activeChannel.id, level: .all)
            showNotice("Unmuted #\(activeChannel.name).")
            return true
        case let .invalid(usage):
            showNotice(usage)
            return true
        }
    }

    func editMessage(_ message: Message, newBody: String) async {
        guard let client else { return }
        let trimmed = newBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let updated = try await client.editMessage(messageId: message.id, body: trimmed)
            messagesByChannel[updated.channelId] = (messagesByChannel[updated.channelId] ?? []).map {
                $0.id == updated.id ? updated : $0
            }
            editingMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteMessage(_ message: Message) async {
        guard let client else { return }
        do {
            try await client.deleteMessage(messageId: message.id)
            messagesByChannel[message.channelId]?.removeAll { $0.id == message.id }
            bookmarks.removeAll { $0.messageId == message.id }
            bookmarkedMessageIDs.remove(message.id)
            if var pins = pinsByChannel[message.channelId] {
                pins.removeAll { $0.messageId == message.id }
                pinsByChannel[message.channelId] = pins
                if activeChannelId == message.channelId {
                    channelPins = pins
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func quoteReply(message: Message) {
        let authorName = actorsById[message.authorId]?.displayName ?? message.authorId
        let quotedLines = message.body
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> \($0)" }
            .joined(separator: "\n")
        let quoteBlock = "> **\(authorName)**:\n\(quotedLines)\n\n"
        if composerDraft.isEmpty {
            composerDraft = quoteBlock
        } else {
            composerDraft = "\(quoteBlock)\(composerDraft)"
        }
    }

    func forwardMessage(_ message: Message, toChannelId: String, note: String = "") async {
        guard let client else { return }
        let sourceChannel = channelsById[message.channelId]
        let sourceLabel = sourceChannel.map { $0.isDM ? $0.name : "#\($0.name)" } ?? "channel"
        let authorName = actorsById[message.authorId]?.displayName ?? message.authorId
        let quoted = message.body
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> \($0)" }
            .joined(separator: "\n")
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        var bodyParts: [String] = []
        if !trimmedNote.isEmpty {
            bodyParts.append(trimmedNote)
        }
        bodyParts.append("_Forwarded from **\(authorName)** in \(sourceLabel)_:\n\(quoted)")
        let payload = bodyParts.joined(separator: "\n\n")

        do {
            let posted = try await client.postMessage(channelId: toChannelId, body: payload)
            appendMessage(posted)
            forwardingMessage = nil
            let destLabel = channelsById[toChannelId].map { $0.isDM ? $0.name : "#\($0.name)" } ?? "channel"
            showNotice("Forwarded to \(destLabel).")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func copyMessageLink(_ message: Message) {
        guard let client,
              let ws = activeWorkspace,
              let ch = channelsById[message.channelId] else {
            return
        }
        let permalink = client.messagePermalink(workspaceSlug: ws.slug, channelName: ch.name, messageId: message.id)
        #if os(iOS)
        UIPasteboard.general.string = permalink
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(permalink, forType: .string)
        #endif
        showNotice("Message link copied.")
    }

    func dismissUnfurls(messageId: String, channelId: String) async {
        guard let client else { return }
        do {
            try await client.dismissUnfurls(messageId: messageId)
            applyUnfurlUpdate(channelId: channelId, messageId: messageId, unfurls: [])
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Status, DND, Stars & Notification Preferences

    func updateStatus(text: String, emoji: String) async {
        guard let client, let ws = activeWorkspace else { return }
        do {
            let updated = try await client.updateMyStatus(statusText: text, statusEmoji: emoji, workspaceId: ws.id)
            me = updated
            actors = actors.map { $0.id == updated.id ? updated : $0 }
            let formatted = updated.formattedStatus
            showNotice(formatted.isEmpty ? "Status cleared." : "Status set: \(formatted)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setDnd(minutes: Int) async {
        guard let client, let ws = activeWorkspace else { return }
        do {
            let updated = try await client.setDnd(minutes: minutes, workspaceId: ws.id)
            me = updated
            dndUntil = updated.dndUntil ?? 0
            actors = actors.map { $0.id == updated.id ? updated : $0 }
            showNotice("Do Not Disturb enabled for \(minutes)m.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setDndUntil(_ timestamp: Int64) async {
        guard let client, let ws = activeWorkspace else { return }
        do {
            let updated = try await client.setDnd(dndUntil: timestamp, workspaceId: ws.id)
            me = updated
            dndUntil = updated.dndUntil ?? 0
            actors = actors.map { $0.id == updated.id ? updated : $0 }
            showNotice(dndUntil > 0 ? "Do Not Disturb enabled." : "Do Not Disturb turned off.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func toggleStar(channelId: String) async {
        guard let client, let ws = activeWorkspace else { return }
        let currentlyStarred = starredChannelIDs.contains(channelId)
        do {
            if currentlyStarred {
                _ = try await client.unstarChannel(channelId: channelId, workspaceId: ws.id)
                starredChannelIDs.remove(channelId)
            } else {
                _ = try await client.starChannel(channelId: channelId, workspaceId: ws.id)
                starredChannelIDs.insert(channelId)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setChannelNotificationLevel(channelId: String, level: ChannelNotifLevel) async {
        guard let client else { return }
        do {
            let pref = try await client.setChannelNotificationLevel(channelId: channelId, level: level)
            notifPrefsByChannel[pref.channelId] = pref.level
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Channel Details (Pins, Members, Files)

    func loadChannelDetails(channelId: String) async {
        guard let client else { return }
        async let pinsReq = try? client.listChannelPins(channelId: channelId)
        async let membersReq = try? client.listChannelMembers(channelId: channelId)
        async let filesReq = try? client.listChannelFiles(channelId: channelId)
        let (pins, members, files) = await (pinsReq, membersReq, filesReq)
        if let pins {
            pinsByChannel[channelId] = pins
            if activeChannelId == channelId {
                channelPins = pins
            }
        }
        if let members, activeChannelId == channelId {
            channelMembers = members
        }
        if let files, activeChannelId == channelId {
            channelFiles = files
        }
    }

    func togglePin(message: Message) async {
        guard let client else { return }
        let pinned = isMessagePinned(message.id, in: message.channelId)
        do {
            if pinned {
                try await client.unpinMessage(channelId: message.channelId, messageId: message.id)
                var list = pinsByChannel[message.channelId] ?? []
                list.removeAll { $0.messageId == message.id }
                pinsByChannel[message.channelId] = list
                if activeChannelId == message.channelId { channelPins = list }
                showNotice("Message unpinned.")
            } else {
                let pin = try await client.pinMessage(channelId: message.channelId, messageId: message.id)
                var list = (pinsByChannel[message.channelId] ?? []).filter { $0.messageId != pin.messageId }
                list.insert(pin, at: 0)
                pinsByChannel[message.channelId] = list
                if activeChannelId == message.channelId { channelPins = list }
                showNotice("Message pinned.")
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Live Syncs arrive over the socket once connected, but Syncs that were already
    /// running at launch are only known for channels that have been opened. Check
    /// channels (including DMs) with bounded concurrency so Home's "Syncs live" count is accurate.
    func refreshActiveJams() async {
        guard let client else { return }
        let wsId = activeWorkspace?.id
        let ids = channels.filter { $0.archivedAt == nil }.prefix(60).map(\.id)
        let maxConcurrent = 6
        await withTaskGroup(of: (String, ActiveJamResponse?).self) { group in
            var iterator = ids.makeIterator()
            for _ in 0 ..< maxConcurrent {
                guard let id = iterator.next() else { break }
                group.addTask {
                    let res = try? await client.getActiveJam(channelId: id)
                    return (id, res)
                }
            }
            for await (id, res) in group {
                if activeWorkspace?.id == wsId, let res {
                    activeJamByChannel[id] = res.active ? res.jam : nil
                }
                if let nextId = iterator.next() {
                    group.addTask {
                        let nextRes = try? await client.getActiveJam(channelId: nextId)
                        return (nextId, nextRes)
                    }
                }
            }
        }
    }

    var liveJams: [(channel: Channel, jam: Jam)] {
        channels.compactMap { ch in activeJamByChannel[ch.id].map { (ch, $0) } }
    }

    func setChannelTopic(channelId: String, topic: String) async {
        guard let client else { return }
        do {
            let updated = try await client.updateChannel(channelId: channelId, topic: topic)
            channels = channels.map { $0.id == updated.id ? updated : $0 }
            showNotice(topic.isEmpty ? "Cleared topic." : "Updated topic.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func addChannelMember(channelId: String, actorId: String, role: String = "member") async -> Bool {
        guard let client else { return false }
        do {
            try await client.addChannelMember(channelId: channelId, actorId: actorId, role: role)
            await loadChannelDetails(channelId: channelId)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func removeChannelMember(channelId: String, actorId: String) async {
        guard let client else { return }
        do {
            try await client.removeChannelMember(channelId: channelId, actorId: actorId)
            await loadChannelDetails(channelId: channelId)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Threads, Activity, Later Bookmarks

    func loadThreads() async {
        guard let client, let ws = activeWorkspace else { return }
        if let list = try? await client.listThreads(workspaceId: ws.id) {
            threads = list
        }
    }

    func loadActivity() async {
        guard let client, let ws = activeWorkspace else { return }
        if let list = try? await client.listActivity(workspaceId: ws.id) {
            activityItems = list
        }
    }

    func loadBookmarks() async {
        guard let client, let ws = activeWorkspace else { return }
        if let list = try? await client.listBookmarks(workspaceId: ws.id) {
            bookmarks = list
            bookmarkedMessageIDs = Set(list.map(\.messageId))
        }
    }

    func toggleBookmark(message: Message) async {
        guard let client, let ws = activeWorkspace else { return }
        let saved = bookmarkedMessageIDs.contains(message.id)
        do {
            if saved {
                try await client.removeBookmark(messageId: message.id, workspaceId: ws.id)
                bookmarkedMessageIDs.remove(message.id)
                bookmarks.removeAll { $0.messageId == message.id }
                showNotice("Removed from Later.")
            } else {
                let item = try await client.addBookmark(messageId: message.id, workspaceId: ws.id)
                bookmarkedMessageIDs.insert(item.messageId)
                bookmarks.removeAll { $0.messageId == item.messageId }
                bookmarks.insert(item, at: 0)
                showNotice("Saved for Later.")
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeBookmark(messageId: String) async {
        guard let client, let ws = activeWorkspace else { return }
        do {
            try await client.removeBookmark(messageId: messageId, workspaceId: ws.id)
            bookmarkedMessageIDs.remove(messageId)
            bookmarks.removeAll { $0.messageId == messageId }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Reminders & Scheduled Messages

    func refreshRemindersAndScheduled() async {
        guard let client, let ws = activeWorkspace else { return }
        async let remReq = try? client.listReminders(workspaceId: ws.id)
        async let schedReq = try? client.listScheduledMessages(workspaceId: ws.id)
        let (rems, scheds) = await (remReq, schedReq)
        if let rems { reminders = rems.sorted { $0.remindAt < $1.remindAt } }
        if let scheds { scheduledMessages = scheds.sorted { $0.sendAt < $1.sendAt } }
    }

    func createReminder(channelId: String, text: String, remindAt: Int64) async {
        guard let client, let ws = activeWorkspace else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let created = try await client.createReminder(
                channelId: channelId,
                text: trimmed,
                remindAt: remindAt,
                workspaceId: ws.id
            )
            reminders.removeAll { $0.id == created.id }
            reminders.append(created)
            reminders.sort { $0.remindAt < $1.remindAt }
            showNotice("Reminder scheduled.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteReminder(id: String) async {
        guard let client, let ws = activeWorkspace else { return }
        do {
            try await client.deleteReminder(reminderId: id, workspaceId: ws.id)
            reminders.removeAll { $0.id == id }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func scheduleMessage(channelId: String, body: String, sendAt: Int64, threadRootId: String = "") async {
        guard let client else { return }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let created = try await client.scheduleMessage(
                channelId: channelId,
                body: trimmed,
                sendAt: sendAt,
                threadRootId: threadRootId
            )
            scheduledMessages.removeAll { $0.id == created.id }
            scheduledMessages.append(created)
            scheduledMessages.sort { $0.sendAt < $1.sendAt }
            showNotice("Message scheduled.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func cancelScheduledMessage(id: String) async {
        guard let client, let ws = activeWorkspace else { return }
        do {
            try await client.cancelScheduledMessage(scheduledId: id, workspaceId: ws.id)
            scheduledMessages.removeAll { $0.id == id }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Uploads, Reactions, DMs, Channels, Threads, Search, Jams

    func uploadPhotoData(_ data: Data, filename: String = "photo.jpg", mimeType: String = "image/jpeg") async -> Attachment? {
        await uploadAttachment(channelId: activeChannelId, data: data, filename: filename, mimeType: mimeType)
    }

    func uploadAttachment(
        channelId: String?,
        data: Data,
        filename: String,
        mimeType: String
    ) async -> Attachment? {
        guard let client, let cid = channelId ?? activeChannelId else { return nil }
        do {
            let res = try await client.uploadFile(channelId: cid, filename: filename, mimeType: mimeType, data: data)
            return res.attachment
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func toggleReaction(messageId: String, emoji: String) async {
        guard let client, let me else { return }
        let list = reactionsByMessage[messageId] ?? []
        let hasMine = list.contains { $0.actorId == me.id && $0.emoji == emoji }
        do {
            if hasMine {
                try await client.removeReaction(messageId: messageId, emoji: emoji)
            } else {
                _ = try await client.addReaction(messageId: messageId, emoji: emoji)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func openDM(with actor: Actor) async {
        guard actor.id != me?.id else { return }
        await openDM(with: [actor.id])
    }

    func openDM(with participantActorIds: [String]) async {
        guard let client, let ws = activeWorkspace else { return }
        let filtered = Array(Set(participantActorIds.filter { $0 != me?.id }))
        guard !filtered.isEmpty else { return }
        do {
            let dm = try await client.createOrGetDm(workspaceId: ws.id, participantActorIds: filtered)
            if !channels.contains(where: { $0.id == dm.id }) {
                channels.append(dm)
                Task { await socket?.subscribe([dm.id]) }
            }
            await selectChannel(dm.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func createChannel(name: String, isPrivate: Bool, topic: String) async {
        guard let client, let ws = activeWorkspace else { return }
        do {
            let ch = try await client.createChannel(
                workspaceId: ws.id,
                name: name.lowercased().replacingOccurrences(of: " ", with: "-"),
                kind: isPrivate ? "private" : "public",
                topic: topic
            )
            if !channels.contains(where: { $0.id == ch.id }) {
                channels.append(ch)
                Task { await socket?.subscribe([ch.id]) }
            }
            await selectChannel(ch.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func listReplies(channelId: String? = nil, rootId: String) async -> [Message] {
        guard let client, let cid = channelId ?? activeChannelId else { return [] }
        let list = (try? await client.listMessages(channelId: cid, threadRootId: rootId).messages) ?? []
        threadRepliesByRoot[rootId] = list
        return list
    }

    func sendReply(
        channelId: String? = nil,
        rootId: String,
        body: String,
        alsoSendToChannel: Bool = false,
        internalNote: Bool = false,
        attachmentIds: [String] = []
    ) async -> Message? {
        guard let client, let cid = channelId ?? activeChannelId else { return nil }
        let broadcast = internalNote ? false : alsoSendToChannel
        if !isNetworkReachable {
            enqueueOutgoing(
                channelId: cid,
                threadRootId: rootId,
                alsoSendToChannel: broadcast,
                internalNote: internalNote,
                body: body,
                attachmentIds: attachmentIds,
                failed: false,
                error: nil
            )
            return nil
        }
        do {
            let reply = try await client.postMessage(
                channelId: cid,
                body: body,
                threadRootId: rootId,
                alsoSendToChannel: broadcast,
                internalNote: internalNote,
                attachmentIds: attachmentIds
            )
            appendThreadReply(reply, rootId: rootId)
            if broadcast {
                appendMessage(reply)
            }
            return reply
        } catch {
            if error is URLError || !isNetworkReachable {
                enqueueOutgoing(
                    channelId: cid,
                    threadRootId: rootId,
                    alsoSendToChannel: broadcast,
                    internalNote: internalNote,
                    body: body,
                    attachmentIds: attachmentIds,
                    failed: isNetworkReachable,
                    error: error.localizedDescription
                )
            } else {
                errorMessage = error.localizedDescription
            }
            return nil
        }
    }

    // MARK: - Agents (Profiles, Drafts, Live Status, Automations)

    func prefetchAgentProfiles(for actorList: [Actor], workspaceId: String? = nil) async {
        guard let client else { return }
        let expectedWsId = workspaceId ?? activeWorkspace?.id
        let activeAgents = actorList.filter { $0.isAgent && !$0.isRevoked }.prefix(25)
        await withTaskGroup(of: AgentProfile?.self) { group in
            for agent in activeAgents {
                group.addTask {
                    guard !Task.isCancelled else { return nil }
                    return try? await client.getAgentProfile(actorId: agent.id)
                }
            }
            for await profile in group {
                guard !Task.isCancelled else { break }
                if let profile,
                   profile.workspaceId == activeWorkspace?.id,
                   expectedWsId == nil || profile.workspaceId == expectedWsId {
                    applyAgentProfileUpdate(profile)
                }
            }
        }
    }

    @discardableResult
    func loadAgentProfile(actorId: String) async throws -> AgentProfile {
        guard let client else { throw AwenAPIError.invalidURL }
        let profile = try await client.getAgentProfile(actorId: actorId)
        applyAgentProfileUpdate(profile)
        return profile
    }

    @discardableResult
    func updateAgentProfile(actorId: String, patch: AgentProfilePatch) async throws -> AgentProfile {
        guard let client else { throw AwenAPIError.invalidURL }
        let updated = try await client.updateAgentProfile(actorId: actorId, patch: patch)
        applyAgentProfileUpdate(updated)
        return updated
    }

    @discardableResult
    func sendDraft(draftId: String, editedBody: String? = nil) async throws -> DraftSendResponse {
        guard let client else { throw AwenAPIError.invalidURL }
        let res = try await client.sendDraft(draftId: draftId, body: editedBody)
        if res.draft.isVisible {
            upsertPendingDraft(res.draft)
        } else {
            removeDraft(id: res.draft.id, channelId: res.draft.channelId)
        }
        if let msg = res.message {
            if let rootId = msg.threadRootId, !rootId.isEmpty {
                appendThreadReply(msg, rootId: rootId)
                updateThreadSummaryOnRoot(channelId: msg.channelId, rootId: rootId, reply: msg)
                if msg.alsoSendToChannel == true {
                    appendMessage(msg)
                }
            } else {
                appendMessage(msg)
            }
        }
        return res
    }

    func discardDraft(draftId: String) async throws {
        guard let client else { throw AwenAPIError.invalidURL }
        let discarded = try await client.discardDraft(draftId: draftId)
        removeDraft(id: discarded.id, channelId: discarded.channelId)
    }

    @discardableResult
    func acceptSuggestion(_ suggestion: AgentSuggestion) async throws -> SuggestionAcceptResponse {
        guard let client else { throw AwenAPIError.invalidURL }
        let res = try await client.acceptSuggestion(suggestionId: suggestion.id)
        let resolved = res.suggestion
        removeSuggestion(id: resolved.id, channelId: resolved.channelId)
        recordAcceptedSuggestion(resolved, fallbackSummary: suggestion.summary)
        return res
    }

    func dismissSuggestion(_ suggestion: AgentSuggestion) async throws {
        guard let client else { throw AwenAPIError.invalidURL }
        let dismissed = try await client.dismissSuggestion(suggestionId: suggestion.id)
        removeSuggestion(id: suggestion.id, channelId: dismissed.channelId.isEmpty ? suggestion.channelId : dismissed.channelId)
    }

    func removeStaleSuggestion(id: String, channelId: String) {
        removeSuggestion(id: id, channelId: channelId)
    }

    func dismissAcceptedSuggestionNotice(id: String, channelId: String) {
        guard var list = acceptedSuggestionsByChannel[channelId] else { return }
        list.removeAll { $0.id == id }
        acceptedSuggestionsByChannel[channelId] = list
    }

    func listAgentAutonomy(actorId: String) async throws -> AgentAutonomyListResponse {
        guard let client else { throw AwenAPIError.invalidURL }
        let resp = try await client.listAgentAutonomy(actorId: actorId)
        let activeOverrideChannelIds = Set(resp.overrides.map(\.channelId))
        let prefix = "\(actorId):"
        let existingKeys = channelAutonomyByKey.keys.filter { $0.hasPrefix(prefix) }
        for key in existingKeys {
            guard let existing = channelAutonomyByKey[key] else { continue }
            if !activeOverrideChannelIds.contains(existing.channelId) {
                channelAutonomyByKey[key] = ChannelAutonomyResponse(
                    agentActorId: actorId,
                    channelId: existing.channelId,
                    override: nil,
                    profileAutonomy: resp.profileAutonomy,
                    effectiveAutonomy: resp.profileAutonomy,
                    updatedBy: nil,
                    updatedAt: nil
                )
            }
        }
        for ov in resp.overrides {
            let key = channelAutonomyKey(agentActorId: actorId, channelId: ov.channelId)
            channelAutonomyByKey[key] = ChannelAutonomyResponse(
                agentActorId: actorId,
                channelId: ov.channelId,
                override: ov.autonomy,
                profileAutonomy: resp.profileAutonomy,
                effectiveAutonomy: ov.autonomy,
                updatedBy: ov.updatedBy,
                updatedAt: ov.updatedAt
            )
        }
        return resp
    }

    @discardableResult
    func loadAgentChannelAutonomy(actorId: String, channelId: String) async throws -> ChannelAutonomyResponse {
        guard let client else { throw AwenAPIError.invalidURL }
        let resp = try await client.getAgentChannelAutonomy(actorId: actorId, channelId: channelId)
        channelAutonomyByKey[channelAutonomyKey(agentActorId: actorId, channelId: channelId)] = resp
        return resp
    }

    func loadChannelAgentAutonomy(channelId: String, agentActorIds: [String]) async {
        guard let client, !agentActorIds.isEmpty else { return }
        let maxConcurrent = 4
        await withTaskGroup(of: (String, ChannelAutonomyResponse?).self) { group in
            var iterator = agentActorIds.makeIterator()
            for _ in 0 ..< maxConcurrent {
                guard let agentId = iterator.next() else { break }
                group.addTask {
                    guard !Task.isCancelled else { return (agentId, nil) }
                    let resp = try? await client.getAgentChannelAutonomy(actorId: agentId, channelId: channelId)
                    return (agentId, resp)
                }
            }
            for await (agentId, resp) in group {
                if let resp {
                    channelAutonomyByKey[channelAutonomyKey(agentActorId: agentId, channelId: channelId)] = resp
                }
                guard !Task.isCancelled else { continue }
                if let nextAgentId = iterator.next() {
                    group.addTask {
                        guard !Task.isCancelled else { return (nextAgentId, nil) }
                        let nextResp = try? await client.getAgentChannelAutonomy(actorId: nextAgentId, channelId: channelId)
                        return (nextAgentId, nextResp)
                    }
                }
            }
        }
    }

    @discardableResult
    func setAgentChannelAutonomy(actorId: String, channelId: String, autonomy: String?) async throws -> ChannelAutonomyResponse {
        guard let client else { throw AwenAPIError.invalidURL }
        let resp: ChannelAutonomyResponse
        if let autonomy, !autonomy.isEmpty {
            resp = try await client.setAgentChannelAutonomy(actorId: actorId, channelId: channelId, autonomy: autonomy)
        } else {
            resp = try await client.clearAgentChannelAutonomy(actorId: actorId, channelId: channelId)
        }
        channelAutonomyByKey[channelAutonomyKey(agentActorId: actorId, channelId: channelId)] = resp
        return resp
    }

    func privateChannelMembershipIds(forAgentActorId agentActorId: String, channelIds: [String]) async -> Set<String> {
        guard let client, !channelIds.isEmpty else { return [] }
        let maxConcurrent = 4
        var memberChannelIds: Set<String> = []
        await withTaskGroup(of: (String, Bool).self) { group in
            var iterator = channelIds.makeIterator()
            for _ in 0 ..< maxConcurrent {
                guard let cid = iterator.next() else { break }
                group.addTask {
                    guard !Task.isCancelled else { return (cid, false) }
                    let members = (try? await client.listChannelMembers(channelId: cid)) ?? []
                    return (cid, members.contains(where: { $0.actor.id == agentActorId }))
                }
            }
            for await (cid, isMember) in group {
                if isMember {
                    memberChannelIds.insert(cid)
                }
                guard !Task.isCancelled else { continue }
                if let nextCid = iterator.next() {
                    group.addTask {
                        guard !Task.isCancelled else { return (nextCid, false) }
                        let members = (try? await client.listChannelMembers(channelId: nextCid)) ?? []
                        return (nextCid, members.contains(where: { $0.actor.id == agentActorId }))
                    }
                }
            }
        }
        return memberChannelIds
    }

    func listAutomations(agentActorId: String) async throws -> [AgentAutomation] {
        guard let client, let wsId = activeWorkspace?.id else { throw AwenAPIError.invalidURL }
        return try await client.listAutomations(workspaceId: wsId, agentActorId: agentActorId)
    }

    func createAutomation(_ payload: AgentAutomationCreate) async throws -> AgentAutomation {
        guard let client, let wsId = activeWorkspace?.id else { throw AwenAPIError.invalidURL }
        return try await client.createAutomation(workspaceId: wsId, payload: payload)
    }

    func updateAutomation(id: String, patch: AgentAutomationPatch) async throws -> AgentAutomation {
        guard let client else { throw AwenAPIError.invalidURL }
        return try await client.updateAutomation(automationId: id, patch: patch)
    }

    func deleteAutomation(id: String) async throws {
        guard let client else { throw AwenAPIError.invalidURL }
        try await client.deleteAutomation(automationId: id)
    }

    func runAutomationNow(id: String) async throws -> AutomationRunResponse {
        guard let client else { throw AwenAPIError.invalidURL }
        return try await client.runAutomationNow(automationId: id)
    }

    private func syncPausedAgents(_ nextPaused: Set<String>) {
        pausedAgentIDs = nextPaused
        for (actorId, profile) in agentProfilesById {
            let shouldBeEnabled = !nextPaused.contains(actorId)
            if profile.enabled != shouldBeEnabled {
                agentProfilesById[actorId] = AgentProfile(
                    actorId: profile.actorId,
                    workspaceId: profile.workspaceId,
                    role: profile.role,
                    instructions: profile.instructions,
                    model: profile.model,
                    autonomy: profile.autonomy,
                    sendMode: profile.sendMode,
                    runtime: profile.runtime,
                    enabled: shouldBeEnabled,
                    dailyTurnBudget: profile.dailyTurnBudget,
                    allowedTools: profile.allowedTools,
                    createdAt: profile.createdAt,
                    updatedAt: profile.updatedAt
                )
            }
        }
        purgeSuppressedAgentStatuses()
    }

    private func purgeSuppressedAgentStatuses() {
        let keys = agentStatusesByKey.values
            .filter { isAgentSuppressed($0.actorId) }
            .map(\.statusKey)
        for key in keys {
            agentStatusExpiryTasks[key]?.cancel()
            agentStatusExpiryTasks.removeValue(forKey: key)
            agentStatusesByKey.removeValue(forKey: key)
        }
    }

    private func applyAgentProfileUpdate(_ profile: AgentProfile) {
        agentProfilesById[profile.actorId] = profile
        if profile.enabled {
            pausedAgentIDs.remove(profile.actorId)
        } else {
            pausedAgentIDs.insert(profile.actorId)
            clearAgentStatuses(forActorId: profile.actorId)
        }
        let prefix = "\(profile.actorId):"
        let existingKeys = channelAutonomyByKey.keys.filter { $0.hasPrefix(prefix) }
        for key in existingKeys {
            guard let existing = channelAutonomyByKey[key] else { continue }
            let activeOverride = (existing.override?.isEmpty == false) ? existing.override : nil
            channelAutonomyByKey[key] = ChannelAutonomyResponse(
                agentActorId: existing.agentActorId,
                channelId: existing.channelId,
                override: activeOverride,
                profileAutonomy: profile.autonomy,
                effectiveAutonomy: activeOverride ?? profile.autonomy,
                updatedBy: existing.updatedBy,
                updatedAt: existing.updatedAt
            )
        }
    }

    private func upsertPendingDraft(_ draft: AgentDraft) {
        guard draft.isVisible else {
            removeDraft(id: draft.id, channelId: draft.channelId)
            return
        }
        var list = (draftsByChannel[draft.channelId] ?? []).filter { $0.id != draft.id }
        list.append(draft)
        list.sort {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id < $1.id
        }
        draftsByChannel[draft.channelId] = list
    }

    private func removeDraft(id: String, channelId: String) {
        guard var list = draftsByChannel[channelId] else { return }
        list.removeAll { $0.id == id }
        draftsByChannel[channelId] = list
    }

    private func upsertPendingSuggestion(_ suggestion: AgentSuggestion) {
        guard suggestion.isPending else {
            removeSuggestion(id: suggestion.id, channelId: suggestion.channelId)
            return
        }
        var list = (suggestionsByChannel[suggestion.channelId] ?? []).filter { $0.id != suggestion.id }
        list.append(suggestion)
        list.sort {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id < $1.id
        }
        suggestionsByChannel[suggestion.channelId] = list
    }

    private func removeSuggestion(id: String, channelId: String) {
        guard var list = suggestionsByChannel[channelId] else { return }
        list.removeAll { $0.id == id }
        suggestionsByChannel[channelId] = list
    }

    private func recordAcceptedSuggestion(_ suggestion: AgentSuggestion, fallbackSummary: String? = nil) {
        let summary = suggestion.summary.isEmpty ? (fallbackSummary ?? "") : suggestion.summary
        guard !summary.isEmpty else { return }
        guard seenAcceptedSuggestionIds.insert(suggestion.id).inserted else { return }
        if seenAcceptedSuggestionIds.count > 500 {
            seenAcceptedSuggestionIds = [suggestion.id]
        }
        var list = acceptedSuggestionsByChannel[suggestion.channelId] ?? []
        guard !list.contains(where: { $0.id == suggestion.id }) else { return }
        list.append(
            AcceptedSuggestionNotice(
                id: suggestion.id,
                channelId: suggestion.channelId,
                threadRootId: suggestion.normalizedThreadRootId,
                agentActorId: suggestion.agentActorId,
                summary: summary,
                acceptedAt: suggestion.resolvedAt ?? Int64(Date().timeIntervalSince1970)
            )
        )
        acceptedSuggestionsByChannel[suggestion.channelId] = list
    }

    private func clearAcceptedSuggestionsMatching(channelId: String, agentActorId: String, threadRootId: String?) {
        guard var list = acceptedSuggestionsByChannel[channelId], !list.isEmpty else { return }
        let msgRoot = (threadRootId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        list.removeAll { notice in
            let noticeRoot = (notice.threadRootId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return notice.agentActorId == agentActorId && noticeRoot == msgRoot
        }
        acceptedSuggestionsByChannel[channelId] = list
    }

    private func applyAgentStatus(_ status: AgentStatus) {
        let key = status.statusKey
        agentStatusExpiryTasks[key]?.cancel()
        agentStatusExpiryTasks.removeValue(forKey: key)

        let now = Int64(Date().timeIntervalSince1970)
        if status.isIdle || status.isExpired(nowUnix: now) || isAgentSuppressed(status.actorId) {
            agentStatusesByKey.removeValue(forKey: key)
            return
        }

        agentStatusesByKey[key] = status
        let ttlSeconds: Int64
        if let exp = status.expiresAt, exp > now {
            ttlSeconds = min(max(1, exp - now), 3600)
        } else {
            ttlSeconds = 60
        }
        let updatedAt = status.updatedAt
        agentStatusExpiryTasks[key] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Int(ttlSeconds)))
            guard !Task.isCancelled else { return }
            if self?.agentStatusesByKey[key]?.updatedAt == updatedAt {
                self?.agentStatusesByKey.removeValue(forKey: key)
                self?.agentStatusExpiryTasks.removeValue(forKey: key)
            }
        }
    }

    private func replaceChannelAgentStatuses(channelId: String, statuses: [AgentStatus]) {
        let staleKeys = agentStatusesByKey.values.filter { $0.channelId == channelId }.map(\.statusKey)
        for key in staleKeys {
            agentStatusExpiryTasks[key]?.cancel()
            agentStatusExpiryTasks.removeValue(forKey: key)
            agentStatusesByKey.removeValue(forKey: key)
        }
        for st in statuses {
            applyAgentStatus(st)
        }
    }

    private func clearAgentStatuses(forActorId actorId: String) {
        let keys = agentStatusesByKey.values.filter { $0.actorId == actorId }.map(\.statusKey)
        for key in keys {
            agentStatusExpiryTasks[key]?.cancel()
            agentStatusExpiryTasks.removeValue(forKey: key)
            agentStatusesByKey.removeValue(forKey: key)
        }
    }

    func notifyTyping(channelId: String, threadRootId: String? = nil) {
        let cleanRoot = threadRootId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let scopeRoot = (cleanRoot?.isEmpty == false) ? cleanRoot : nil
        let scopeKey = "\(channelId):\(scopeRoot ?? "")"
        let now = Date()
        if let last = lastTypingSentAtByScope[scopeKey], now.timeIntervalSince(last) < 3.0 {
            return
        }
        lastTypingSentAtByScope[scopeKey] = now
        Task { await socket?.sendTyping(channelId: channelId, threadRootId: scopeRoot) }
    }

    func typingNames(channelId: String, threadRootId: String? = nil) -> [String] {
        let cleanRoot = threadRootId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries: [String: String]
        if let cleanRoot, !cleanRoot.isEmpty {
            entries = typingByThread[cleanRoot] ?? [:]
        } else {
            entries = typingByChannel[channelId] ?? [:]
        }
        guard !entries.isEmpty else { return [] }
        return entries.keys.sorted().compactMap { aid in
            if let customLabel = entries[aid], !customLabel.isEmpty {
                return customLabel
            }
            return actorsById[aid]?.displayName
        }
    }

    private func recordTyping(channelId: String, actorId: String, threadRootId: String?, label: String?) {
        let cleanRoot = threadRootId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let scopeRoot = (cleanRoot?.isEmpty == false) ? cleanRoot : nil
        let cleanLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let taskKey = "\(channelId):\(scopeRoot ?? ""):\(actorId)"
        typingExpiryTasks[taskKey]?.cancel()

        if let scopeRoot {
            var map = typingByThread[scopeRoot] ?? [:]
            map[actorId] = cleanLabel
            typingByThread[scopeRoot] = map
        } else {
            var map = typingByChannel[channelId] ?? [:]
            map[actorId] = cleanLabel
            typingByChannel[channelId] = map
        }

        typingExpiryTasks[taskKey] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.clearTyping(channelId: channelId, actorId: actorId, threadRootId: scopeRoot)
        }
    }

    private func clearTyping(channelId: String, actorId: String, threadRootId: String?) {
        let cleanRoot = threadRootId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let scopeRoot = (cleanRoot?.isEmpty == false) ? cleanRoot : nil
        let taskKey = "\(channelId):\(scopeRoot ?? ""):\(actorId)"
        typingExpiryTasks[taskKey]?.cancel()
        typingExpiryTasks.removeValue(forKey: taskKey)

        if let scopeRoot {
            typingByThread[scopeRoot]?.removeValue(forKey: actorId)
            if typingByThread[scopeRoot]?.isEmpty == true {
                typingByThread.removeValue(forKey: scopeRoot)
            }
        } else {
            typingByChannel[channelId]?.removeValue(forKey: actorId)
            if typingByChannel[channelId]?.isEmpty == true {
                typingByChannel.removeValue(forKey: channelId)
            }
        }
    }

    private func clearAllAgentStatuses() {
        for task in agentStatusExpiryTasks.values {
            task.cancel()
        }
        agentStatusExpiryTasks.removeAll()
        agentStatusesByKey.removeAll()
        for task in typingExpiryTasks.values {
            task.cancel()
        }
        typingExpiryTasks.removeAll()
        typingByChannel.removeAll()
        typingByThread.removeAll()
        lastTypingSentAtByScope.removeAll()
    }

    private func appendThreadReply(_ reply: Message, rootId: String) {
        guard var existing = threadRepliesByRoot[rootId] else { return }
        if !existing.contains(where: { $0.id == reply.id }) {
            existing.append(reply)
            existing.sort { $0.seq < $1.seq }
            threadRepliesByRoot[rootId] = existing
        }
    }

    func search(query: String, channelId: String? = nil) async -> [SearchHit] {
        guard let client, let ws = activeWorkspace else { return [] }
        return (try? await client.search(workspaceId: ws.id, query: query, channelId: channelId)) ?? []
    }

    func startOrJoinJam(title: String = "") async {
        guard let client, let ch = activeChannel else { return }
        do {
            let res = try await client.startOrJoinJam(channelId: ch.id, title: title.isEmpty ? "\(ch.name) Sync" : title)
            joinedJam = res
            activeJamByChannel[ch.id] = res.jam
            jamTranscripts = (try? await client.listJamTranscripts(jamId: res.jam.id)) ?? []
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func syncJamCall() {
        jamCallTask?.cancel()
        let target = joinedJam
        let call = jamCall
        jamCallTask = Task {
            if let target {
                await call.connect(url: target.livekitUrl, token: target.token)
            } else {
                await call.disconnect()
            }
        }
    }

    /// Hang up without ending the Jam for everyone else.
    func leaveJam() {
        joinedJam = nil
        showJamSheet = false
    }

    var joinedJamChannel: Channel? {
        guard let id = joinedJam?.jam.channelId else { return nil }
        return channels.first { $0.id == id }
    }

    func endJoinedJam() async {
        guard let client, let jam = joinedJam?.jam else { return }
        _ = try? await client.endJam(jamId: jam.id)
        activeJamByChannel.removeValue(forKey: jam.channelId)
        joinedJam = nil
    }

    func signOut() async {
        await socket?.disconnect()
        socket = nil
        KeychainStore.delete()
        storedSession = nil
        client = nil
        isSignedIn = false
        me = nil
        workspaces = []
        activeWorkspace = nil
        actors = []
        channels = []
        activeChannelId = nil
        detailDestination = .channel
        resetPhoneNavigation()
        messagesByChannel = [:]
        reactionsByMessage = [:]
        unreadByChannel = [:]
        activeJamByChannel = [:]
        joinedJam = nil
        onlineActorIDs = []
        agentProfilePrefetchTask?.cancel()
        agentProfilePrefetchTask = nil
        pausedAgentIDs = []
        agentProfilesById = [:]
        draftsByChannel = [:]
        suggestionsByChannel = [:]
        acceptedSuggestionsByChannel = [:]
        seenAcceptedSuggestionIds = []
        channelAutonomyByKey = [:]
        clearAllAgentStatuses()
        threadRepliesByRoot = [:]
        seenThreadReplyIds = []
        inspectedAgent = nil
        inspectedMember = nil
        starredChannelIDs = []
        notifPrefsByChannel = [:]
        dndUntil = 0
        bookmarkedMessageIDs = []
        bookmarks = []
        activityItems = []
        threads = []
        reminders = []
        scheduledMessages = []
        customEmoji = []
        pinsByChannel = [:]
        channelPins = []
        channelMembers = []
        channelFiles = []
        hasMoreByChannel = [:]
        hasMoreMessages = false
        highlightedMessageID = nil
        lightboxAttachment = nil
        forwardingMessage = nil
        editingMessage = nil
        openThreadRoot = nil
        composerDraftsByChannel = [:]
        threadDraftsByRoot = [:]
        unreadDividerMessageIDByChannel = [:]
        outgoingQueue = []
        WorkspaceCacheStore.clearAll()
    }

    func registerAPNsToken(_ hexToken: String) async {
        lastAPNsHexToken = hexToken
        guard let client, isSignedIn else { return }
        _ = try? await client.registerPushDevice(platform: "apns", deviceToken: hexToken, blindWake: false)
    }

    func handleNotificationTap(workspaceId: String?, channelId: String) async {
        guard isSignedIn else {
            pendingPushRoute = (workspaceId, channelId)
            return
        }
        if let workspaceId, !workspaceId.isEmpty, workspaceId != activeWorkspace?.id {
            if let targetWs = workspaces.first(where: { $0.id == workspaceId }) {
                pendingPushRoute = (workspaceId, channelId)
                await switchWorkspace(targetWs)
                return
            }
        }
        if channels.contains(where: { $0.id == channelId }) {
            await selectChannel(channelId, navigate: true)
        } else {
            pendingPushRoute = (workspaceId, channelId)
        }
    }

    func handleBackgroundPush(workspaceId: String?, channelId: String) async {
        guard let client, isSignedIn else { return }
        let wsId = workspaceId ?? activeWorkspace?.id
        guard let wsId else { return }
        if let loadedChannels = try? await client.listChannels(workspaceId: wsId) {
            if wsId == activeWorkspace?.id {
                var unread: [String: Int] = [:]
                for ch in loadedChannels {
                    if let u = ch.unreadCount, u > 0 { unread[ch.id] = u }
                }
                self.unreadByChannel = unread
                syncAppBadgeCount()
            }
        }
    }

    func handleEnterBackground() async {
        syncAppBadgeCount()
        persistWorkspaceSnapshot()
        // Keep the socket alive while in a live Sync call; otherwise disconnect cleanly so
        // the server stops treating this iOS device as actively online and delivers APNs immediately.
        guard joinedJam == nil else { return }
        await socket?.disconnect()
        wsStatus = .disconnected
    }

    func handleBecomeActive() async {
        guard let client, isSignedIn, let wsId = activeWorkspace?.id else { return }
        if wsStatus == .disconnected {
            await connectSocket(workspaceId: wsId, channelIds: channels.map(\.id))
        }
        await flushOutgoingQueue()
        if let loadedChannels = try? await client.listChannels(workspaceId: wsId) {
            self.channels = loadedChannels.sorted { $0.name < $1.name }
            var unread: [String: Int] = [:]
            for ch in loadedChannels {
                if let u = ch.unreadCount, u > 0, ch.id != activeChannelId {
                    unread[ch.id] = u
                }
            }
            self.unreadByChannel = unread
            syncAppBadgeCount()
        }
    }

    func syncAppBadgeCount() {
        let total = unreadByChannel.values.reduce(0, +)
        UNUserNotificationCenter.current().setBadgeCount(total) { _ in }
    }

    private func requestPushNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, _ in
            if granted {
                DispatchQueue.main.async {
                    #if os(iOS)
                    UIApplication.shared.registerForRemoteNotifications()
                    #elseif os(macOS)
                    NSApplication.shared.registerForRemoteNotifications()
                    #endif
                }
            }
        }
    }

    // MARK: - WebSocket Connection & Live Updates

    private func connectSocket(workspaceId: String, channelIds: [String]) async {
        await socket?.disconnect()
        guard let client else { return }
        let sock = AwenSocket(baseURL: client.baseURL, token: client.token, workspaceId: workspaceId)
        socket = sock
        await sock.connect(
            onStatus: { [weak self] status in
                Task { @MainActor in self?.wsStatus = status }
            },
            onFrame: { [weak self] frame in
                Task { @MainActor in self?.handleFrame(frame) }
            }
        )
        await sock.subscribe(channelIds)
    }

    private func handleFrame(_ frame: WsServerFrame) {
        if frame.op == "hello" {
            if let aid = frame.actorId, !aid.isEmpty {
                onlineActorIDs.insert(aid)
            }
            if let wsId = frame.workspaceId ?? activeWorkspace?.id, let client {
                Task {
                    await flushOutgoingQueue()
                    if let res = try? await client.getPresence(workspaceId: wsId),
                       activeWorkspace?.id == wsId {
                        var next = Set(res.onlineActorIds)
                        if let aid = frame.actorId ?? me?.id { next.insert(aid) }
                        onlineActorIDs = next
                        syncPausedAgents(Set(res.pausedAgentIds))
                    }
                }
            }
            return
        }

        if frame.op == "ephemeral" {
            if frame.type == AwenEventType.presenceUpdated,
               let aid = frame.presenceActorId,
               let isOnline = frame.presenceOnline {
                if isOnline {
                    onlineActorIDs.insert(aid)
                } else {
                    onlineActorIDs.remove(aid)
                }
                return
            }

            if frame.type == AwenEventType.agentStatus,
               let status = frame.resolvedAgentStatus {
                applyAgentStatus(status)
                return
            }

            if frame.type == "typing", let cid = frame.channelId, let aid = frame.actorId, aid != me?.id {
                recordTyping(
                    channelId: cid,
                    actorId: aid,
                    threadRootId: frame.threadRootId,
                    label: frame.label
                )
                return
            }
        }

        guard frame.op == "event", let evt = frame.event,
              let data = evt.payloadJson.data(using: .utf8) else { return }
        let dec = JSONDecoder()

        switch evt.type {
        case AwenEventType.channelCreated:
            if let ch = try? dec.decode(Channel.self, from: data), !channels.contains(where: { $0.id == ch.id }) {
                channels.append(ch)
                Task { await socket?.subscribe([ch.id]) }
            }
        case AwenEventType.channelUpdated:
            if let ch = try? dec.decode(Channel.self, from: data) {
                if let arch = ch.archivedAt, arch > 0 {
                    channels.removeAll { $0.id == ch.id }
                    starredChannelIDs.remove(ch.id)
                    if activeChannelId == ch.id { activeChannelId = channels.first?.id }
                } else {
                    channels = channels.map { $0.id == ch.id ? ch : $0 }
                }
            }
        case AwenEventType.messageCreated:
            if let msg = try? dec.decode(Message.self, from: data) {
                clearTyping(channelId: msg.channelId, actorId: msg.authorId, threadRootId: msg.threadRootId)
                clearAcceptedSuggestionsMatching(
                    channelId: msg.channelId,
                    agentActorId: msg.authorId,
                    threadRootId: msg.threadRootId
                )
                let isTopLevel = (msg.threadRootId ?? "").isEmpty
                if isTopLevel || msg.alsoSendToChannel == true {
                    appendMessage(msg)
                    if msg.channelId == activeChannelId && detailDestination == .channel {
                        Task { try? await client?.markRead(channelId: msg.channelId, lastReadSeq: msg.seq) }
                    } else if msg.authorId != me?.id && notificationLevel(for: msg.channelId) != .muted {
                        unreadByChannel[msg.channelId, default: 0] += 1
                    }
                }
                if let rootId = msg.threadRootId, !rootId.isEmpty {
                    appendThreadReply(msg, rootId: rootId)
                    updateThreadSummaryOnRoot(channelId: msg.channelId, rootId: rootId, reply: msg)
                }
            }
        case AwenEventType.agentDraft:
            if let draft = try? dec.decode(AgentDraft.self, from: data) {
                upsertPendingDraft(draft)
                clearAcceptedSuggestionsMatching(
                    channelId: draft.channelId,
                    agentActorId: draft.agentActorId,
                    threadRootId: draft.threadRootId
                )
            }
        case AwenEventType.agentDraftUpdated:
            if let draft = try? dec.decode(AgentDraft.self, from: data) {
                upsertPendingDraft(draft)
            }
        case AwenEventType.agentDraftResolved:
            if let draft = try? dec.decode(AgentDraft.self, from: data) {
                removeDraft(id: draft.id, channelId: draft.channelId)
            }
        case AwenEventType.agentSuggestion:
            if let suggestion = try? dec.decode(AgentSuggestion.self, from: data) {
                upsertPendingSuggestion(suggestion)
            }
        case AwenEventType.agentSuggestionResolved:
            if let suggestion = try? dec.decode(AgentSuggestion.self, from: data) {
                removeSuggestion(id: suggestion.id, channelId: suggestion.channelId)
                if suggestion.state == "accepted" {
                    recordAcceptedSuggestion(suggestion)
                }
            }
        case AwenEventType.agentProfileUpdated:
            if let profile = try? dec.decode(AgentProfile.self, from: data) {
                applyAgentProfileUpdate(profile)
            }
        case AwenEventType.messageUpdated:
            if let msg = try? dec.decode(Message.self, from: data) {
                messagesByChannel[msg.channelId] = (messagesByChannel[msg.channelId] ?? []).map { $0.id == msg.id ? msg : $0 }
            }
        case AwenEventType.messageUnfurlsUpdated:
            if let upd = try? dec.decode(WsUnfurlsUpdatedPayload.self, from: data) {
                applyUnfurlUpdate(channelId: upd.channelId, messageId: upd.messageId, unfurls: upd.unfurls ?? [])
            }
        case AwenEventType.messageDeleted:
            if let d = try? dec.decode(WsMessageDeletedPayload.self, from: data) {
                messagesByChannel[d.channelId]?.removeAll { $0.id == d.messageId }
                bookmarks.removeAll { $0.messageId == d.messageId }
                bookmarkedMessageIDs.remove(d.messageId)
                if var pins = pinsByChannel[d.channelId] {
                    pins.removeAll { $0.messageId == d.messageId }
                    pinsByChannel[d.channelId] = pins
                    if activeChannelId == d.channelId { channelPins = pins }
                }
            }
        case AwenEventType.reactionAdded:
            if let rx = try? dec.decode(Reaction.self, from: data) {
                var list = reactionsByMessage[rx.messageId] ?? []
                if !list.contains(where: { $0.actorId == rx.actorId && $0.emoji == rx.emoji }) {
                    list.append(rx)
                    reactionsByMessage[rx.messageId] = list
                }
            }
        case AwenEventType.reactionRemoved:
            if let rx = try? dec.decode(Reaction.self, from: data) {
                reactionsByMessage[rx.messageId]?.removeAll { $0.actorId == rx.actorId && $0.emoji == rx.emoji }
            }
        case AwenEventType.actorStatusUpdated:
            if let upd = try? dec.decode(WsActorStatusUpdatedPayload.self, from: data) {
                actors = actors.map {
                    $0.id == upd.actorId ? $0.updatingStatus(text: upd.statusText ?? "", emoji: upd.statusEmoji ?? "") : $0
                }
                if let current = me, current.id == upd.actorId {
                    me = current.updatingStatus(text: upd.statusText ?? "", emoji: upd.statusEmoji ?? "")
                }
            }
        case AwenEventType.actorDndUpdated:
            if let upd = try? dec.decode(WsActorDndUpdatedPayload.self, from: data) {
                let until = upd.dndUntil ?? 0
                actors = actors.map { $0.id == upd.actorId ? $0.updatingDnd(until: until) : $0 }
                if let current = me, current.id == upd.actorId {
                    dndUntil = until
                    me = current.updatingDnd(until: until)
                }
            }
        case AwenEventType.channelPinAdded:
            if let pin = try? dec.decode(ChannelPin.self, from: data) {
                var list = (pinsByChannel[pin.channelId] ?? []).filter { $0.messageId != pin.messageId }
                list.insert(pin, at: 0)
                pinsByChannel[pin.channelId] = list
                if activeChannelId == pin.channelId { channelPins = list }
            }
        case AwenEventType.channelPinRemoved:
            if let rem = try? dec.decode(WsPinRemovedPayload.self, from: data) {
                var list = pinsByChannel[rem.channelId] ?? []
                list.removeAll { $0.messageId == rem.messageId }
                pinsByChannel[rem.channelId] = list
                if activeChannelId == rem.channelId { channelPins = list }
            }
        case AwenEventType.channelStarUpdated:
            if let upd = try? dec.decode(WsStarUpdatedPayload.self, from: data) {
                if upd.starred {
                    starredChannelIDs.insert(upd.channelId)
                } else {
                    starredChannelIDs.remove(upd.channelId)
                }
            }
        case AwenEventType.channelNotificationsUpdated:
            if let pref = try? dec.decode(ChannelNotifPref.self, from: data) {
                notifPrefsByChannel[pref.channelId] = pref.level
            }
        case AwenEventType.memberJoined:
            if let p = try? dec.decode(WsMemberEventPayload.self, from: data),
               let cid = p.channelId, cid == activeChannelId {
                Task { await loadChannelDetails(channelId: cid) }
            }
        case AwenEventType.channelMemberRemoved:
            if let p = try? dec.decode(WsMemberEventPayload.self, from: data), let cid = p.channelId {
                if cid == activeChannelId {
                    Task { await loadChannelDetails(channelId: cid) }
                }
                if p.actorId == me?.id {
                    channels.removeAll { $0.id == cid }
                    starredChannelIDs.remove(cid)
                    if activeChannelId == cid {
                        activeChannelId = channels.first?.id
                    }
                }
            }
        case AwenEventType.reminderCreated:
            if let rem = try? dec.decode(Reminder.self, from: data) {
                if me == nil || rem.actorId == me?.id {
                    reminders.removeAll { $0.id == rem.id }
                    reminders.append(rem)
                    reminders.sort { $0.remindAt < $1.remindAt }
                }
            }
        case AwenEventType.reminderTriggered, AwenEventType.reminderDelivered:
            if let rem = try? dec.decode(Reminder.self, from: data) {
                if me == nil || rem.actorId == me?.id {
                    reminders.removeAll { $0.id == rem.id }
                    showNotice("⏰ Reminder: \(rem.text)")
                }
            }
        case AwenEventType.reminderDeleted:
            if let p = try? dec.decode(WsIdPayload.self, from: data), let id = p.id ?? p.reminderId {
                reminders.removeAll { $0.id == id }
            }
        case AwenEventType.scheduledMessageCreated:
            if let sm = try? dec.decode(ScheduledMessage.self, from: data) {
                if me == nil || sm.authorId == me?.id {
                    scheduledMessages.removeAll { $0.id == sm.id }
                    scheduledMessages.append(sm)
                    scheduledMessages.sort { $0.sendAt < $1.sendAt }
                }
            }
        case AwenEventType.scheduledMessageSent, AwenEventType.scheduledMessageCanceled:
            if let sm = try? dec.decode(ScheduledMessage.self, from: data) {
                scheduledMessages.removeAll { $0.id == sm.id }
            } else if let p = try? dec.decode(WsIdPayload.self, from: data), let id = p.id ?? p.scheduledId {
                scheduledMessages.removeAll { $0.id == id }
            }
        case AwenEventType.workspaceEmojiAdded, AwenEventType.emojiAdded, AwenEventType.emojiCreated:
            if let emoji = try? dec.decode(CustomEmoji.self, from: data) {
                customEmoji.removeAll { $0.shortcode == emoji.shortcode }
                customEmoji.append(emoji)
                customEmoji.sort { $0.shortcode < $1.shortcode }
            }
        case AwenEventType.workspaceEmojiRemoved, AwenEventType.emojiRemoved, AwenEventType.emojiDeleted:
            if let rem = try? dec.decode(WsEmojiRemovedPayload.self, from: data) {
                customEmoji.removeAll { item in
                    (rem.shortcode != nil && item.shortcode == rem.shortcode) ||
                    (rem.id != nil && item.id == rem.id)
                }
            }
        case AwenEventType.jamStarted:
            if let jam = try? dec.decode(Jam.self, from: data) {
                activeJamByChannel[jam.channelId] = jam
            }
        case AwenEventType.jamEnded:
            if let jam = try? dec.decode(Jam.self, from: data) {
                activeJamByChannel.removeValue(forKey: jam.channelId)
                if joinedJam?.jam.id == jam.id { joinedJam = nil }
            }
        case AwenEventType.jamTranscript:
            if let tr = try? dec.decode(JamTranscript.self, from: data), joinedJam?.jam.id == tr.jamId {
                if !jamTranscripts.contains(where: { $0.id == tr.id }) {
                    jamTranscripts.append(tr)
                }
            }
        default:
            break
        }
    }

    private func applyUnfurlUpdate(channelId: String, messageId: String, unfurls: [LinkUnfurl]) {
        if let list = messagesByChannel[channelId] {
            messagesByChannel[channelId] = list.map {
                $0.id == messageId ? $0.updatingUnfurls(unfurls) : $0
            }
        }
        if let pins = pinsByChannel[channelId] {
            let updatedPins = pins.map {
                $0.messageId == messageId ? $0.updatingMessageUnfurls(unfurls) : $0
            }
            pinsByChannel[channelId] = updatedPins
            if activeChannelId == channelId {
                channelPins = updatedPins
            }
        }
    }

    private func updateThreadSummaryOnRoot(channelId: String, rootId: String, reply: Message) {
        guard seenThreadReplyIds.insert(reply.id).inserted else { return }
        guard let list = messagesByChannel[channelId] else { return }
        messagesByChannel[channelId] = list.map { msg in
            guard msg.id == rootId else { return msg }
            var participants = msg.threadParticipantIds ?? []
            if !participants.contains(reply.authorId) {
                participants.append(reply.authorId)
            }
            return msg.updatingThreadMeta(
                replyCount: msg.replyCount + 1,
                lastReplyAt: max(msg.lastReplyAt ?? 0, reply.createdAt),
                threadParticipantIds: participants
            )
        }
    }

    private func appendMessage(_ msg: Message) {
        var list = messagesByChannel[msg.channelId] ?? []
        if !list.contains(where: { $0.id == msg.id }) {
            list.append(msg)
            list.sort { $0.seq < $1.seq }
            messagesByChannel[msg.channelId] = list
        }
    }
}

private final class WebAuthAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(iOS)
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow } ?? ASPresentationAnchor()
        #elseif os(macOS)
        NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first ?? ASPresentationAnchor()
        #else
        ASPresentationAnchor()
        #endif
    }
}


enum PhoneTab: Hashable {
    case home, dms, activity, search
}

enum PhoneRoute: Hashable {
    case channel(String)
    case threads
    case activity
    case later
}
