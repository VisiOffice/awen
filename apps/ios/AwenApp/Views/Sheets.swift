import AwenKit
import SwiftUI

struct ThreadSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let root: Message

    @State private var draft = ""
    @State private var alsoSendToChannel = false
    @State private var inspectedAgent: Actor?

    private var replies: [Message] {
        store.threadRepliesByRoot[root.id] ?? []
    }

    private var pendingDrafts: [AgentDraft] {
        store.pendingDrafts(in: root.channelId, threadRootId: root.id)
    }

    private var pendingSuggestions: [AgentSuggestion] {
        store.pendingSuggestions(in: root.channelId, threadRootId: root.id)
    }

    private var acceptedSuggestions: [AcceptedSuggestionNotice] {
        store.acceptedSuggestions(in: root.channelId, threadRootId: root.id)
    }

    private var threadStatuses: [AgentStatus] {
        store.activeAgentStatuses(in: root.channelId, threadRootId: root.id)
    }

    private var channelDisplayName: String {
        guard let ch = store.channelsById[root.channelId] else { return "#channel" }
        return ch.isDM ? ch.name : "#\(ch.name)"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                List {
                    Section("Thread") {
                        threadMessageRow(root, isRoot: true)
                    }

                    Section("Replies (\(replies.count))") {
                        ForEach(replies) { reply in
                            threadMessageRow(reply, isRoot: false)
                        }
                    }

                    if !pendingDrafts.isEmpty {
                        Section("Pending Drafts (\(pendingDrafts.count))") {
                            ForEach(pendingDrafts) { pending in
                                AgentDraftCardView(
                                    draft: pending,
                                    showThreadLink: false,
                                    onInspectAgent: { agent in
                                        inspectedAgent = agent
                                    }
                                )
                                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                            }
                        }
                    }

                    if !pendingSuggestions.isEmpty || !acceptedSuggestions.isEmpty {
                        Section("Suggestions") {
                            ForEach(pendingSuggestions) { suggestion in
                                AgentSuggestionCardView(
                                    suggestion: suggestion,
                                    showThreadLink: false,
                                    onInspectAgent: { agent in
                                        inspectedAgent = agent
                                    }
                                )
                                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                            }
                            ForEach(acceptedSuggestions) { notice in
                                AcceptedSuggestionRowView(
                                    notice: notice,
                                    onInspectAgent: { agent in
                                        inspectedAgent = agent
                                    }
                                )
                                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                            }
                        }
                    }
                }
                .tint(.primary)

                AgentLiveStatusBar(statuses: threadStatuses)

                MentionAutocompleteBar(text: $draft)

                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Also send to \(channelDisplayName)", isOn: $alsoSendToChannel)
                        .font(.caption)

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
                                _ = await store.sendReply(
                                    channelId: root.channelId,
                                    rootId: root.id,
                                    body: text,
                                    alsoSendToChannel: broadcast
                                )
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
                _ = await store.listReplies(channelId: root.channelId, rootId: root.id)
            }
            .sheet(item: $inspectedAgent) { agent in
                AgentProfileSheetView(agent: agent)
            }
        }
    }

    @ViewBuilder
    private func threadMessageRow(_ message: Message, isRoot: Bool) -> some View {
        let author = store.actorsById[message.authorId]
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let author, author.isAgent {
                    Button {
                        inspectedAgent = author
                    } label: {
                        Text(author.displayName)
                            .font(isRoot ? .subheadline.bold() : .caption.bold())
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                    AgentAIBadge()
                } else {
                    Text(author?.displayName ?? message.authorId)
                        .font(isRoot ? .subheadline.bold() : .caption.bold())
                }
                Text(Date(timeIntervalSince1970: TimeInterval(message.createdAt)), style: .time)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if message.proactive == true {
                    ProactiveMessageBadge()
                }
                if !isRoot && message.alsoSendToChannel == true {
                    Text("Also sent to channel")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Text(.init(message.body))
                .font(.body)
                .textSelection(.enabled)
            if let approval = message.approval {
                MessageApprovalLabel(approval: approval)
            }
        }
    }
}

struct SearchSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    /// False when shown as the iPhone Search tab rather than a sheet.
    var showsDoneButton = true
    @State private var query = ""
    @State private var hits: [SearchHit] = []
    @State private var isSearching = false

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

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

                if trimmedQuery.isEmpty {
                    ContentUnavailableView(
                        "Search Awen",
                        systemImage: "magnifyingglass",
                        description: Text("Find messages and things said in Syncs. Use the filters above to narrow it down.")
                    )
                    .frame(maxHeight: .infinity)
                } else if !isSearching && hits.isEmpty {
                    ContentUnavailableView.search(text: trimmedQuery)
                        .frame(maxHeight: .infinity)
                } else {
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
                .overlay {
                    if isSearching && hits.isEmpty { ProgressView() }
                }
                }
            }
            // Always show the field: with the filter chips above the list, the default
            // (hide-until-scrolled) drawer never appears, especially as a tab.
            #if os(iOS)
            .searchable(
                text: $query,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Search messages & Sync transcripts"
            )
            #else
            .searchable(
                text: $query,
                prompt: "Search messages & Sync transcripts"
            )
            #endif
            .task(id: trimmedQuery) {
                // Debounced; a newer query cancels this task, so a slow earlier
                // response can't overwrite newer results.
                let q = trimmedQuery
                guard !q.isEmpty else { hits = []; isSearching = false; return }
                isSearching = true
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                let results = await store.search(query: q)
                guard !Task.isCancelled else { return }
                hits = results
                isSearching = false
            }
            .navigationTitle("Search")
            .toolbar {
                if showsDoneButton {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                } else {
                    // Shown as the iPhone Search tab: same avatar menu as the other tabs.
                    #if os(iOS)
                    ToolbarItem(placement: .topBarTrailing) { ProfileMenuButton() }
                    #else
                    ToolbarItem(placement: .automatic) { ProfileMenuButton() }
                    #endif
                }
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
                                    if actor.isAgent {
                                        AgentAIBadge()
                                    }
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
