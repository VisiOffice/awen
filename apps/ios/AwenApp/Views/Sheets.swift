import AwenKit
import SwiftUI

struct ExternalThreadBadgeView: View {
    let externalThread: ExternalThread

    private var stateColor: Color {
        switch externalThread.state {
        case "waiting": return Color.orange
        case "active": return Color.green
        default: return AwenTheme.textMuted
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(stateColor)
                .frame(width: 6, height: 6)
            Text(externalThread.stateDisplayLabel)
                .font(.caption2.weight(.semibold))
            if !externalThread.label.isEmpty {
                Text("· \(externalThread.label)")
                    .font(.caption2)
                    .lineLimit(1)
            }
            if let url = externalThread.safeURL {
                Link(destination: url) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.caption2)
                }
            }
        }
        .foregroundStyle(stateColor)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(stateColor.opacity(0.14), in: Capsule())
        .overlay(Capsule().strokeBorder(stateColor.opacity(0.35), lineWidth: 1))
    }
}

struct ExternalThreadBannerView: View {
    let externalThread: ExternalThread
    let isInternalNote: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: isInternalNote ? "lock.fill" : "globe")
                .font(.caption)
                .foregroundStyle(isInternalNote ? Color.orange : AwenTheme.textSecondary)
            Text(bannerText)
                .font(.caption)
                .foregroundStyle(isInternalNote ? AwenTheme.textPrimary : AwenTheme.textSecondary)
                .lineLimit(2)
            Spacer(minLength: 4)
            if !isInternalNote, let url = externalThread.safeURL {
                Link("Open", destination: url)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AwenTheme.accent)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(bannerFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(bannerBorder, lineWidth: 1)
        )
    }

    private var bannerText: String {
        if isInternalNote {
            return "Internal note — visible only to your team, not sent to visitor"
        }
        if externalThread.state == "resolved" {
            return "Resolved \(externalThread.label) — replying will reopen and message externally"
        }
        return "External \(externalThread.label) — replies are sent to the visitor"
    }

    private var bannerFill: Color {
        if isInternalNote { return Color.orange.opacity(0.14) }
        if externalThread.state == "waiting" { return Color.orange.opacity(0.09) }
        if externalThread.state == "resolved" { return Color.gray.opacity(0.12) }
        return Color.blue.opacity(0.09)
    }

    private var bannerBorder: Color {
        if isInternalNote { return Color.orange.opacity(0.42) }
        if externalThread.state == "waiting" { return Color.orange.opacity(0.3) }
        if externalThread.state == "resolved" { return Color.gray.opacity(0.3) }
        return Color.blue.opacity(0.28)
    }
}

struct InternalNoteBadgeView: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "lock.fill")
                .font(.system(size: 9))
            Text("Internal note — not sent to visitor")
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(Color.orange)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Color.orange.opacity(0.15), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.35), lineWidth: 1))
    }
}

struct ThreadSheetView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let root: Message

    @State private var alsoSendToChannel = false
    @State private var isInternalNote = false
    @State private var pendingAttachments: [Attachment] = []
    @State private var inspectedAgent: Actor?
    @State private var inspectedMember: Actor?
    @State private var reactionPickerMessage: Message?

    private let quickEmojis = ["👍", "🚀", "🔥", "👀", "✅"]
    private let avatarSize: CGFloat = 32
    private let avatarSpacing: CGFloat = 10

    private var liveRoot: Message {
        store.messagesByChannel[root.channelId]?.first(where: { $0.id == root.id }) ?? root
    }

    private var externalThread: ExternalThread? {
        liveRoot.externalThread
    }

    private var isExternalThread: Bool {
        externalThread != nil
    }

    private var replies: [Message] {
        store.threadRepliesByRoot[root.id] ?? []
    }

    private var queuedReplies: [QueuedOutgoingMessage] {
        store.queuedMessages(in: root.channelId, threadRootId: root.id)
    }

    private var threadDraftBinding: Binding<String> {
        Binding(
            get: { store.threadDraft(for: root.id) },
            set: { next in
                if isExternalThread, !isInternalNote, next.hasPrefix("// ") {
                    isInternalNote = true
                    alsoSendToChannel = false
                    // Keep the "// " in the draft (stripped at send time) so a draft restored
                    // after reopening the thread is still sent as a note.
                    store.setThreadDraft(next, for: root.id)
                } else {
                    store.setThreadDraft(next, for: root.id)
                    // Internal notes are never announced as typing.
                    if !isInternalNote, !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        store.notifyTyping(channelId: root.channelId, threadRootId: root.id)
                    }
                }
            }
        )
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

    private func inspectThreadActor(_ actor: Actor) {
        if actor.isAgent {
            inspectedAgent = actor
        } else {
            inspectedMember = actor
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        threadMessageRow(liveRoot, isRoot: true, isGrouped: false)
                            .padding(.bottom, 10)

                        HStack(spacing: 10) {
                            Text("\(replies.count) \(replies.count == 1 ? "reply" : "replies")")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AwenTheme.textSecondary)
                            Rectangle()
                                .fill(AwenTheme.border)
                                .frame(height: 1)
                        }
                        .padding(.vertical, 8)

                        ForEach(Array(replies.enumerated()), id: \.element.id) { idx, reply in
                            let prev = idx > 0 ? replies[idx - 1] : nil
                            let showDate = idx > 0 && AwenTimelineHelpers.showDateDivider(for: reply, after: prev)
                            let isGrouped = !showDate && AwenTimelineHelpers.isGroupedContinuation(
                                reply,
                                after: prev,
                                isPinned: false
                            )
                            VStack(alignment: .leading, spacing: 0) {
                                if showDate {
                                    TimelineDateDividerView(
                                        label: AwenTimelineHelpers.formatDateDivider(reply.createdAt)
                                    )
                                }
                                threadMessageRow(reply, isRoot: false, isGrouped: isGrouped)
                            }
                        }

                        if !pendingDrafts.isEmpty {
                            ForEach(pendingDrafts) { pending in
                                AgentDraftCardView(
                                    draft: pending,
                                    showThreadLink: false,
                                    onInspectAgent: { agent in
                                        inspectedAgent = agent
                                    }
                                )
                                .padding(.top, 10)
                            }
                        }

                        if !pendingSuggestions.isEmpty || !acceptedSuggestions.isEmpty {
                            ForEach(pendingSuggestions) { suggestion in
                                AgentSuggestionCardView(
                                    suggestion: suggestion,
                                    showThreadLink: false,
                                    onInspectAgent: { agent in
                                        inspectedAgent = agent
                                    }
                                )
                                .padding(.top, 10)
                            }
                            ForEach(acceptedSuggestions) { notice in
                                AcceptedSuggestionRowView(
                                    notice: notice,
                                    onInspectAgent: { agent in
                                        inspectedAgent = agent
                                    }
                                )
                                .padding(.top, 6)
                            }
                        }
                        if !queuedReplies.isEmpty {
                            ForEach(queuedReplies) { queued in
                                QueuedMessageRowView(item: queued)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }

                AgentLiveStatusBar(statuses: threadStatuses)

                let threadTypingNames = store.typingNames(channelId: root.channelId, threadRootId: root.id)
                if !threadTypingNames.isEmpty {
                    Text("\(threadTypingNames.joined(separator: ", ")) \(threadTypingNames.count == 1 ? "is" : "are") typing…")
                        .font(.caption2)
                        .foregroundStyle(AwenTheme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)
                }

                PendingAttachmentsStripView(attachments: $pendingAttachments)

                MentionAutocompleteBar(text: threadDraftBinding)

                VStack(alignment: .leading, spacing: 8) {
                    if let ext = externalThread {
                        ExternalThreadBannerView(externalThread: ext, isInternalNote: isInternalNote)

                        Picker("Reply mode", selection: $isInternalNote) {
                            Text("Reply").tag(false)
                            Text("Internal note").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: isInternalNote) { _, newValue in
                            if newValue {
                                alsoSendToChannel = false
                            }
                        }
                    }

                    if !(isExternalThread && isInternalNote) {
                        Toggle("Also send to \(channelDisplayName)", isOn: $alsoSendToChannel)
                            .font(.caption)
                            .foregroundStyle(AwenTheme.textSecondary)
                            .tint(AwenTheme.accent)
                    }

                    HStack(alignment: .bottom, spacing: 8) {
                        ComposerAttachmentButton(
                            channelId: root.channelId,
                            pendingAttachments: $pendingAttachments
                        )

                        HStack(alignment: .bottom, spacing: 8) {
                            let placeholder: String = {
                                if isExternalThread {
                                    if isInternalNote {
                                        return "Write an internal note… (not sent to visitor)"
                                    }
                                    if externalThread?.state == "resolved" {
                                        return "Reply to reopen & message visitor… (// for note)"
                                    }
                                    return "Reply to visitor… (type // for internal note)"
                                }
                                return "Reply…"
                            }()
                            TextField(placeholder, text: threadDraftBinding, axis: .vertical)
                                .lineLimit(1 ... 5)
                                .foregroundStyle(AwenTheme.textPrimary)
                                .padding(.vertical, 8)
                                .padding(.leading, 12)

                            let currentDraft = store.threadDraft(for: root.id)
                            let isEmpty = currentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pendingAttachments.isEmpty
                            Button {
                                var text = currentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                var sendInternal = isExternalThread && isInternalNote
                                if isExternalThread && text.hasPrefix("//") {
                                    sendInternal = true
                                    text = text.dropFirst(2).trimmingCharacters(in: .whitespacesAndNewlines)
                                }
                                let ids = pendingAttachments.map(\.id)
                                guard !text.isEmpty || !ids.isEmpty else { return }
                                let broadcast = sendInternal ? false : alsoSendToChannel
                                store.setThreadDraft("", for: root.id)
                                pendingAttachments = []
                                alsoSendToChannel = false
                                Task {
                                    _ = await store.sendReply(
                                        channelId: root.channelId,
                                        rootId: root.id,
                                        body: text,
                                        alsoSendToChannel: broadcast,
                                        internalNote: sendInternal,
                                        attachmentIds: ids
                                    )
                                }
                            } label: {
                                Image(systemName: "arrow.up.circle.fill")
                                    .font(.system(size: 28))
                                    .foregroundStyle(isEmpty ? AwenTheme.textMuted.opacity(0.6) : (isExternalThread && isInternalNote ? Color.orange : AwenTheme.accent))
                            }
                            .buttonStyle(.plain)
                            .disabled(isEmpty)
                            .padding(.trailing, 5)
                            .padding(.bottom, 4)
                        }
                        .background(
                            (isExternalThread && isInternalNote ? Color.orange.opacity(0.08) : AwenTheme.bgComposer),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(isExternalThread && isInternalNote ? Color.orange.opacity(0.55) : AwenTheme.borderStrong, lineWidth: 1)
                        )
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(AwenTheme.bgMain)
                .overlay(alignment: .top) {
                    Rectangle().fill(AwenTheme.border).frame(height: 0.5)
                }
            }
            .background(AwenTheme.bgMain.ignoresSafeArea())
            .navigationTitle("Thread")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(AwenTheme.bgMain, for: .navigationBar)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task {
                _ = await store.listReplies(channelId: root.channelId, rootId: root.id)
            }
            .sheet(item: $inspectedAgent) { agent in
                AgentProfileSheetView(agent: agent)
            }
            .sheet(item: $inspectedMember) { member in
                MemberProfileSheetView(member: member)
            }
            .sheet(item: $reactionPickerMessage) { msg in
                EmojiPickerSheetView { emoji in
                    Task { await store.toggleReaction(messageId: msg.id, emoji: emoji) }
                }
            }
        }
    }

    @ViewBuilder
    private func threadMessageRow(_ message: Message, isRoot: Bool, isGrouped: Bool) -> some View {
        let author = store.actorsById[message.authorId]
        let displayName = author?.displayName ?? message.authorId

        HStack(alignment: .top, spacing: avatarSpacing) {
            if isGrouped {
                Color.clear
                    .frame(width: avatarSize, height: 1)
            } else if let author {
                Button {
                    inspectThreadActor(author)
                } label: {
                    ActorAvatarView(
                        name: author.displayName,
                        avatarUrl: author.avatarUrl,
                        isAgent: author.isAgent,
                        size: avatarSize,
                        showPresence: true,
                        isOnline: store.isActorOnline(author.id),
                        isDnd: author.isDndActive(),
                        presenceBorderColor: AwenTheme.bgMain
                    )
                }
                .buttonStyle(.plain)
            } else {
                ActorAvatarView(
                    name: displayName,
                    isAgent: false,
                    size: avatarSize,
                    showPresence: false
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                if !isGrouped {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let author {
                            Button {
                                inspectThreadActor(author)
                            } label: {
                                Text(author.displayName)
                                    .font(isRoot ? .subheadline.bold() : .subheadline.weight(.semibold))
                                    .foregroundStyle(AwenTheme.textPrimary)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text(displayName)
                                .font(isRoot ? .subheadline.bold() : .subheadline.weight(.semibold))
                                .foregroundStyle(AwenTheme.textPrimary)
                        }
                        if author?.isAgent == true {
                            AgentAIBadge()
                        }
                        Text(Date(timeIntervalSince1970: TimeInterval(message.createdAt)), style: .time)
                            .font(.caption2)
                            .foregroundStyle(AwenTheme.textMuted)
                        if message.proactive == true {
                            ProactiveMessageBadge()
                        }
                        if !isRoot && message.alsoSendToChannel == true {
                            Text("Also sent to channel")
                                .font(.caption2)
                                .foregroundStyle(AwenTheme.textSecondary)
                        }
                    }
                }
                if isRoot, let ext = message.externalThread {
                    ExternalThreadBadgeView(externalThread: ext)
                }
                if message.internalNote == true {
                    InternalNoteBadgeView()
                }
                if !message.body.isEmpty {
                    MessageBodyView(text: message.body)
                }
                if let approval = message.approval {
                    MessageApprovalLabel(approval: approval)
                }
                if let atts = message.attachments, !atts.isEmpty {
                    MessageAttachmentsView(attachments: atts)
                }
                MessageReactionsBarView(message: message) {
                    reactionPickerMessage = message
                }
            }
        }
        .padding(.horizontal, message.internalNote == true ? 10 : 0)
        .padding(.vertical, message.internalNote == true ? 8 : 0)
        .background(
            message.internalNote == true
                ? AnyShapeStyle(Color.orange.opacity(0.11))
                : AnyShapeStyle(Color.clear),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(alignment: .leading) {
            if message.internalNote == true {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.orange.opacity(0.75))
                    .frame(width: 3)
                    .padding(.vertical, 4)
            }
        }
        .padding(.top, isGrouped ? 2 : (isRoot ? 2 : 10))
        .padding(.bottom, 2)
        .contextMenu {
            Button {
                reactionPickerMessage = message
            } label: {
                Label("Add Reaction…", systemImage: "face.smiling")
            }
            ForEach(quickEmojis, id: \.self) { emoji in
                Button("React \(emoji)") {
                    Task { await store.toggleReaction(messageId: message.id, emoji: emoji) }
                }
            }
            if let author {
                Divider()
                Button {
                    inspectThreadActor(author)
                } label: {
                    Label(
                        author.isAgent ? "View Agent Profile" : "View Profile",
                        systemImage: author.isAgent ? "cpu" : "person.crop.circle"
                    )
                }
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
