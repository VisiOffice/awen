import AwenKit
import SwiftUI

/// Root of the signed-in app: a tab bar on iPhone (compact width), the sidebar +
/// detail split view everywhere else.
struct WorkspaceSplitView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var usesTabBar: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    var body: some View {
        Group {
            if usesTabBar {
                PhoneTabView()
            } else {
                splitView.jamCallBar()
            }
        }
        .onAppear { store.usesTabBar = usesTabBar }
        .onChange(of: usesTabBar) { _, newValue in store.usesTabBar = newValue }
        .modifier(WorkspaceSheets())
    }

    private var splitView: some View {
        @Bindable var bindableStore = store
        return NavigationSplitView(
            columnVisibility: $bindableStore.sidebarVisibility,
            preferredCompactColumn: $bindableStore.compactColumn
        ) {
            SidebarList(scope: .all)
        } detail: {
            switch store.detailDestination {
            case .channel:
                ChannelTimelineView()
            case .threads:
                ThreadsView()
            case .activity:
                ActivityView()
            case .later:
                LaterView()
            }
        }
    }
}

/// App-wide sheets, shared by the split view and the iPhone tab bar.
struct WorkspaceSheets: ViewModifier {
    @Environment(AppStore.self) private var store

    func body(content: Content) -> some View {
        @Bindable var bindableStore = store
        return content
        .sheet(isPresented: $bindableStore.showJamSheet) { JamSheetView() }
        .sheet(isPresented: $bindableStore.showQuickSwitcher) {
            QuickSwitcherSheetView(dmsOnly: store.quickSwitcherDMsOnly)
        }
        .sheet(isPresented: $bindableStore.showSearch) { SearchSheetView() }
        .sheet(isPresented: $bindableStore.showNewChannel) { NewChannelSheetView() }
        .sheet(isPresented: $bindableStore.showShortcuts) { ShortcutsSheetView() }
        .sheet(isPresented: $bindableStore.showGroupDMPicker) { GroupDMPickerSheetView() }
        .sheet(isPresented: $bindableStore.showStatusAndDND) { StatusAndDNDSheetView() }
        .sheet(isPresented: $bindableStore.showRemindersAndScheduled) { RemindersAndScheduledSheetView() }
        .sheet(item: $bindableStore.openThreadRoot) { root in
            ThreadSheetView(root: root)
        }
        .sheet(item: $bindableStore.forwardingMessage) { msg in
            ForwardMessageSheetView(message: msg)
        }
        .sheet(item: $bindableStore.editingMessage) { msg in
            EditMessageSheetView(message: msg)
        }
        .sheet(item: $bindableStore.inspectedAgent) { agent in
            AgentProfileSheetView(agent: agent)
        }
        .sheet(item: $bindableStore.inspectedMember) { member in
            MemberProfileSheetView(member: member)
        }
        #if os(iOS)
        .fullScreenCover(item: $bindableStore.lightboxAttachment) { att in
            ImageLightboxView(attachment: att)
        }
        #else
        .sheet(item: $bindableStore.lightboxAttachment) { att in
            ImageLightboxView(attachment: att)
                .frame(minWidth: 640, minHeight: 480)
        }
        #endif
    }
}

/// The channel / DM / navigation list. `.all` is the full sidebar (iPad, Mac);
/// on iPhone the Home and DMs tabs each show part of it.
struct SidebarList: View {
    enum Scope { case all, dms }

    @Environment(AppStore.self) private var store
    let scope: Scope

    var body: some View {
        List {
            // Workspace Switcher + Status / DND Header Pill
            // On iPhone the workspace + status live in the avatar menu (ProfileMenuButton).
            if scope == .all, let ws = store.activeWorkspace {
                Section {
                    Menu {
                        ForEach(store.workspaces) { item in
                            Button {
                                Task { await store.switchWorkspace(item) }
                            } label: {
                                Label(item.name, systemImage: item.id == ws.id ? "checkmark" : "building.2")
                            }
                        }
                        Divider()
                        Button(role: .destructive) {
                            Task { await store.signOut() }
                        } label: {
                            Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Text(String(ws.name.prefix(1)).uppercased())
                                .font(.headline)
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(Color.indigo, in: RoundedRectangle(cornerRadius: 8))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(ws.name).font(.headline).foregroundStyle(.primary)
                                Text(ws.role?.capitalized ?? "Workspace").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    // Status & DND Pill
                    Button {
                        store.showStatusAndDND = true
                    } label: {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(store.isDndActive ? Color.orange : Color.green)
                                .frame(width: 8, height: 8)
                            if let status = store.me?.formattedStatus, !status.isEmpty {
                                Text(status)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            } else {
                                Text(store.isDndActive ? "Do Not Disturb" : "Set status or DND…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if store.isDndActive {
                                Image(systemName: "moon.zzz.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(.vertical, 4)
                        .padding(.horizontal, 8)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }

            if scope != .dms {
                // Top Navigation: Threads, Activity, Later, Reminders & Scheduled
                Section {
                    Button {
                        store.detailDestination = .threads
                        store.showDetail()
                        Task { await store.loadThreads() }
                    } label: {
                        HStack {
                            Label("Threads", systemImage: "text.bubble")
                                .foregroundStyle(.primary)
                            Spacer()
                            if store.unreadThreadsCount > 0 {
                                badgeView(store.unreadThreadsCount, tint: .indigo)
                            } else if !store.threads.isEmpty {
                                Text("\(store.threads.count)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listRowBackground(store.detailDestination == .threads ? Color.indigo.opacity(0.18) : nil)

                    Button {
                        store.detailDestination = .activity
                        store.showDetail()
                        Task { await store.loadActivity() }
                    } label: {
                        HStack {
                            Label("Activity", systemImage: "bell.badge")
                                .foregroundStyle(.primary)
                            Spacer()
                            if !store.activityItems.isEmpty {
                                badgeView(store.activityItems.count, tint: .pink)
                            }
                        }
                    }
                    .listRowBackground(store.detailDestination == .activity ? Color.indigo.opacity(0.18) : nil)

                    Button {
                        store.detailDestination = .later
                        store.showDetail()
                        Task { await store.loadBookmarks() }
                    } label: {
                        HStack {
                            Label("Later", systemImage: "bookmark")
                                .foregroundStyle(.primary)
                            Spacer()
                            if !store.bookmarks.isEmpty {
                                Text("\(store.bookmarks.count)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listRowBackground(store.detailDestination == .later ? Color.indigo.opacity(0.18) : nil)

                    Button {
                        Task { await store.refreshRemindersAndScheduled() }
                        store.showRemindersAndScheduled = true
                    } label: {
                        HStack {
                            Label("Reminders & Scheduled", systemImage: "clock.badge")
                                .foregroundStyle(.primary)
                            Spacer()
                            let total = store.reminders.count + store.scheduledMessages.count
                            if total > 0 {
                                badgeView(total, tint: .orange)
                            }
                        }
                    }
                }

            }

            if scope != .dms {
                // Starred Channels & DMs
                if !store.starredChannels.isEmpty {
                    Section("Starred") {
                        ForEach(store.starredChannels) { ch in
                            ChannelRow(channel: ch, showsSelection: scope == .all)
                        }
                    }
                }

                // Channels
                Section("Channels") {
                    ForEach(store.nonStarredPublicPrivateChannels) { ch in
                        ChannelRow(channel: ch, showsSelection: scope == .all)
                    }
                }

            }

            // Direct Messages
            Section {
                ForEach(scope == .dms ? store.dmChannels : store.nonStarredDMChannels) { ch in
                    ChannelRow(channel: ch, showsSelection: scope == .all)
                }
            } header: {
                HStack {
                    Text("Direct Messages")
                    Spacer()
                    Button {
                        store.showGroupDMPicker = true
                    } label: {
                        Image(systemName: "plus.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New Direct Message or Group DM")
                }
            }

            Group {
                // AI Agents
                let agents = store.actors.filter { $0.isAgent && !$0.isRevoked }
                if !agents.isEmpty {
                    Section("AI Agents") {
                        ForEach(agents) { agent in
                            HStack(spacing: 8) {
                                Button {
                                    Task { await store.openDM(with: agent) }
                                } label: {
                                    actorRow(agent)
                                }
                                Button {
                                    store.inspectedAgent = agent
                                } label: {
                                    Image(systemName: "info.circle")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("View \(agent.displayName) profile")
                            }
                            .contextMenu {
                                Button {
                                    store.inspectedAgent = agent
                                } label: {
                                    Label("View Agent Profile", systemImage: "cpu")
                                }
                                Button {
                                    Task { await store.openDM(with: agent) }
                                } label: {
                                    Label("Message Agent", systemImage: "bubble.left")
                                }
                            }
                        }
                    }
                }

                // People
                let humans = store.actors.filter { !$0.isAgent && !$0.isRevoked }
                if !humans.isEmpty {
                    Section("People") {
                        ForEach(humans) { person in
                            HStack(spacing: 8) {
                                Button {
                                    if person.id == store.me?.id {
                                        store.inspectActor(person)
                                    } else {
                                        Task { await store.openDM(with: person) }
                                    }
                                } label: {
                                    actorRow(person)
                                }
                                Button {
                                    store.inspectActor(person)
                                } label: {
                                    Image(systemName: "info.circle")
                                        .font(.subheadline)
                                        .foregroundStyle(AwenTheme.textMuted)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("View \(person.displayName) profile")
                            }
                            .contextMenu {
                                Button {
                                    store.inspectActor(person)
                                } label: {
                                    Label("View Profile", systemImage: "person.crop.circle")
                                }
                                if person.id != store.me?.id {
                                    Button {
                                        Task { await store.openDM(with: person) }
                                    } label: {
                                        Label("Message", systemImage: "bubble.left")
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(AwenTheme.bgMain.ignoresSafeArea())
        // List buttons otherwise take the accent color, so every row looks like a link.
        .tint(AwenTheme.textPrimary)
        .navigationTitle(title)
        #if os(iOS)
        .toolbarBackground(AwenTheme.bgMain, for: .navigationBar)
        #endif
        .toolbar {
            #if os(iOS)
            ToolbarItemGroup(placement: .topBarTrailing) {
                sidebarToolbarButtons
            }
            #else
            ToolbarItemGroup(placement: .automatic) {
                sidebarToolbarButtons
            }
            #endif
        }
    }

    private var title: String {
        switch scope {
        case .all: return "Awen"
        case .dms: return "Direct Messages"
        }
    }

    @ViewBuilder
    private var sidebarToolbarButtons: some View {
        switch scope {
        case .all:
            Button {
                store.quickSwitcherDMsOnly = false
                store.showQuickSwitcher = true
            } label: {
                Image(systemName: "magnifyingglass")
            }
            Button { store.showNewChannel = true } label: { Image(systemName: "plus") }
            Button { store.showShortcuts = true } label: { Image(systemName: "keyboard") }
        case .dms:
            Button { store.showGroupDMPicker = true } label: { Image(systemName: "square.and.pencil") }
                .accessibilityLabel("New Direct Message")
        }
    }

    @ViewBuilder
    private func badgeView(_ count: Int, tint: Color) -> some View {
        Text("\(count)")
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint, in: Capsule())
            .foregroundStyle(.white)
    }

    @ViewBuilder
    private func actorRow(_ actor: Actor) -> some View {
        let online = store.isActorOnline(actor.id)
        HStack(spacing: 10) {
            ActorAvatarView(
                name: actor.displayName,
                avatarUrl: actor.avatarUrl,
                isAgent: actor.isAgent,
                size: 26,
                showPresence: true,
                isOnline: online,
                isDnd: actor.isDndActive(),
                presenceBorderColor: AwenTheme.bgMain
            )
            Text(actor.displayName)
                .foregroundStyle(AwenTheme.textPrimary)
                .lineLimit(1)
            if actor.isAgent {
                if store.isAgentPaused(actor.id) {
                    AgentPausedBadge()
                } else if store.isAgentWorking(actor.id) {
                    Text("Working")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AwenTheme.onlineGreen)
                }
            }
            if let emoji = actor.statusEmoji, !emoji.isEmpty {
                Text(emoji)
                    .font(.caption)
            }
            Spacer()
            if actor.isDndActive() {
                Image(systemName: "moon.zzz.fill")
                    .font(.caption2)
                    .foregroundStyle(AwenTheme.amber)
            }
            Text("@\(actor.handle)")
                .font(.caption)
                .foregroundStyle(AwenTheme.textMuted)
                .lineLimit(1)
        }
    }
}

/// One channel or DM in a list: icon / presence, name (bold when unread), mute and
/// live-Jam indicators, unread count, and a star / notifications context menu.
struct ChannelRow: View {
    @Environment(AppStore.self) private var store
    let channel: Channel
    /// Highlight the open channel. Only meaningful beside a detail column (iPad);
    /// on iPhone the list is never visible next to the open channel.
    var showsSelection = false

    var body: some View {
        let ch = channel
        let unread = store.unreadByChannel[ch.id] ?? 0
        let hasJam = store.activeJamByChannel[ch.id] != nil
        let notifLevel = store.notificationLevel(for: ch.id)
        let isStarred = store.isChannelStarred(ch.id)
        let isSelected = showsSelection && store.detailDestination == .channel && ch.id == store.activeChannelId
        let dmPeer = store.dmPeerActor(for: ch)

        Button {
            Task { await store.selectChannel(ch.id) }
        } label: {
            HStack(spacing: 10) {
                if ch.isDM {
                    if let peer = dmPeer {
                        ActorAvatarView(
                            name: peer.displayName,
                            avatarUrl: peer.avatarUrl,
                            isAgent: peer.isAgent,
                            size: 24,
                            showPresence: true,
                            isOnline: store.isActorOnline(peer.id),
                            isDnd: peer.isDndActive(),
                            presenceBorderColor: AwenTheme.bgMain
                        )
                    } else {
                        Image(systemName: ch.isGroupDM ? "person.2" : "bubble.left")
                            .font(.caption)
                            .foregroundStyle(AwenTheme.textSecondary)
                            .frame(width: 24)
                    }
                } else {
                    Image(systemName: ch.isPrivate ? "lock" : "number")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(unread > 0 ? AwenTheme.textPrimary : AwenTheme.textMuted)
                        .frame(width: 18)
                }

                Text(ch.name)
                    .fontWeight(isSelected || unread > 0 ? .semibold : .regular)
                    .foregroundStyle(
                        notifLevel == .muted ? AwenTheme.textMuted
                            : (unread > 0 || isSelected ? AwenTheme.textPrimary : AwenTheme.textSecondary)
                    )
                    .lineLimit(1)

                if let peerEmoji = dmPeer?.statusEmoji, !peerEmoji.isEmpty {
                    Text(peerEmoji)
                        .font(.caption)
                }

                Spacer()

                if notifLevel == .muted {
                    Image(systemName: "bell.slash")
                        .font(.caption2)
                        .foregroundStyle(AwenTheme.textMuted)
                } else if notifLevel == .mentions {
                    Image(systemName: "bell.badge")
                        .font(.caption2)
                        .foregroundStyle(AwenTheme.textSecondary)
                }

                if hasJam {
                    Image(systemName: "waveform")
                        .font(.caption)
                        .foregroundStyle(AwenTheme.onlineGreen)
                }

                if store.hasDraft(in: ch.id) {
                    Image(systemName: "pencil")
                        .font(.caption2)
                        .foregroundStyle(AwenTheme.accent)
                        .accessibilityLabel("Unsent draft")
                }

                if unread > 0 {
                    CountBadge(count: unread, tint: notifLevel == .muted ? AwenTheme.textMuted : AwenTheme.accent)
                }
            }
        }
        .listRowBackground(isSelected ? AwenTheme.bgActive : Color.clear)
        .contextMenu {
            Button {
                Task { await store.toggleStar(channelId: ch.id) }
            } label: {
                Label(isStarred ? "Unstar" : "Star Channel", systemImage: isStarred ? "star.slash" : "star")
            }

            Menu {
                ForEach(ChannelNotifLevel.allCases, id: \.self) { level in
                    Button {
                        Task { await store.setChannelNotificationLevel(channelId: ch.id, level: level) }
                    } label: {
                        Label(
                            level.displayName,
                            systemImage: notifLevel == level ? "checkmark" : "bell"
                        )
                    }
                }
            } label: {
                Label("Notifications", systemImage: "bell")
            }
        }
    }
}

/// Small filled capsule with a count.
struct CountBadge: View {
    let count: Int
    let tint: Color

    var body: some View {
        Text("\(count)")
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint, in: Capsule())
            .foregroundStyle(.white)
    }
}
