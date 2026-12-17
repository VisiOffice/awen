import AwenKit
import PhotosUI
import SwiftUI

struct ChannelTimelineView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var openURL
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var pendingAttachments: [Attachment] = []
    @State private var showCustomSchedulePicker = false
    @State private var customScheduleDate = Date().addingTimeInterval(3600)
    @State private var isNearBottom = true

    private let quickEmojis = ["👍", "🚀", "🔥", "👀", "✅"]

    private var visiblePendingDrafts: [AgentDraft] {
        guard let cid = store.activeChannelId else { return [] }
        return store.pendingDrafts(
            in: cid,
            excludingThreadRootId: store.openThreadRoot?.id
        )
    }

    private var visiblePendingSuggestions: [AgentSuggestion] {
        guard let cid = store.activeChannelId else { return [] }
        return store.pendingSuggestions(
            in: cid,
            excludingThreadRootId: store.openThreadRoot?.id
        )
    }

    private var visibleAcceptedSuggestions: [AcceptedSuggestionNotice] {
        guard let cid = store.activeChannelId else { return [] }
        return store.acceptedSuggestions(
            in: cid,
            excludingThreadRootId: store.openThreadRoot?.id
        )
    }

    var body: some View {
        @Bindable var bindableStore = store
        VStack(spacing: 0) {
            if let notice = store.statusNotice {
                HStack(spacing: 8) {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                    Spacer()
                    Button {
                        store.statusNotice = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.indigo.opacity(0.22))
            }

            if let ch = store.activeChannel, let liveJam = store.activeJamByChannel[ch.id] {
                HStack {
                    Label("\(liveJam.title) is live", systemImage: "waveform")
                        .font(.footnote.bold())
                        .foregroundStyle(.green)
                    Spacer()
                    Button("Join Sync") {
                        Task {
                            await store.startOrJoinJam()
                            store.showJamSheet = true
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.green.opacity(0.12))
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if store.hasMoreMessages {
                            HStack {
                                Spacer()
                                Button {
                                    Task { await store.loadOlderMessages() }
                                } label: {
                                    if store.isLoadingOlderMessages {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Label("Load older messages", systemImage: "arrow.up.circle")
                                            .font(.caption.bold())
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(store.isLoadingOlderMessages)
                                Spacer()
                            }
                            .padding(.bottom, 4)
                        }

                        ForEach(store.activeMessages) { msg in
                            messageRow(msg)
                                .id(msg.id)
                        }

                        ForEach(visiblePendingDrafts) { draft in
                            AgentDraftCardView(
                                draft: draft,
                                showThreadLink: true,
                                onOpenThread: { rootId in
                                    if let root = store.activeMessages.first(where: { $0.id == rootId }) {
                                        store.openThreadRoot = root
                                    }
                                }
                            )
                            .id("draft-\(draft.id)")
                        }

                        ForEach(visiblePendingSuggestions) { suggestion in
                            AgentSuggestionCardView(
                                suggestion: suggestion,
                                showThreadLink: true,
                                onOpenThread: { rootId in
                                    if let root = store.activeMessages.first(where: { $0.id == rootId }) {
                                        store.openThreadRoot = root
                                    }
                                }
                            )
                            .id("suggestion-\(suggestion.id)")
                        }

                        ForEach(visibleAcceptedSuggestions) { notice in
                            AcceptedSuggestionRowView(notice: notice)
                                .id("accepted-suggestion-\(notice.id)")
                        }

                        if !store.activeMessages.isEmpty
                            || !visiblePendingDrafts.isEmpty
                            || !visiblePendingSuggestions.isEmpty
                            || !visibleAcceptedSuggestions.isEmpty {
                            Color.clear
                                .frame(height: 1)
                                .id("timeline-bottom")
                                .onAppear { isNearBottom = true }
                                .onDisappear { isNearBottom = false }
                        }

                        if let ch = store.activeChannel,
                           store.messagesByChannel[ch.id]?.isEmpty == true,
                           store.pendingDrafts(in: ch.id).isEmpty,
                           store.pendingSuggestions(in: ch.id).isEmpty,
                           store.acceptedSuggestions(in: ch.id).isEmpty,
                           !store.hasMoreMessages {
                            // Only once the channel has loaded and is truly empty, so it
                            // doesn't flash while messages are still being fetched.
                            // Fills the viewport (minus the 14pt padding) and sits at the
                            // bottom, just above the composer.
                            ChannelEmptyStateView(channel: ch)
                                .containerRelativeFrame(.vertical, alignment: .bottom) { length, _ in
                                    max(length - 28, 0)
                                }
                        }
                    }
                    .padding(14)
                }
                // Bottom-anchor like Slack/Discord: a short channel sits just above the composer.
                .defaultScrollAnchor(.bottom)
                .onChange(of: store.highlightedMessageID) { _, targetId in
                    if let targetId {
                        withAnimation {
                            proxy.scrollTo(targetId, anchor: .center)
                        }
                    }
                }
                .onChange(of: store.activeChannelId) { _, _ in
                    isNearBottom = true
                }
                .onChange(of: store.activeMessages.last?.id) { _, lastId in
                    if store.highlightedMessageID == nil, let lastId {
                        withAnimation {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: visiblePendingDrafts.last?.id) { _, lastDraftId in
                    if store.highlightedMessageID == nil, isNearBottom, let lastDraftId {
                        withAnimation {
                            proxy.scrollTo("draft-\(lastDraftId)", anchor: .bottom)
                        }
                    }
                }
                .onChange(of: visiblePendingSuggestions.last?.id) { _, lastSugId in
                    if store.highlightedMessageID == nil, isNearBottom, let lastSugId {
                        withAnimation {
                            proxy.scrollTo("suggestion-\(lastSugId)", anchor: .bottom)
                        }
                    }
                }
            }

            if !pendingAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(pendingAttachments) { att in
                            HStack(spacing: 4) {
                                Image(systemName: "paperclip")
                                Text(att.filename).font(.caption)
                                Button {
                                    pendingAttachments.removeAll { $0.id == att.id }
                                } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.08), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                }
            }

            // Agent live status line & typing indicator
            if let cid = store.activeChannelId {
                AgentLiveStatusBar(statuses: store.activeAgentStatuses(in: cid, threadRootId: nil))
            }

            if let cid = store.activeChannelId, let typers = store.typingByChannel[cid], !typers.isEmpty {
                let names = typers.compactMap { store.actorsById[$0]?.displayName }
                if !names.isEmpty {
                    Text("\(names.joined(separator: ", ")) \(names.count == 1 ? "is" : "are") typing…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)
                }
            }

            MentionAutocompleteBar(text: $bindableStore.composerDraft)

            // Composer
            HStack(spacing: 8) {
                PhotosPicker(selection: $selectedPhoto, matching: .images) {
                    Image(systemName: "paperclip")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .padding(8)
                }
                .onChange(of: selectedPhoto) { _, item in
                    guard let item else { return }
                    Task {
                        if let data = try? await item.loadTransferable(type: Data.self),
                           let att = await store.uploadPhotoData(data) {
                            pendingAttachments.append(att)
                        }
                        selectedPhoto = nil
                    }
                }

                TextField(
                    store.activeChannel.map { "Message \($0.isDM ? $0.name : "#\($0.name)") · /status, /dnd, /remind" } ?? "Message...",
                    text: $bindableStore.composerDraft,
                    axis: .vertical
                )
                .lineLimit(1 ... 5)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18))

                // Schedule Send menu
                let canSchedule = !store.composerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && store.activeChannel != nil
                Menu {
                    Button("In 30 minutes") {
                        scheduleCurrentDraft(at: Date().addingTimeInterval(30 * 60))
                    }
                    Button("In 1 hour") {
                        scheduleCurrentDraft(at: Date().addingTimeInterval(60 * 60))
                    }
                    Button("Tomorrow 9:00 AM") {
                        scheduleCurrentDraft(at: tomorrowAt9AM())
                    }
                    Divider()
                    Button("Custom Date & Time…") {
                        customScheduleDate = Date().addingTimeInterval(3600)
                        showCustomSchedulePicker = true
                    }
                } label: {
                    Image(systemName: "clock")
                        .font(.body)
                        .foregroundStyle(canSchedule ? .indigo : .gray)
                        .padding(6)
                }
                .disabled(!canSchedule)

                Button {
                    let text = store.composerDraft
                    let ids = pendingAttachments.map(\.id)
                    store.composerDraft = ""
                    pendingAttachments = []
                    Task { await store.sendMessage(text: text, attachmentIds: ids) }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundStyle(isComposerEmpty ? .gray : .indigo)
                }
                .buttonStyle(.plain)
                .disabled(isComposerEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)
        }
        .navigationTitle(store.activeChannel.map { $0.isDM ? $0.name : "#\($0.name)" } ?? "Awen")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if let ch = store.activeChannel {
                #if os(iOS)
                ToolbarItemGroup(placement: .topBarTrailing) {
                    channelToolbarButtons(for: ch)
                }
                #else
                ToolbarItemGroup(placement: .automatic) {
                    channelToolbarButtons(for: ch)
                }
                #endif
            }
        }
        .sheet(isPresented: $bindableStore.showChannelDetails) {
            if let ch = store.activeChannel {
                ChannelDetailsSheetView(channel: ch)
            }
        }
        .sheet(isPresented: $showCustomSchedulePicker) {
            NavigationStack {
                Form {
                    DatePicker(
                        "Send at",
                        selection: $customScheduleDate,
                        in: Date().addingTimeInterval(60)...,
                        displayedComponents: [.date, .hourAndMinute]
                    )
                }
                .navigationTitle("Schedule Message")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showCustomSchedulePicker = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Schedule") {
                            scheduleCurrentDraft(at: customScheduleDate)
                            showCustomSchedulePicker = false
                        }
                    }
                }
            }
        }
    }

    private var isComposerEmpty: Bool {
        store.composerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pendingAttachments.isEmpty
    }

    private func scheduleCurrentDraft(at date: Date) {
        guard let cid = store.activeChannelId else { return }
        let body = store.composerDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        store.composerDraft = ""
        let sendAt = Int64(date.timeIntervalSince1970)
        Task {
            await store.scheduleMessage(channelId: cid, body: body, sendAt: sendAt)
        }
    }

    private func tomorrowAt9AM() -> Date {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86_400)
        return cal.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
    }

    @ViewBuilder
    private func channelToolbarButtons(for ch: Channel) -> some View {
        let isStarred = store.isChannelStarred(ch.id)
        let notifLevel = store.notificationLevel(for: ch.id)

        Button {
            Task { await store.toggleStar(channelId: ch.id) }
        } label: {
            Image(systemName: isStarred ? "star.fill" : "star")
                .foregroundStyle(isStarred ? .yellow : .secondary)
        }
        .help(isStarred ? "Unstar channel" : "Star channel")

        Menu {
            ForEach(ChannelNotifLevel.allCases, id: \.self) { level in
                Button {
                    Task { await store.setChannelNotificationLevel(channelId: ch.id, level: level) }
                } label: {
                    Label(level.displayName, systemImage: notifLevel == level ? "checkmark" : "bell")
                }
            }
        } label: {
            Image(systemName: notifLevel == .muted ? "bell.slash" : (notifLevel == .mentions ? "bell.badge" : "bell"))
        }
        .help("Notification preferences")

        Button {
            Task { await store.loadChannelDetails(channelId: ch.id) }
            store.showChannelDetails = true
        } label: {
            Image(systemName: "info.circle")
        }
        .help("Channel details")

        Button {
            Task {
                await store.startOrJoinJam()
                store.showJamSheet = true
            }
        } label: {
            Image(systemName: "waveform")
        }
        .help("Start or join Sync")
    }

    @ViewBuilder
    private func messageRow(_ msg: Message) -> some View {
        let author = store.actorsById[msg.authorId]
        let rxList = store.reactionsByMessage[msg.id] ?? []
        let grouped = Dictionary(grouping: rxList, by: \.emoji)
        let isHighlighted = store.highlightedMessageID == msg.id
        let isPinned = store.isMessagePinned(msg.id, in: msg.channelId)
        let isSaved = store.bookmarkedMessageIDs.contains(msg.id)
        let isMine = msg.authorId == store.me?.id

        HStack(alignment: .top, spacing: 10) {
            // Avatar with live presence dot (tapping an agent opens its profile sheet)
            if let author, author.isAgent {
                Button {
                    store.inspectedAgent = author
                } label: {
                    avatarView(author: author, fallbackId: msg.authorId)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("View \(author.displayName) profile")
            } else {
                avatarView(author: author, fallbackId: msg.authorId)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let author, author.isAgent {
                        Button {
                            store.inspectedAgent = author
                        } label: {
                            Text(author.displayName)
                                .font(.subheadline.bold())
                                .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(author?.displayName ?? msg.authorId)
                            .font(.subheadline.bold())
                    }
                    if let emoji = author?.statusEmoji, !emoji.isEmpty {
                        Text(emoji)
                            .font(.caption)
                    }
                    if author?.isAgent == true {
                        AgentAIBadge()
                    }
                    Text(Date(timeIntervalSince1970: TimeInterval(msg.createdAt)), style: .time)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if let editedAt = msg.editedAt, editedAt > 0 {
                        Text("(edited)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if msg.proactive == true {
                        ProactiveMessageBadge()
                    }
                    if isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    if isSaved {
                        Image(systemName: "bookmark.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                // Broadcast thread reply indicator
                if msg.alsoSendToChannel == true {
                    HStack(spacing: 4) {
                        Image(systemName: "arrowshape.turn.up.left.fill")
                            .font(.caption2)
                        Text("Replied to a thread · also sent to channel")
                            .font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                }

                if !msg.body.isEmpty {
                    Text(.init(msg.body))
                        .font(.body)
                        .textSelection(.enabled)
                }

                if let approval = msg.approval {
                    MessageApprovalLabel(approval: approval)
                }

                // Attachments (clickable images open in-app Lightbox)
                if let atts = msg.attachments, !atts.isEmpty {
                    ForEach(atts) { att in
                        if att.isImage, let urlStr = att.downloadUrl, let url = URL(string: urlStr) {
                            Button {
                                store.lightboxAttachment = att
                            } label: {
                                AsyncImage(url: url) { img in
                                    img.resizable().scaledToFit()
                                } placeholder: {
                                    ProgressView()
                                        .frame(width: 120, height: 80)
                                }
                                .frame(maxHeight: 220)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                        } else {
                            Label(att.filename, systemImage: "doc")
                                .font(.footnote)
                                .padding(8)
                                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                // Link Unfurl cards
                if let unfurls = msg.unfurls, !unfurls.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(unfurls) { unfurl in
                            unfurlCard(unfurl, message: msg)
                        }
                    }
                }

                // Reactions
                if !grouped.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(grouped.keys.sorted(), id: \.self) { emoji in
                            let count = grouped[emoji]?.count ?? 0
                            let mine = grouped[emoji]?.contains(where: { $0.actorId == store.me?.id }) ?? false
                            Button {
                                Task { await store.toggleReaction(messageId: msg.id, emoji: emoji) }
                            } label: {
                                Text("\(emoji) \(count)")
                                    .font(.caption)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(mine ? Color.indigo.opacity(0.3) : Color.white.opacity(0.07), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // Thread participant summary bar
                if msg.replyCount > 0 {
                    threadSummaryBar(msg)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isHighlighted
                ? RoundedRectangle(cornerRadius: 10).fill(Color.indigo.opacity(0.22))
                : RoundedRectangle(cornerRadius: 10).fill(Color.clear)
        )
        .overlay(
            isHighlighted
                ? RoundedRectangle(cornerRadius: 10).stroke(Color.indigo, lineWidth: 1.5)
                : nil
        )
        .contextMenu {
            ForEach(quickEmojis, id: \.self) { emoji in
                Button("React \(emoji)") {
                    Task { await store.toggleReaction(messageId: msg.id, emoji: emoji) }
                }
            }
            Divider()
            Button {
                store.openThreadRoot = msg
            } label: {
                Label("Reply in Thread", systemImage: "bubble.right")
            }
            Button {
                store.quoteReply(message: msg)
            } label: {
                Label("Quote Reply", systemImage: "text.quote")
            }
            Button {
                Task { await store.togglePin(message: msg) }
            } label: {
                Label(isPinned ? "Unpin Message" : "Pin Message", systemImage: isPinned ? "pin.slash" : "pin")
            }
            Button {
                Task { await store.toggleBookmark(message: msg) }
            } label: {
                Label(isSaved ? "Remove from Later" : "Save for Later", systemImage: isSaved ? "bookmark.slash" : "bookmark")
            }
            Button {
                store.forwardingMessage = msg
            } label: {
                Label("Forward to Channel…", systemImage: "arrowshape.turn.up.right")
            }
            Button {
                store.copyMessageLink(msg)
            } label: {
                Label("Copy Link", systemImage: "link")
            }
            if let author, author.isAgent {
                Button {
                    store.inspectedAgent = author
                } label: {
                    Label("View Agent Profile", systemImage: "cpu")
                }
            }
            if isMine {
                Divider()
                Button {
                    store.editingMessage = msg
                } label: {
                    Label("Edit Message", systemImage: "pencil")
                }
                Button(role: .destructive) {
                    Task { await store.deleteMessage(msg) }
                } label: {
                    Label("Delete Message", systemImage: "trash")
                }
            }
        }
    }

    @ViewBuilder
    private func avatarView(author: Actor?, fallbackId: String) -> some View {
        let initial = String((author?.displayName ?? fallbackId).prefix(1)).uppercased()
        let isOnline = store.isActorOnline(author?.id ?? fallbackId)

        ZStack(alignment: .bottomTrailing) {
            Circle()
                .fill(author?.isAgent == true ? Color.cyan.opacity(0.25) : Color.indigo.opacity(0.3))
                .frame(width: 32, height: 32)
                .overlay(
                    Text(initial)
                        .font(.caption.bold())
                        .foregroundStyle(author?.isAgent == true ? .cyan : .white)
                )
            Circle()
                .fill(isOnline ? Color.green : Color.gray.opacity(0.5))
                .frame(width: 9, height: 9)
                .overlay(Circle().stroke(Color.black.opacity(0.75), lineWidth: 1.5))
                .offset(x: 1, y: 1)
        }
    }

    @ViewBuilder
    private func unfurlCard(_ unfurl: LinkUnfurl, message: Message) -> some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color.indigo)
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        if let site = unfurl.siteName, !site.isEmpty {
                            Text(site)
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)
                        }
                        if let title = unfurl.title, !title.isEmpty {
                            Text(title)
                                .font(.subheadline.bold())
                                .foregroundStyle(.indigo)
                                .lineLimit(2)
                        } else {
                            Text(unfurl.url)
                                .font(.caption.bold())
                                .foregroundStyle(.indigo)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    Button {
                        Task { await store.dismissUnfurls(messageId: message.id, channelId: message.channelId) }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss link preview")
                }

                if let desc = unfurl.description, !desc.isEmpty {
                    Text(desc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }

                if let imageUrlStr = unfurl.imageUrl, let imageUrl = URL(string: imageUrlStr) {
                    AsyncImage(url: imageUrl) { img in
                        img.resizable().scaledToFill()
                    } placeholder: {
                        Color.white.opacity(0.05)
                    }
                    .frame(maxWidth: 260, maxHeight: 130)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .onTapGesture {
            if let url = URL(string: unfurl.url) {
                openURL(url)
            }
        }
    }

    @ViewBuilder
    private func threadSummaryBar(_ msg: Message) -> some View {
        let participantIds = Array((msg.threadParticipantIds ?? []).prefix(4))
        Button {
            store.openThreadRoot = msg
        } label: {
            HStack(spacing: 6) {
                if !participantIds.isEmpty {
                    HStack(spacing: -4) {
                        ForEach(participantIds, id: \.self) { pid in
                            let name = store.actorsById[pid]?.displayName ?? pid
                            Circle()
                                .fill(Color.indigo.opacity(0.45))
                                .frame(width: 18, height: 18)
                                .overlay(
                                    Text(String(name.prefix(1)).uppercased())
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.white)
                                )
                                .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1))
                        }
                    }
                }
                Text("\(msg.replyCount) \(msg.replyCount == 1 ? "reply" : "replies")")
                    .font(.caption.bold())
                    .foregroundStyle(.indigo)
                if let lastReplyAt = msg.lastReplyAt, lastReplyAt > 0 {
                    Text("· Last reply \(Date(timeIntervalSince1970: TimeInterval(lastReplyAt)), style: .relative) ago")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.indigo.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}
