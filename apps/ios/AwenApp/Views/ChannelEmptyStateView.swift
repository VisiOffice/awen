import AwenKit
import SwiftUI

/// Compact channel/DM welcome header displayed at the top of a channel's history
/// once all older messages have been loaded (`!hasMoreMessages`).
struct ChannelIntroHeaderView: View {
    @Environment(AppStore.self) private var store
    let channel: Channel

    @State private var showTopicEditor = false
    @State private var showAddPeople = false

    private var dmPeer: Actor? {
        store.dmPeerActor(for: channel)
    }

    private var title: String {
        if channel.isDM {
            return dmPeer?.displayName ?? channel.name
        }
        return "Welcome to #\(channel.name)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let peer = dmPeer {
                Button {
                    store.inspectActor(peer)
                } label: {
                    ActorAvatarView(
                        name: peer.displayName,
                        avatarUrl: peer.avatarUrl,
                        isAgent: peer.isAgent,
                        size: 52,
                        showPresence: true,
                        isOnline: store.isActorOnline(peer.id),
                        isDnd: peer.isDndActive(),
                        presenceBorderColor: AwenTheme.bgMain
                    )
                }
                .buttonStyle(.plain)
            } else {
                channelBadge
            }

            if let peer = dmPeer {
                Button {
                    store.inspectActor(peer)
                } label: {
                    HStack(spacing: 6) {
                        Text(peer.displayName)
                            .font(.title2.bold())
                            .foregroundStyle(AwenTheme.textPrimary)
                        if peer.isAgent {
                            AgentAIBadge()
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AwenTheme.textMuted)
                    }
                }
                .buttonStyle(.plain)
            } else {
                Text(title)
                    .font(.title2.bold())
                    .foregroundStyle(AwenTheme.textPrimary)
            }

            descriptionText
                .font(.subheadline)
                .foregroundStyle(AwenTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if !channel.isDM {
                HStack(spacing: 8) {
                    introPill(title: "Invite teammates", systemImage: "person.badge.plus") {
                        showAddPeople = true
                    }
                    introPill(
                        title: channel.topic.isEmpty ? "Add topic" : "Edit topic",
                        systemImage: "pencil"
                    ) {
                        showTopicEditor = true
                    }
                }
                .padding(.top, 2)
            }

            Rectangle()
                .fill(AwenTheme.border)
                .frame(height: 1)
                .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 8)
        .sheet(isPresented: $showTopicEditor) {
            ChannelTopicEditorSheet(channel: channel)
                .presentationDetents([.medium])
        }
        .sheet(isPresented: $showAddPeople) {
            ChannelAddPeopleSheet(channel: channel)
        }
    }

    @ViewBuilder
    private var descriptionText: some View {
        if !channel.topic.isEmpty {
            Text(channel.topic)
        } else if channel.isGroupDM {
            Text("This is the beginning of this group conversation.")
        } else if channel.isDM {
            Text("This is the beginning of your direct conversation with \(dmPeer?.displayName ?? channel.name).")
        } else {
            Text("This is the beginning of the #\(channel.name) channel.\(channel.isPrivate ? " Only invited members can see it." : "")")
        }
    }

    private var channelBadge: some View {
        let symbol = channel.isGroupDM ? "person.2.fill" : (channel.isPrivate ? "lock.fill" : "number")
        return RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(AwenTheme.bgCard)
            .frame(width: 52, height: 52)
            .overlay(
                Image(systemName: symbol)
                    .font(.title2.bold())
                    .foregroundStyle(AwenTheme.accent)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(AwenTheme.borderStrong, lineWidth: 1)
            )
    }

    private func introPill(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(AwenTheme.textSecondary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(AwenTheme.bgSurface, in: Capsule())
                .overlay(Capsule().strokeBorder(AwenTheme.borderStrong, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}

/// Shown at the bottom of a channel's timeline when it has loaded and has no messages:
/// a big channel header plus quick actions to set it up (topic, people, Sync).
struct ChannelEmptyStateView: View {
    @Environment(AppStore.self) private var store
    let channel: Channel

    @State private var showTopicEditor = false
    @State private var showAddPeople = false

    private var dmPeer: Actor? {
        store.dmPeerActor(for: channel)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            icon

            if let peer = dmPeer {
                Button {
                    store.inspectActor(peer)
                } label: {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.title.bold())
                            .foregroundStyle(AwenTheme.textPrimary)
                            .lineLimit(2)
                        if peer.isAgent {
                            AgentAIBadge()
                        }
                    }
                }
                .buttonStyle(.plain)
            } else {
                Text(title)
                    .font(.title.bold())
                    .foregroundStyle(AwenTheme.textPrimary)
                    .lineLimit(2)
            }

            subtitle
                .font(.subheadline)
                .foregroundStyle(AwenTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if !channel.isDM, !channel.topic.isEmpty {
                Text(channel.topic)
                    .font(.subheadline)
                    .foregroundStyle(AwenTheme.textPrimary.opacity(0.88))
                    .padding(.vertical, 2)
            }

            actions
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.bottom, 8)
        .sheet(isPresented: $showTopicEditor) {
            ChannelTopicEditorSheet(channel: channel)
                .presentationDetents([.medium])
        }
        .sheet(isPresented: $showAddPeople) {
            ChannelAddPeopleSheet(channel: channel)
        }
    }

    // MARK: Header

    private var title: String {
        if channel.isDM {
            return dmPeer?.displayName ?? channel.name
        }
        return "#\(channel.name)"
    }

    @ViewBuilder
    private var subtitle: some View {
        if channel.isDM {
            if channel.isGroupDM {
                Text("This is the very beginning of this group conversation.")
            } else {
                Text("This is the very beginning of your conversation with **\(title)**.")
            }
        } else {
            Text("This is the very beginning of the **#\(channel.name)** channel.")
                + Text(channel.isPrivate ? " It's private: only invited members can see it." : "")
        }
    }

    private var iconSymbol: String {
        if channel.isGroupDM { return "person.2.fill" }
        if channel.isDM { return "person.fill" }
        return channel.isPrivate ? "lock.fill" : "number"
    }

    @ViewBuilder
    private var icon: some View {
        if let peer = dmPeer {
            Button {
                store.inspectActor(peer)
            } label: {
                ActorAvatarView(
                    name: peer.displayName,
                    avatarUrl: peer.avatarUrl,
                    isAgent: peer.isAgent,
                    size: 54,
                    showPresence: true,
                    isOnline: store.isActorOnline(peer.id),
                    isDnd: peer.isDndActive(),
                    presenceBorderColor: AwenTheme.bgMain
                )
            }
            .buttonStyle(.plain)
        } else {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(AwenTheme.bgCard)
                .frame(width: 54, height: 54)
                .overlay(
                    Image(systemName: iconSymbol)
                        .font(.title2.bold())
                        .foregroundStyle(AwenTheme.accent)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(AwenTheme.borderStrong, lineWidth: 1)
                )
        }
    }

    // MARK: Actions

    @ViewBuilder
    private var actions: some View {
        if channel.isDM {
            actionCard("Start a Sync", systemImage: "waveform", action: startJam)
        } else {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    actionCard(
                        channel.topic.isEmpty ? "Add topic" : "Edit topic",
                        systemImage: "pencil"
                    ) { showTopicEditor = true }
                    actionCard("Add people", systemImage: "person.badge.plus") {
                        showAddPeople = true
                    }
                }
                actionCard("Start a Sync", systemImage: "waveform", action: startJam)
            }
        }
    }

    private func startJam() {
        Task {
            await store.startOrJoinJam()
            store.showJamSheet = true
        }
    }

    private func actionCard(_ label: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.title3)
                    .foregroundStyle(AwenTheme.accent)
                Text(label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AwenTheme.textPrimary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(AwenTheme.bgSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(AwenTheme.border, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Topic editor

struct ChannelTopicEditorSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let channel: Channel

    @State private var topic = ""
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("What's this channel about?", text: $topic, axis: .vertical)
                        .lineLimit(2...5)
                } footer: {
                    Text("Shown at the top of #\(channel.name) for everyone in it.")
                }
            }
            .navigationTitle("Channel topic")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        isSaving = true
                        Task {
                            await store.setChannelTopic(
                                channelId: channel.id,
                                topic: topic.trimmingCharacters(in: .whitespacesAndNewlines)
                            )
                            isSaving = false
                            dismiss()
                        }
                    }
                    .disabled(isSaving)
                }
            }
            .onAppear { topic = channel.topic }
        }
    }
}

// MARK: - Add people

struct ChannelAddPeopleSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let channel: Channel

    @State private var added: Set<String> = []
    @State private var addingIds: Set<String> = []
    @State private var isLoadingMembers = true
    @State private var errorText: String?

    private var candidates: [Actor] {
        guard !isLoadingMembers else { return [] }
        let memberIds = Set(store.channelMembers.map { $0.actor.id })
        return store.actors
            .filter { !$0.isRevoked && !memberIds.contains($0.id) && !added.contains($0.id) && $0.id != store.me?.id }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let message = errorText {
                    HStack(spacing: 8) {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.red)
                        Spacer()
                        Button {
                            errorText = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.red.opacity(0.12))
                }

                Group {
                    if isLoadingMembers {
                        ProgressView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if candidates.isEmpty {
                        ContentUnavailableView(
                            "Everyone's already here",
                            systemImage: "person.2",
                            description: Text("Everyone in this workspace is already in this channel.")
                        )
                    } else {
                        List(candidates) { actor in
                            Button {
                                errorText = nil
                                addingIds.insert(actor.id)
                                Task {
                                    let ok = await store.addChannelMember(channelId: channel.id, actorId: actor.id)
                                    addingIds.remove(actor.id)
                                    if ok {
                                        added.insert(actor.id)
                                    } else {
                                        errorText = store.errorMessage ?? "Couldn't add \(actor.displayName)."
                                    }
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    ActorAvatarView(
                                        name: actor.displayName,
                                        avatarUrl: actor.avatarUrl,
                                        isAgent: actor.isAgent,
                                        size: 28,
                                        showPresence: true,
                                        isOnline: store.isActorOnline(actor.id),
                                        isDnd: actor.isDndActive(),
                                        presenceBorderColor: AwenTheme.bgSidebar
                                    )
                                    Text(actor.displayName)
                                        .foregroundStyle(AwenTheme.textPrimary)
                                    if actor.isAgent {
                                        AgentAIBadge()
                                    }
                                    Spacer()
                                    if addingIds.contains(actor.id) {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Image(systemName: "plus.circle")
                                            .foregroundStyle(AwenTheme.textSecondary)
                                    }
                                }
                            }
                            .disabled(addingIds.contains(actor.id))
                        }
                    }
                }
            }
            .navigationTitle("Add people")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: channel.id) {
                isLoadingMembers = true
                await store.loadChannelDetails(channelId: channel.id)
                isLoadingMembers = false
            }
        }
    }
}
