import AwenKit
import SwiftUI

/// Shown at the bottom of a channel's timeline when it has loaded and has no messages:
/// a big channel header plus quick actions to set it up (topic, people, Sync).
struct ChannelEmptyStateView: View {
    @Environment(AppStore.self) private var store
    let channel: Channel

    @State private var showTopicEditor = false
    @State private var showAddPeople = false

    private let accent = Color(red: 0.39, green: 0.40, blue: 0.95)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            icon

            Text(title)
                .font(.title.bold())
                .foregroundStyle(.primary)
                .lineLimit(2)

            subtitle
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !channel.isDM, !channel.topic.isEmpty {
                Text(channel.topic)
                    .font(.subheadline)
                    .foregroundStyle(.primary.opacity(0.85))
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
            return store.dmPeerActor(for: channel)?.displayName ?? channel.name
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

    private var icon: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [accent, Color(red: 0.22, green: 0.74, blue: 0.97)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .frame(width: 52, height: 52)
            .overlay(
                Image(systemName: iconSymbol)
                    .font(.title2.bold())
                    .foregroundStyle(.white)
            )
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
                    .foregroundStyle(accent)
                Text(label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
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
            .navigationBarTitleDisplayMode(.inline)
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
                if let errorText {
                    HStack(spacing: 8) {
                        Text(errorText)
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
                                    Circle()
                                        .fill(store.isActorOnline(actor.id) ? Color.green : Color.gray.opacity(0.45))
                                        .frame(width: 8, height: 8)
                                    Text(actor.displayName)
                                        .foregroundStyle(.primary)
                                    if actor.isAgent {
                                        Text("AI")
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.indigo.opacity(0.3), in: Capsule())
                                    }
                                    Spacer()
                                    if addingIds.contains(actor.id) {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Image(systemName: "plus.circle")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .disabled(addingIds.contains(actor.id))
                        }
                    }
                }
            }
            .navigationTitle("Add people")
            .navigationBarTitleDisplayMode(.inline)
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
