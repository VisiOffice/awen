import AwenKit
import SwiftUI

struct ThreadSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let root: Message

    @State private var replies: [Message] = []
    @State private var draft = ""
    @State private var alsoSendToChannel = false

    private var channelDisplayName: String {
        guard let ch = store.channelsById[root.channelId] else { return "#channel" }
        return ch.isDM ? ch.name : "#\(ch.name)"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                List {
                    Section("Thread") {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(store.actorsById[root.authorId]?.displayName ?? root.authorId)
                                    .font(.subheadline.bold())
                                Text(Date(timeIntervalSince1970: TimeInterval(root.createdAt)), style: .time)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text(.init(root.body))
                                .textSelection(.enabled)
                        }
                    }
                    Section("Replies (\(replies.count))") {
                        ForEach(replies) { reply in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(store.actorsById[reply.authorId]?.displayName ?? reply.authorId)
                                        .font(.caption.bold())
                                    Text(Date(timeIntervalSince1970: TimeInterval(reply.createdAt)), style: .time)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    if reply.alsoSendToChannel == true {
                                        Text("Also sent to channel")
                                            .font(.caption2)
                                            .foregroundStyle(.indigo)
                                    }
                                }
                                Text(.init(reply.body))
                                    .font(.body)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Also send to \(channelDisplayName)", isOn: $alsoSendToChannel)
                        .font(.caption)
                        .tint(.indigo)

                    HStack {
                        TextField("Reply...", text: $draft)
                            .textFieldStyle(.roundedBorder)
                        Button("Send") {
                            let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !text.isEmpty else { return }
                            let broadcast = alsoSendToChannel
                            draft = ""
                            alsoSendToChannel = false
                            Task {
                                if let sent = await store.sendReply(
                                    channelId: root.channelId,
                                    rootId: root.id,
                                    body: text,
                                    alsoSendToChannel: broadcast
                                ) {
                                    replies.append(sent)
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding()
                .background(.ultraThinMaterial)
            }
            .navigationTitle("Thread")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task {
                replies = await store.listReplies(channelId: root.channelId, rootId: root.id)
            }
        }
    }
}

struct JamSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var jamController = LiveKitJamController()

    private let gridColumns = [
        GridItem(.adaptive(minimum: 150), spacing: 10),
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if let jam = store.joinedJam {
                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(jamController.isConnected ? Color.green : (jamController.isConnecting ? Color.orange : Color.gray))
                                .frame(width: 9, height: 9)
                            Text(jam.jam.title).font(.headline)
                        }
                        Text(
                            jamController.isConnected
                                ? "Connected · \(jamController.participants.count) in Sync"
                                : (jamController.isConnecting ? "Connecting to LiveKit..." : "Audio/Video disconnected")
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        // Video / Screen Share Grid (or fallback participant tiles)
                        if !jamController.videoTiles.isEmpty {
                            ScrollView {
                                LazyVGrid(columns: gridColumns, spacing: 10) {
                                    ForEach(jamController.videoTiles) { tile in
                                        JamVideoTileView(tile: tile)
                                    }
                                }
                                .padding(.horizontal, 14)
                            }
                            .frame(maxHeight: 240)
                        } else if !jamController.participants.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(jamController.participants, id: \.self) { name in
                                        Label(name, systemImage: "person.wave.2")
                                            .font(.caption)
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 4)
                                            .background(Color.green.opacity(0.16), in: Capsule())
                                            .foregroundStyle(.green)
                                    }
                                }
                                .padding(.horizontal, 14)
                            }
                        }

                        if let err = jamController.errorMessage {
                            Text(err).font(.caption).foregroundStyle(.red).padding(.horizontal)
                        }
                    }
                    .padding(.top, 10)

                    List {
                        Section("Live Transcript") {
                            if store.jamTranscripts.isEmpty {
                                Text("Waiting for transcript segments...")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(store.jamTranscripts) { tr in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(tr.speakerLabel).font(.caption.bold()).foregroundStyle(.secondary)
                                        Text(tr.text).font(.subheadline)
                                    }
                                }
                            }
                        }
                    }

                    VStack(spacing: 10) {
                        HStack(spacing: 8) {
                            Button {
                                Task { await jamController.toggleMicrophone() }
                            } label: {
                                Label(
                                    jamController.isMicEnabled ? "Mute" : "Unmute",
                                    systemImage: jamController.isMicEnabled ? "mic.fill" : "mic.slash.fill"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(jamController.isMicEnabled ? .indigo : .gray)
                            .disabled(!jamController.isConnected)
                            .keyboardShortcut(.space, modifiers: [.command, .shift])

                            Button {
                                Task { await jamController.toggleCamera() }
                            } label: {
                                Label(
                                    jamController.isCameraEnabled ? "Cam On" : "Camera",
                                    systemImage: jamController.isCameraEnabled ? "video.fill" : "video.slash.fill"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(jamController.isCameraEnabled ? .indigo : .gray)
                            .disabled(!jamController.isConnected)

                            Button {
                                Task { await jamController.toggleScreenShare() }
                            } label: {
                                Label(
                                    jamController.isScreenShareEnabled ? "Sharing" : "Screen",
                                    systemImage: "rectangle.inset.filled.and.person.filled"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(jamController.isScreenShareEnabled ? .cyan : .gray)
                            .disabled(!jamController.isConnected)
                        }

                        HStack(spacing: 10) {
                            Button("Leave") {
                                Task {
                                    await jamController.disconnect()
                                    store.joinedJam = nil
                                    dismiss()
                                }
                            }
                            .buttonStyle(.bordered)

                            Button("End Sync", role: .destructive) {
                                Task {
                                    await jamController.disconnect()
                                    await store.endJoinedJam()
                                    dismiss()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding()
                    .task(id: jam.jam.id) {
                        await jamController.connect(url: jam.livekitUrl, token: jam.token)
                    }
                    .onDisappear {
                        Task { await jamController.disconnect() }
                    }
                } else {
                    ContentUnavailableView("No Active Sync", systemImage: "waveform.slash")
                }
            }
            .navigationTitle("Live Sync")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Close") { dismiss() } }
            }
        }
    }
}

struct SearchSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var hits: [SearchHit] = []

    private let filterChips: [(String, String)] = [
        ("from:@", "person"),
        ("in:#", "number"),
        ("has:file", "paperclip"),
        ("has:link", "link"),
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(filterChips, id: \.0) { token, icon in
                            Button {
                                appendFilterToken(token)
                            } label: {
                                Label(token, systemImage: icon)
                                    .font(.caption.bold())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color.indigo.opacity(0.18), in: Capsule())
                                    .foregroundStyle(.indigo)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }

                List(hits) { hit in
                    Button {
                        Task {
                            await store.jumpToMessage(channelId: hit.channelId, seq: hit.seq, messageId: hit.id)
                            dismiss()
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(hit.source == "jam_transcript" ? "Sync Transcript" : "Message")
                                    .font(.caption2.bold())
                                    .foregroundStyle(hit.source == "jam_transcript" ? .green : .indigo)
                                if let ch = store.channelsById[hit.channelId] {
                                    Text(ch.isDM ? ch.name : "#\(ch.name)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(Date(timeIntervalSince1970: TimeInterval(hit.createdAt)), style: .date)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text(hit.snippet)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .lineLimit(3)
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Search messages & Sync transcripts")
            .onChange(of: query) { _, val in
                let q = val.trimmingCharacters(in: .whitespaces)
                guard !q.isEmpty else { hits = []; return }
                Task { hits = await store.search(query: q) }
            }
            .navigationTitle("Search")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func appendFilterToken(_ token: String) {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            query = token
        } else if !trimmed.contains(token) {
            query = "\(trimmed) \(token)"
        }
    }
}

struct NewChannelSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var topic = ""
    @State private var isPrivate = false

    var body: some View {
        NavigationStack {
            Form {
                TextField("Channel name", text: $name)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                TextField("Topic (optional)", text: $topic)
                Toggle("Private channel", isOn: $isPrivate)
            }
            .navigationTitle("New Channel")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        Task {
                            await store.createChannel(name: name, isPrivate: isPrivate, topic: topic)
                            dismiss()
                        }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

struct QuickSwitcherSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let dmsOnly: Bool
    @State private var query = ""

    private var filteredChannels: [Channel] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "#@"))
        return store.orderedChannels.filter { ch in
            if dmsOnly && !ch.isDM { return false }
            if q.isEmpty { return true }
            return ch.name.lowercased().contains(q) || ch.topic.lowercased().contains(q)
        }
    }

    private var filteredActors: [Actor] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        return store.actors.filter { actor in
            guard !actor.isRevoked, actor.id != store.me?.id else { return false }
            if q.isEmpty { return true }
            return actor.displayName.lowercased().contains(q) || actor.handle.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if !filteredChannels.isEmpty {
                    Section(dmsOnly ? "Direct Messages" : "Channels & DMs") {
                        ForEach(filteredChannels) { ch in
                            Button {
                                Task {
                                    await store.selectChannel(ch.id)
                                    dismiss()
                                }
                            } label: {
                                HStack {
                                    Image(systemName: ch.isDM ? (ch.isGroupDM ? "person.2" : "bubble.left") : (ch.isPrivate ? "lock" : "number"))
                                        .foregroundStyle(.secondary)
                                    Text(ch.name).foregroundStyle(.primary)
                                    if store.isChannelStarred(ch.id) {
                                        Image(systemName: "star.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.yellow)
                                    }
                                    Spacer()
                                    if let unread = store.unreadByChannel[ch.id], unread > 0 {
                                        Text("\(unread)")
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.indigo, in: Capsule())
                                            .foregroundStyle(.white)
                                    }
                                }
                            }
                        }
                    }
                }

                if !filteredActors.isEmpty {
                    Section("People & AI Agents") {
                        ForEach(filteredActors) { actor in
                            Button {
                                Task {
                                    await store.openDM(with: actor)
                                    dismiss()
                                }
                            } label: {
                                HStack {
                                    Circle()
                                        .fill(store.isActorOnline(actor.id) ? Color.green : Color.gray.opacity(0.45))
                                        .frame(width: 8, height: 8)
                                    Label(actor.displayName, systemImage: actor.isAgent ? "cpu" : "person.circle")
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text("@\(actor.handle)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    Section {
                        Button {
                            dismiss()
                            store.showSearch = true
                        } label: {
                            Label("Search messages for \"\(trimmed)\"", systemImage: "magnifyingglass")
                        }
                    }
                }
            }
            #if os(iOS)
            .searchable(
                text: $query,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: dmsOnly ? "Jump to DM or teammate..." : "Jump to channel, DM, or person..."
            )
            #else
            .searchable(
                text: $query,
                prompt: dmsOnly ? "Jump to DM or teammate..." : "Jump to channel, DM, or person..."
            )
            #endif
            .onSubmit(of: .search) {
                if let first = filteredChannels.first {
                    Task {
                        await store.selectChannel(first.id)
                        dismiss()
                    }
                } else if let firstActor = filteredActors.first {
                    Task {
                        await store.openDM(with: firstActor)
                        dismiss()
                    }
                }
            }
            .navigationTitle(dmsOnly ? "Direct Messages" : "Quick Switcher")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

struct ShortcutsSheetView: View {
    @Environment(\.dismiss) private var dismiss

    private let groups: [(String, [(String, String)])] = [
        ("Navigation", [
            ("Quick Switcher", "⌘ K"),
            ("Direct Messages", "⌘ ⇧ K"),
            ("Search Messages", "⌘ G"),
            ("New Channel", "⌘ N"),
            ("Threads", "⌘ ⇧ T"),
            ("Activity", "⌘ ⇧ A"),
            ("Later (Bookmarks)", "⌘ ⇧ S"),
            ("Previous / Next Channel", "⌥ ↑ / ↓"),
            ("Previous / Next Unread", "⌥ ⇧ ↑ / ↓"),
            ("Switch Workspace 1–9", "⌘ 1–9"),
            ("Toggle Sidebar", "⌘ ⇧ D"),
        ]),
        ("Unreads & Live Syncs", [
            ("Mark Channel Read", "Esc"),
            ("Mark All Read", "⇧ Esc"),
            ("Start / Leave Live Sync", "⌘ ⇧ H"),
            ("Toggle Mic Mute in Sync", "⌘ ⇧ Space"),
            ("Keyboard Shortcuts", "⌘ /"),
        ]),
    ]

    var body: some View {
        NavigationStack {
            List {
                ForEach(groups, id: \.0) { title, rows in
                    Section(title) {
                        ForEach(rows, id: \.0) { label, keys in
                            HStack {
                                Text(label)
                                Spacer()
                                Text(keys)
                                    .font(.caption.monospaced())
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Keyboard Shortcuts")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
