import AwenKit
import SwiftUI

/// iPhone Home tab: glanceable shortcut cards, then Unreads, Starred, Channels and
/// Direct Messages in a dense, plain list. Read rows are dimmed and unread rows are
/// bold, so what needs attention stands out.
struct PhoneHomeView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage("home.section.starred.expanded") private var starredExpanded = true
    @AppStorage("home.section.channels.expanded") private var channelsExpanded = true
    @AppStorage("home.section.dms.expanded") private var dmsExpanded = true

    private let accent = AwenTheme.accent

    // Unread channels and DMs are pulled up into Unreads and not repeated below.
    private var unreadChannels: [Channel] {
        store.channels.filter { (store.unreadByChannel[$0.id] ?? 0) > 0 && $0.archivedAt == nil }
    }

    private func isUnread(_ ch: Channel) -> Bool {
        (store.unreadByChannel[ch.id] ?? 0) > 0
    }

    var body: some View {
        VStack(spacing: 0) {
            ConnectionStatusBannerView()
            List {
            shortcutCards
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 8, trailing: 0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

            if !unreadChannels.isEmpty {
                Section {
                    ForEach(unreadChannels) { ChannelRow(channel: $0) }
                } header: {
                    sectionHeader("Unreads")
                }
            }

            let starred = store.starredChannels.filter { !isUnread($0) }
            if !starred.isEmpty {
                Section {
                    if starredExpanded {
                        ForEach(starred) { ChannelRow(channel: $0) }
                    }
                } header: {
                    sectionHeader("Starred", isExpanded: $starredExpanded)
                }
            }

            Section {
                if channelsExpanded {
                    ForEach(store.nonStarredPublicPrivateChannels.filter { !isUnread($0) }) {
                        ChannelRow(channel: $0)
                    }
                    addRow("Add channel", systemImage: "plus") { store.showNewChannel = true }
                }
            } header: {
                sectionHeader("Channels", isExpanded: $channelsExpanded)
            }

            Section {
                if dmsExpanded {
                    ForEach(store.nonStarredDMChannels.filter { !isUnread($0) }) {
                        ChannelRow(channel: $0)
                    }
                    addRow("New message", systemImage: "square.and.pencil") { store.showGroupDMPicker = true }
                }
            } header: {
                sectionHeader("Direct Messages", isExpanded: $dmsExpanded)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // List buttons otherwise take the accent color, making every row look like a link.
        .tint(AwenTheme.textPrimary)
        }
        .background(AwenTheme.bgMain.ignoresSafeArea())
        .navigationTitle(store.activeWorkspace?.name ?? "Awen")
        #if os(iOS)
        .toolbarBackground(AwenTheme.bgMain, for: .navigationBar)
        #endif
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .topBarLeading) {
                workspaceSwitcher
            }
            #endif
        }
        .profileMenuToolbar()
        .task { await refreshCounts() }
        .refreshable { await refreshCounts() }
        // The socket sleeps while the app is in the background, so a Jam started
        // meanwhile is missed; re-check whenever the app comes back.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refreshCounts() } }
        }
    }

    private func refreshCounts() async {
        async let threads: Void = store.loadThreads()
        async let later: Void = store.loadBookmarks()
        async let reminders: Void = store.refreshRemindersAndScheduled()
        async let jams: Void = store.refreshActiveJams()
        _ = await (threads, later, reminders, jams)
    }

    // MARK: Shortcut cards

    private var shortcutCards: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                card("Threads", systemImage: "text.bubble", detail: countText(store.unreadThreadsCount, "new"),
                     highlighted: store.unreadThreadsCount > 0) {
                    store.detailDestination = .threads
                    store.showDetail()
                }

                jamsCard

                card("Later", systemImage: "bookmark", detail: countText(store.bookmarks.count, "saved")) {
                    store.detailDestination = .later
                    store.showDetail()
                }

                let reminderTotal = store.reminders.count + store.scheduledMessages.count
                card("Reminders", systemImage: "clock", detail: countText(reminderTotal, "upcoming")) {
                    store.showRemindersAndScheduled = true
                }
            }
            .padding(.horizontal, 16)
        }
    }

    /// Awen's answer to Huddles: shows how many Jams are live right now and jumps
    /// straight into one.
    private var jamsCard: some View {
        let live = store.liveJams
        return Menu {
            if live.isEmpty {
                Text("No live Syncs. Start one from any channel with the waveform button.")
            } else {
                ForEach(live, id: \.jam.id) { item in
                    Button {
                        Task {
                            await store.selectChannel(item.channel.id)
                            await store.startOrJoinJam()
                            store.showJamSheet = true
                        }
                    } label: {
                        Label(
                            item.jam.title.isEmpty ? "#\(item.channel.name)" : "\(item.jam.title) · #\(item.channel.name)",
                            systemImage: "waveform"
                        )
                    }
                }
            }
        } label: {
            cardLabel("Syncs", systemImage: "waveform", detail: "\(live.count) live", highlighted: !live.isEmpty, live: !live.isEmpty)
        }
        .buttonStyle(.plain)
    }

    private func countText(_ n: Int, _ noun: String) -> String {
        "\(n) \(noun)"
    }

    private func card(
        _ title: String,
        systemImage: String,
        detail: String,
        highlighted: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            cardLabel(title, systemImage: systemImage, detail: detail, highlighted: highlighted)
        }
        .buttonStyle(.plain)
    }

    private func cardLabel(
        _ title: String,
        systemImage: String,
        detail: String,
        highlighted: Bool,
        live: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(live ? AwenTheme.onlineGreen : (highlighted ? accent : AwenTheme.textPrimary.opacity(0.85)))
                .symbolEffect(.variableColor.iterative, isActive: live)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AwenTheme.textPrimary)
            Text(detail)
                .font(.caption)
                .foregroundStyle(highlighted ? AwenTheme.textPrimary : AwenTheme.textSecondary)
        }
        .frame(width: 104, alignment: .leading)
        .padding(12)
        .background(AwenTheme.bgSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(live ? AwenTheme.onlineGreen.opacity(0.55) : AwenTheme.border, lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: Rows & headers

    private func sectionHeader(_ title: String, isExpanded: Binding<Bool>? = nil) -> some View {
        Button {
            guard let isExpanded else { return }
            withAnimation(.snappy) { isExpanded.wrappedValue.toggle() }
        } label: {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if let isExpanded {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded.wrappedValue ? 0 : -90))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textCase(nil)
        .accessibilityAddTraits(isExpanded == nil ? [] : .isButton)
        .accessibilityValue(isExpanded.map { $0.wrappedValue ? "Expanded" : "Collapsed" } ?? "")
    }

    private func addRow(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.caption)
                    .frame(width: 18)
                Text(title)
            }
            .foregroundStyle(AwenTheme.textMuted)
        }
        .listRowBackground(Color.clear)
    }

    // MARK: Workspace switcher

    private var workspaceSwitcher: some View {
        Menu {
            ForEach(store.workspaces) { ws in
                Button {
                    Task { await store.switchWorkspace(ws) }
                } label: {
                    if ws.id == store.activeWorkspace?.id {
                        Label(ws.name, systemImage: "checkmark")
                    } else {
                        Text(ws.name)
                    }
                }
            }
        } label: {
            Text(String((store.activeWorkspace?.name ?? "A").prefix(1)).uppercased())
                .font(.subheadline.bold())
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .accessibilityLabel("Workspace: \(store.activeWorkspace?.name ?? ""). Switch workspace")
    }
}
