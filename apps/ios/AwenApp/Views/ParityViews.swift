import AwenKit
import QuickLook
import SwiftUI

// MARK: - Channel Details Sheet (Pins, Members, Shared Files)

struct ChannelDetailsSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let channel: Channel

    enum Tab: String, CaseIterable, Identifiable {
        case pins = "Pins"
        case members = "Members"
        case files = "Files"
        var id: String { rawValue }
    }

    @State private var selectedTab: Tab = .pins
    @State private var showAddMember = false
    @State private var inspectedAgent: Actor?
    @State private var inspectedMember: Actor?
    @State private var quickLookURL: URL?
    @State private var loadingFileId: String?
    @State private var savingAutonomyAgentIds: Set<String> = []
    @State private var autonomyError: String?

    private var nonMemberActors: [Actor] {
        let memberIds = Set(store.channelMembers.map { $0.actor.id })
        return store.actors.filter { !$0.isRevoked && !memberIds.contains($0.id) }
    }

    private var activeAgentIds: [String] {
        store.channelMembers
            .filter { $0.actor.isAgent && !$0.actor.isRevoked }
            .map { $0.actor.id }
            .sorted()
    }

    private var activeAgentIdsKey: String {
        "\(channel.id):\(activeAgentIds.joined(separator: ","))"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !channel.topic.isEmpty {
                    Text(channel.topic)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                }

                Picker("Details Tab", selection: $selectedTab) {
                    ForEach(Tab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding()

                switch selectedTab {
                case .pins:
                    pinsList
                case .members:
                    membersList
                case .files:
                    filesList
                }
            }
            .navigationTitle(channel.isDM ? channel.name : "#\(channel.name)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: channel.id) {
                await store.loadChannelDetails(channelId: channel.id)
            }
            .task(id: activeAgentIdsKey) {
                await store.loadChannelAgentAutonomy(channelId: channel.id, agentActorIds: activeAgentIds)
            }
            .sheet(item: $inspectedAgent) { agent in
                AgentProfileSheetView(agent: agent)
            }
            .sheet(item: $inspectedMember) { member in
                MemberProfileSheetView(member: member)
            }
            .sheet(isPresented: $showAddMember) {
                NavigationStack {
                    List(nonMemberActors) { actor in
                        Button {
                            Task {
                                await store.addChannelMember(channelId: channel.id, actorId: actor.id)
                                showAddMember = false
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(store.isActorOnline(actor.id) ? Color.green : Color.gray.opacity(0.45))
                                    .frame(width: 8, height: 8)
                                Text(actor.displayName)
                                    .foregroundStyle(.primary)
                                if actor.isAgent {
                                    AgentAIBadge()
                                }
                                Spacer()
                                Text("@\(actor.handle)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .tint(.primary)
                    .navigationTitle("Add Member")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showAddMember = false }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var pinsList: some View {
        if store.channelPins.isEmpty {
            ContentUnavailableView(
                "No Pinned Messages",
                systemImage: "pin.slash",
                description: Text("Pin important messages from the channel timeline to keep them here.")
            )
        } else {
            List {
                ForEach(store.channelPins) { pin in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(store.actorsById[pin.message.authorId]?.displayName ?? pin.message.authorId)
                                .font(.subheadline.bold())
                            Spacer()
                            Text(Date(timeIntervalSince1970: TimeInterval(pin.pinnedAt)), style: .date)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(pin.message.body)
                            .font(.body)
                            .lineLimit(4)
                        HStack {
                            Button("Jump to Message") {
                                Task {
                                    await store.jumpToMessage(
                                        channelId: pin.channelId,
                                        seq: pin.message.seq,
                                        messageId: pin.messageId
                                    )
                                    dismiss()
                                }
                            }
                            .font(.caption.bold())
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Spacer()

                            Button(role: .destructive) {
                                Task { await store.togglePin(message: pin.message) }
                            } label: {
                                Label("Unpin", systemImage: "pin.slash")
                                    .font(.caption)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    @ViewBuilder
    private var membersList: some View {
        let agentMembers = store.channelMembers.filter { $0.actor.isAgent }
        let humanMembers = store.channelMembers.filter { !$0.actor.isAgent }

        List {
            if !channel.isDM && !nonMemberActors.isEmpty {
                Section {
                    Button {
                        showAddMember = true
                    } label: {
                        Label("Add Member to Channel", systemImage: "person.badge.plus")
                    }
                }
            }

            if !agentMembers.isEmpty {
                Section("AI Agents (\(agentMembers.count))") {
                    if let err = autonomyError {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    ForEach(agentMembers) { member in
                        let profile = store.agentProfilesById[member.actor.id]
                        let autonomyInfo = store.cachedChannelAutonomy(agentActorId: member.actor.id, channelId: channel.id)
                        let profileAutonomy = profile?.autonomy ?? autonomyInfo?.profileAutonomy ?? AgentAutonomy.onRequest.rawValue
                        let currentOverride = autonomyInfo?.override ?? ""
                        let effectiveAutonomy = currentOverride.isEmpty ? profileAutonomy : currentOverride
                        let canManage = store.canManageAgent(member.actor) && !member.actor.isRevoked
                        let isSavingAutonomy = savingAutonomyAgentIds.contains(member.actor.id)

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 10) {
                                Button {
                                    inspectedAgent = member.actor
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "cpu")
                                            .font(.body)
                                            .foregroundStyle(.cyan)
                                            .frame(width: 18)

                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(member.actor.displayName)
                                                    .font(.subheadline.bold())
                                                    .foregroundStyle(.primary)
                                                AgentAIBadge()
                                                if store.isAgentPaused(member.actor.id) {
                                                    AgentPausedBadge()
                                                } else if store.isAgentWorking(member.actor.id) {
                                                    Text("Working")
                                                        .font(.caption2.weight(.semibold))
                                                        .foregroundStyle(.green)
                                                }
                                            }
                                            Text(
                                                "@\(member.actor.handle) · \(AgentAutonomy.displayName(for: effectiveAutonomy))\(currentOverride.isEmpty ? "" : " (override)")"
                                            )
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                            if let summary = profile?.roleSummary, !summary.isEmpty {
                                                Text(summary)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if !channel.isDM && member.actor.id != store.me?.id {
                                    Button(role: .destructive) {
                                        Task { await store.removeChannelMember(channelId: channel.id, actorId: member.actor.id) }
                                    } label: {
                                        Image(systemName: "person.badge.minus")
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            if canManage {
                                HStack(spacing: 8) {
                                    Text("Channel autonomy")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if isSavingAutonomy {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                    Picker(
                                        "Channel autonomy",
                                        selection: Binding(
                                            get: { currentOverride },
                                            set: { newValue in
                                                guard newValue != currentOverride else { return }
                                                Task {
                                                    await updateAgentChannelAutonomy(
                                                        agentActorId: member.actor.id,
                                                        nextValue: newValue
                                                    )
                                                }
                                            }
                                        )
                                    ) {
                                        Text("Default (\(AgentAutonomy.displayName(for: profileAutonomy)))").tag("")
                                        ForEach(AgentAutonomy.allCases) { opt in
                                            Text(opt.displayName).tag(opt.rawValue)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                    .labelsHidden()
                                    .disabled(isSavingAutonomy)
                                }
                                .padding(.leading, 28)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section("Members (\(humanMembers.count))") {
                ForEach(humanMembers) { member in
                    HStack(spacing: 10) {
                        Button {
                            inspectedMember = member.actor
                        } label: {
                            HStack(spacing: 10) {
                                ActorAvatarView(
                                    name: member.actor.displayName,
                                    avatarUrl: member.actor.avatarUrl,
                                    isAgent: false,
                                    size: 32,
                                    showPresence: true,
                                    isOnline: store.isActorOnline(member.actor.id),
                                    isDnd: member.actor.isDndActive(),
                                    presenceBorderColor: AwenTheme.bgSurface
                                )
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(member.actor.displayName)
                                            .font(.subheadline.bold())
                                            .foregroundStyle(AwenTheme.textPrimary)
                                        if member.role != "member" {
                                            Text(member.role.uppercased())
                                                .font(.caption2.bold())
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(AwenTheme.bgCard, in: Capsule())
                                                .foregroundStyle(AwenTheme.textSecondary)
                                        }
                                    }
                                    let status = member.actor.formattedStatus
                                    if !status.isEmpty {
                                        Text(status)
                                            .font(.caption)
                                            .foregroundStyle(AwenTheme.textSecondary)
                                            .lineLimit(1)
                                    } else {
                                        Text("@\(member.actor.handle)")
                                            .font(.caption)
                                            .foregroundStyle(AwenTheme.textSecondary)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if !channel.isDM && member.actor.id != store.me?.id {
                            Button(role: .destructive) {
                                Task { await store.removeChannelMember(channelId: channel.id, actorId: member.actor.id) }
                            } label: {
                                Image(systemName: "person.badge.minus")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .tint(.primary)
    }

    @ViewBuilder
    private var filesList: some View {
        if store.channelFiles.isEmpty {
            ContentUnavailableView(
                "No Shared Files",
                systemImage: "doc.text.magnifyingglass",
                description: Text("Images and files shared in this channel will appear here.")
            )
        } else {
            List(store.channelFiles) { file in
                Button {
                    if file.isImage {
                        dismiss()
                        store.lightboxAttachment = file
                    } else {
                        Task { await previewChannelFile(file) }
                    }
                } label: {
                    HStack(spacing: 12) {
                        if file.isImage, let urlStr = file.downloadUrl, let url = URL(string: urlStr) {
                            AsyncImage(url: url) { img in
                                img.resizable().scaledToFill()
                            } placeholder: {
                                Color.white.opacity(0.08)
                            }
                            .frame(width: 46, height: 46)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        } else {
                            RoundedRectangle(cornerRadius: 8)
                                .fill(AwenTheme.accentSoft)
                                .frame(width: 46, height: 46)
                                .overlay(
                                    Group {
                                        if loadingFileId == file.id {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Image(systemName: AttachmentFormatting.iconName(for: file))
                                                .foregroundStyle(AwenTheme.accent)
                                        }
                                    }
                                )
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text(file.filename)
                                .font(.subheadline.bold())
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(ByteCountFormatter.string(fromByteCount: file.byteSize, countStyle: .file))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(Date(timeIntervalSince1970: TimeInterval(file.createdAt)), style: .date)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
            .quickLookPreview($quickLookURL)
        }
    }

    private func previewChannelFile(_ file: Attachment) async {
        guard let urlStr = file.downloadUrl, let remoteURL = URL(string: urlStr) else { return }
        loadingFileId = file.id
        defer { loadingFileId = nil }
        let safeName = file.filename.replacingOccurrences(of: "/", with: "_")
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("awen-attachments", isDirectory: true)
            .appendingPathComponent(file.id, isDirectory: true)
        let localURL = cacheDir.appendingPathComponent(safeName)
        if FileManager.default.fileExists(atPath: localURL.path) {
            quickLookURL = localURL
            return
        }
        do {
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let (data, _) = try await URLSession.shared.data(from: remoteURL)
            try data.write(to: localURL, options: .atomic)
            quickLookURL = localURL
        } catch {
            store.showNotice("Couldn't open \(file.filename): \(error.localizedDescription)")
        }
    }

    private func updateAgentChannelAutonomy(agentActorId: String, nextValue: String) async {
        guard !savingAutonomyAgentIds.contains(agentActorId) else { return }
        savingAutonomyAgentIds.insert(agentActorId)
        autonomyError = nil
        defer { savingAutonomyAgentIds.remove(agentActorId) }
        do {
            _ = try await store.setAgentChannelAutonomy(
                actorId: agentActorId,
                channelId: channel.id,
                autonomy: nextValue.isEmpty ? nil : nextValue
            )
        } catch {
            autonomyError = error.localizedDescription
        }
    }
}

// MARK: - Global Threads View

struct ThreadsView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        Group {
            if store.threads.isEmpty {
                ContentUnavailableView(
                    "No Threads Yet",
                    systemImage: "text.bubble",
                    description: Text("Threads you participate in will show up here.")
                )
            } else {
                List(store.threads) { thread in
                    Button {
                        Task {
                            await store.jumpToMessage(
                                channelId: thread.channelId,
                                seq: thread.root.seq,
                                messageId: thread.root.id
                            )
                            store.openThreadRoot = thread.root
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                if thread.unread {
                                    Circle()
                                        .fill(Color.indigo)
                                        .frame(width: 8, height: 8)
                                }
                                Text(thread.channelKind == "dm" || thread.channelKind == "group_dm" ? thread.channelName : "#\(thread.channelName)")
                                    .font(.caption.bold())
                                    .foregroundStyle(.indigo)
                                Spacer()
                                Text("\(thread.root.replyCount) \(thread.root.replyCount == 1 ? "reply" : "replies")")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            Text(store.actorsById[thread.root.authorId]?.displayName ?? thread.root.authorId)
                                .font(.subheadline.bold())
                                .foregroundStyle(.primary)
                            Text(thread.root.body)
                                .font(.body)
                                .foregroundStyle(.primary)
                                .lineLimit(2)

                            if let latest = thread.recentReplies.last {
                                HStack(spacing: 4) {
                                    Text(store.actorsById[latest.authorId]?.displayName ?? latest.authorId)
                                        .font(.caption.bold())
                                        .foregroundStyle(.secondary)
                                    Text(latest.body)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .padding(.top, 2)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle("Threads")
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    Task { await store.loadThreads() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .task { await store.loadThreads() }
    }
}

// MARK: - Activity View

struct ActivityView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        Group {
            if store.activityItems.isEmpty {
                ContentUnavailableView(
                    "All Caught Up",
                    systemImage: "bell.slash",
                    description: Text("Mentions and reactions to your messages will appear here.")
                )
            } else {
                List(store.activityItems) { item in
                    Button {
                        Task {
                            await store.jumpToMessage(
                                channelId: item.channelId,
                                seq: item.message.seq,
                                messageId: item.message.id
                            )
                        }
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Group {
                                if item.kind == "reaction", let emoji = item.emoji, !emoji.isEmpty {
                                    Text(emoji)
                                        .font(.title3)
                                } else {
                                    Image(systemName: "at")
                                        .font(.headline)
                                        .foregroundStyle(.indigo)
                                }
                            }
                            .frame(width: 28, height: 28)

                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    let actorName = store.actorsById[item.actorId]?.displayName ?? item.actorId
                                    Text(item.kind == "reaction" ? "\(actorName) reacted" : "\(actorName) mentioned you")
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text(Date(timeIntervalSince1970: TimeInterval(item.createdAt)), style: .relative)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Text(item.channelKind == "dm" || item.channelKind == "group_dm" ? item.channelName : "#\(item.channelName)")
                                    .font(.caption)
                                    .foregroundStyle(.indigo)
                                Text(item.message.body)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle("Activity")
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    Task { await store.loadActivity() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .task { await store.loadActivity() }
    }
}

// MARK: - Later (Bookmarks) View

struct LaterView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        Group {
            if store.bookmarks.isEmpty {
                ContentUnavailableView(
                    "Nothing Saved for Later",
                    systemImage: "bookmark",
                    description: Text("Use Save for Later on any message to bookmark it here.")
                )
            } else {
                List {
                    ForEach(store.bookmarks) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(item.channelKind == "dm" || item.channelKind == "group_dm" ? item.channelName : "#\(item.channelName)")
                                    .font(.caption.bold())
                                    .foregroundStyle(.indigo)
                                Spacer()
                                Text(Date(timeIntervalSince1970: TimeInterval(item.createdAt)), style: .date)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text(store.actorsById[item.message.authorId]?.displayName ?? item.message.authorId)
                                .font(.subheadline.bold())
                            Text(item.message.body)
                                .font(.body)
                                .lineLimit(3)

                            HStack {
                                Button("Jump to Message") {
                                    Task {
                                        await store.jumpToMessage(
                                            channelId: item.channelId,
                                            seq: item.message.seq,
                                            messageId: item.messageId
                                        )
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Spacer()

                                Button(role: .destructive) {
                                    Task { await store.removeBookmark(messageId: item.messageId) }
                                } label: {
                                    Label("Remove", systemImage: "bookmark.slash")
                                        .font(.caption)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .navigationTitle("Later")
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    Task { await store.loadBookmarks() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .task { await store.loadBookmarks() }
    }
}

// MARK: - Group DM Multi-User Picker Sheet

struct GroupDMPickerSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""
    @State private var selectedActorIds: Set<String> = []

    private var candidates: [Actor] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.actors.filter { actor in
            guard !actor.isRevoked, actor.id != store.me?.id else { return false }
            if q.isEmpty { return true }
            return actor.displayName.lowercased().contains(q) || actor.handle.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !selectedActorIds.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(selectedActorIds).sorted(), id: \.self) { id in
                                if let actor = store.actorsById[id] {
                                    HStack(spacing: 4) {
                                        Text(actor.displayName)
                                            .font(.caption.bold())
                                        Button {
                                            selectedActorIds.remove(id)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.caption)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.indigo.opacity(0.25), in: Capsule())
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    }
                }

                List(candidates) { actor in
                    let isSelected = selectedActorIds.contains(actor.id)
                    Button {
                        if isSelected {
                            selectedActorIds.remove(actor.id)
                        } else {
                            selectedActorIds.insert(actor.id)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isSelected ? .indigo : .secondary)
                            Circle()
                                .fill(store.isActorOnline(actor.id) ? Color.green : Color.gray.opacity(0.45))
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Text(actor.displayName)
                                        .foregroundStyle(.primary)
                                    if actor.isAgent {
                                        AgentAIBadge()
                                    }
                                }
                                Text("@\(actor.handle)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let emoji = actor.statusEmoji, !emoji.isEmpty {
                                Text(emoji)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .searchable(text: $searchText, prompt: "Search people or AI agents")
            .navigationTitle(selectedActorIds.count > 1 ? "New Group DM" : "New Direct Message")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(selectedActorIds.count > 1 ? "Start Group DM" : "Start DM") {
                        let ids = Array(selectedActorIds)
                        Task {
                            await store.openDM(with: ids)
                            dismiss()
                        }
                    }
                    .disabled(selectedActorIds.isEmpty)
                }
            }
        }
    }
}

// MARK: - Status & Do Not Disturb Sheet

struct StatusAndDNDSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var statusEmoji = ""
    @State private var statusText = ""

    private let presets: [(String, String)] = [
        ("🎯", "Focusing"),
        ("📅", "In a meeting"),
        ("🚗", "Commuting"),
        ("🍽️", "Lunch"),
        ("🌴", "Vacationing"),
        ("🏡", "Working remotely"),
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section("Custom Status") {
                    HStack(spacing: 10) {
                        TextField("Emoji", text: $statusEmoji)
                            .frame(width: 56)
                            .multilineTextAlignment(.center)
                            .padding(6)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        TextField("What's your status?", text: $statusText)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(presets, id: \.1) { emoji, text in
                                Button {
                                    statusEmoji = emoji
                                    statusText = text
                                } label: {
                                    Text("\(emoji) \(text)")
                                        .font(.caption)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(Color.white.opacity(0.08), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    HStack {
                        Button("Save Status") {
                            Task {
                                await store.updateStatus(text: statusText, emoji: statusEmoji)
                                dismiss()
                            }
                        }
                        .buttonStyle(.borderedProminent)

                        Spacer()

                        Button("Clear Status", role: .destructive) {
                            statusEmoji = ""
                            statusText = ""
                            Task {
                                await store.updateStatus(text: "", emoji: "")
                                dismiss()
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }

                Section("Do Not Disturb") {
                    if store.isDndActive {
                        HStack {
                            Label(
                                "Active until \(Date(timeIntervalSince1970: TimeInterval(store.dndUntil)), style: .time)",
                                systemImage: "moon.zzz.fill"
                            )
                            .foregroundStyle(.orange)
                            Spacer()
                            Button("Turn Off") {
                                Task { await store.setDndUntil(0) }
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
                        Text("Notifications are currently enabled.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Button("Pause for 30 minutes") {
                        Task { await store.setDnd(minutes: 30) }
                    }
                    Button("Pause for 1 hour") {
                        Task { await store.setDnd(minutes: 60) }
                    }
                    Button("Pause for 2 hours") {
                        Task { await store.setDnd(minutes: 120) }
                    }
                    Button("Pause until tomorrow 9:00 AM") {
                        let cal = Calendar.current
                        let tomorrow = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86_400)
                        let target = cal.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
                        Task { await store.setDndUntil(Int64(target.timeIntervalSince1970)) }
                    }
                    if store.isDndActive {
                        Button("Resume Notifications (Off)", role: .destructive) {
                            Task { await store.setDndUntil(0) }
                        }
                    }
                }
            }
            .navigationTitle("Status & DND")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                statusEmoji = store.me?.statusEmoji ?? ""
                statusText = store.me?.statusText ?? ""
            }
        }
    }
}

// MARK: - Reminders & Scheduled Messages Sheet

struct RemindersAndScheduledSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var reminderText = ""
    @State private var reminderDate = Date().addingTimeInterval(15 * 60)
    @State private var selectedChannelId = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Quick Reminder") {
                    TextField("Remind me to…", text: $reminderText)

                    if !store.channels.isEmpty {
                        Picker("Channel", selection: $selectedChannelId) {
                            ForEach(store.orderedChannels) { ch in
                                Text(ch.isDM ? ch.name : "#\(ch.name)").tag(ch.id)
                            }
                        }
                    }

                    DatePicker(
                        "When",
                        selection: $reminderDate,
                        in: Date().addingTimeInterval(60)...,
                        displayedComponents: [.date, .hourAndMinute]
                    )

                    HStack(spacing: 8) {
                        Button("15m") { reminderDate = Date().addingTimeInterval(15 * 60) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button("1h") { reminderDate = Date().addingTimeInterval(60 * 60) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button("Tomorrow 9am") {
                            let cal = Calendar.current
                            let tmrw = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86_400)
                            reminderDate = cal.date(bySettingHour: 9, minute: 0, second: 0, of: tmrw) ?? tmrw
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Button {
                        let cid = selectedChannelId.isEmpty ? (store.activeChannelId ?? store.channels.first?.id ?? "") : selectedChannelId
                        let text = reminderText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cid.isEmpty, !text.isEmpty else { return }
                        reminderText = ""
                        Task {
                            await store.createReminder(
                                channelId: cid,
                                text: text,
                                remindAt: Int64(reminderDate.timeIntervalSince1970)
                            )
                        }
                    } label: {
                        Label("Add Reminder", systemImage: "plus.circle.fill")
                    }
                    .disabled(reminderText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                Section("Active Reminders (\(store.reminders.count))") {
                    if store.reminders.isEmpty {
                        Text("No active reminders.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.reminders) { rem in
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(rem.text)
                                        .font(.subheadline.bold())
                                    HStack(spacing: 6) {
                                        if let ch = store.channelsById[rem.channelId] {
                                            Text(ch.isDM ? ch.name : "#\(ch.name)")
                                                .font(.caption)
                                                .foregroundStyle(.indigo)
                                        }
                                        Text(Date(timeIntervalSince1970: TimeInterval(rem.remindAt)), style: .relative)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    Task { await store.deleteReminder(id: rem.id) }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                Section("Scheduled Messages (\(store.scheduledMessages.count))") {
                    if store.scheduledMessages.isEmpty {
                        Text("No scheduled messages. Use the clock icon in the composer to schedule one.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.scheduledMessages) { sm in
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(sm.body)
                                        .font(.subheadline)
                                        .lineLimit(3)
                                    HStack(spacing: 6) {
                                        if let ch = store.channelsById[sm.channelId] {
                                            Text(ch.isDM ? ch.name : "#\(ch.name)")
                                                .font(.caption)
                                                .foregroundStyle(.indigo)
                                        }
                                        Text(Date(timeIntervalSince1970: TimeInterval(sm.sendAt)), format: .dateTime.month().day().hour().minute())
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    Task { await store.cancelScheduledMessage(id: sm.id) }
                                } label: {
                                    Image(systemName: "xmark.circle")
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Reminders & Scheduled")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                selectedChannelId = store.activeChannelId ?? store.channels.first?.id ?? ""
            }
            .task {
                await store.refreshRemindersAndScheduled()
            }
        }
    }
}

// MARK: - In-App Image Lightbox Modal

struct ImageLightboxView: View {
    @Environment(\.dismiss) private var dismiss
    let attachment: Attachment

    @State private var zoomScale: CGFloat = 1.0
    @State private var lastZoomScale: CGFloat = 1.0

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if let urlStr = attachment.downloadUrl, let url = URL(string: urlStr) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case let .success(image):
                            image
                                .resizable()
                                .scaledToFit()
                                .scaleEffect(zoomScale)
                                .gesture(
                                    MagnificationGesture()
                                        .onChanged { value in
                                            zoomScale = min(max(lastZoomScale * value, 1.0), 5.0)
                                        }
                                        .onEnded { _ in
                                            lastZoomScale = zoomScale
                                        }
                                )
                                .onTapGesture(count: 2) {
                                    withAnimation(.spring()) {
                                        if zoomScale > 1.1 {
                                            zoomScale = 1.0
                                            lastZoomScale = 1.0
                                        } else {
                                            zoomScale = 2.5
                                            lastZoomScale = 2.5
                                        }
                                    }
                                }
                        case .failure:
                            ContentUnavailableView("Unable to Load Image", systemImage: "photo")
                        case .empty:
                            ProgressView().tint(.white)
                        @unknown default:
                            EmptyView()
                        }
                    }
                    .padding()
                } else {
                    ContentUnavailableView("Image Unavailable", systemImage: "photo")
                }
            }
            .navigationTitle(attachment.filename)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .automatic) {
                    Button {
                        withAnimation {
                            zoomScale = max(1.0, zoomScale - 0.5)
                            lastZoomScale = zoomScale
                        }
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    Button {
                        withAnimation {
                            zoomScale = min(5.0, zoomScale + 0.5)
                            lastZoomScale = zoomScale
                        }
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }
                    if let urlStr = attachment.downloadUrl, let url = URL(string: urlStr) {
                        ShareLink(item: url) {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Forward Message Sheet

struct ForwardMessageSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let message: Message

    @State private var selectedChannelId = ""
    @State private var note = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Destination") {
                    Picker("Channel or DM", selection: $selectedChannelId) {
                        ForEach(store.orderedChannels) { ch in
                            Text(ch.isDM ? ch.name : "#\(ch.name)").tag(ch.id)
                        }
                    }
                }

                Section("Add a note (optional)") {
                    TextField("Add context…", text: $note, axis: .vertical)
                        .lineLimit(1 ... 4)
                }

                Section("Message Preview") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(store.actorsById[message.authorId]?.displayName ?? message.authorId)
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        Text(message.body)
                            .font(.subheadline)
                            .lineLimit(5)
                    }
                }
            }
            .navigationTitle("Forward Message")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Forward") {
                        let dest = selectedChannelId
                        guard !dest.isEmpty else { return }
                        Task {
                            await store.forwardMessage(message, toChannelId: dest, note: note)
                            dismiss()
                        }
                    }
                    .disabled(selectedChannelId.isEmpty)
                }
            }
            .onAppear {
                selectedChannelId = store.orderedChannels.first(where: { $0.id != message.channelId })?.id
                    ?? store.orderedChannels.first?.id
                    ?? ""
            }
        }
    }
}

// MARK: - Edit Message Sheet

struct EditMessageSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let message: Message

    @State private var bodyText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Edit Message") {
                    TextField("Message", text: $bodyText, axis: .vertical)
                        .lineLimit(2 ... 8)
                }
            }
            .navigationTitle("Edit Message")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            await store.editMessage(message, newBody: bodyText)
                            dismiss()
                        }
                    }
                    .disabled(bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                bodyText = message.body
            }
        }
    }
}
